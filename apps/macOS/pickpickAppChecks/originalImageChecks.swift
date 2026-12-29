// version: 1.0
// author: wilbur
// decription: 核对原图来源、全尺寸显影、缓存复用及双图同时显示

import CoreImage
import Foundation
import ImageIO

@MainActor
enum originalImageChecks {
    static func verify(_ store: appStore, library: acceptedLibrary, pairId: String, log: checkRecorder) async throws {
        let images = photoImageService.shared
        let coordinator = resourceCoordinator.shared
        let revision = library.revision
        let budget = coordinator.currentBudget
        let before = images.usage().rawFullDecodes
        let request = displayRequest(revision: revision, photoId: pairId, source: .raw, role: .single, longEdge: 640)
        do {
            var denied = budget
            denied.rawDecodeSlots = 0
            coordinator.setBudget(denied)
            defer { coordinator.setBudget(budget) }
            do {
                _ = try await store.image(for: request)
                log.fail("禁用 RAW 显影时交付了替代图像")
            } catch {
                log.expect(!(error is CancellationError) && !error.localizedDescription.isEmpty,
                           "禁用显影时拒绝原图请求并说明原因，\(error.localizedDescription)")
            }
            log.expect(images.usage().rawFullDecodes == before && coordinator.usage().rawDecode.waiting == 0,
                       "显影不可用时未发起解码或留下等待者")
        }
        guard let photo = store.state.photosById[pairId] else { throw checkError.step("原图检查缺少配对照片") }
        for source in [displaySource.jpeg, .raw] {
            let kind: fileKind = source == .raw ? .raw : .jpeg
            guard let file = photo.files.first(where: { $0.kind == kind }) else { throw checkError.step("原图缺少指定源") }
            let start = ContinuousClock.now
            let frame = try await store.image(for: .init(revision: revision, photoId: pairId, source: source,
                                                         role: .single, longEdge: 640))
            log.measured("\(file.relativeName) 原图首次交付", "\(start.duration(to: .now))")
            let expected: sourceKind = source == .raw ? .rawDecode : .jpeg
            log.expect(frame.source == expected && frame.pixels.width == 4000 && frame.pixels.height == 6000,
                       "\(file.relativeName) 主画布请求 640 时仍为 4000×6000，实际 \(frame.source.rawValue) \(frame.pixels.width)×\(frame.pixels.height)")
            guard let record = images.recentRecords(limit: 4).last(where: { $0.revision == revision && $0.photoId == pairId }) else {
                throw checkError.step("缺少 \(file.relativeName) 的原图记录")
            }
            log.expect(record.relativeName == file.relativeName && record.contentVersion == file.contentVersion
                       && record.actualSource == expected && record.orientation == 8 && record.embeddedLength == 0
                       && record.sourceWidth == 6000 && record.sourceHeight == 4000,
                       "\(file.relativeName) 的文件版本、主图尺寸和方向与原文件一致，读取路径 \(record.path.rawValue)")
            let error = try autoreleasepool { try pixelDifference(frame.pixels, file: file) }
            log.expect(error < 1, "\(file.relativeName) 与独立原图渲染的取样 RGB 平均绝对误差为 \(error)")
            for edge in [1920, 3840, 5120, 6000, 1280] {
                let next = try await store.image(for: .init(revision: revision, photoId: pairId, source: source,
                                                            role: .single, longEdge: edge))
                log.expect(next.source == expected && next.pixels === frame.pixels,
                           "\(file.relativeName) 目标长边变化至 \(edge) 时复用同一完整缓冲")
            }
        }
        log.expect(images.usage().rawFullDecodes == before + 1, "多档原图请求只完成一次 RAW 显影")
        let ids = library.manifest.photos.prefix(2).map(\.id)
        for source in [displaySource.jpeg, .raw] {
            try await withThrowingTaskGroup(of: displayImage.self) { tasks in
                for id in ids {
                    let item = displayRequest(revision: revision, photoId: id, source: source, role: .comparison, longEdge: 1280)
                    tasks.addTask { try await store.image(for: item) }
                }
                var frames: [displayImage] = []
                for try await frame in tasks { frames.append(frame) }
                let expected: sourceKind = source == .raw ? .rawDecode : .jpeg
                log.expect(frames.count == 2 && frames.allSatisfy { $0.source == expected && max($0.pixels.width, $0.pixels.height) == 6000 },
                           "双图同时保留两张 \(source.rawValue) 全分辨率图像")
                _ = withExtendedLifetime(frames) {
                    let bytes = images.usage().visibleBytes
                    return log.expect(bytes >= 192_000_000 && bytes <= imageBudget.initial.visibleBytes,
                                      "双图可见缓冲合计 \(bytes) 字节")
                }
            }
        }
    }

    private static func pixelDifference(_ actual: CGImage, file: sourceFile) throws -> Double {
        let data = try Data(contentsOf: file.url)
        let input: CIImage
        if file.kind == .raw {
            guard let filter = CIRAWFilter(imageData: data, identifierHint: "rw2") else { throw checkError.step("无法创建独立显影器") }
            filter.isDraftModeEnabled = false
            filter.scaleFactor = 1
            guard let raw = filter.outputImage else { throw checkError.step("独立显影器没有输出") }
            input = raw
        } else {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) else {
                throw checkError.step("无法独立解码 JPG 主图")
            }
            input = CIImage(cgImage: image).oriented(forExifOrientation: 8)
        }
        guard let color = CGColorSpace(name: CGColorSpace.sRGB),
              let reference = CIContext(options: [.cacheIntermediates: false]).createCGImage(input, from: input.extent,
                                                                                             format: .RGBA8, colorSpace: color),
              reference.width == actual.width, reference.height == actual.height else { throw checkError.step("原图对照尺寸不一致") }
        var difference = 0
        var count = 0
        for x in [0, actual.width / 2, actual.width - 64] {
            for y in [0, actual.height / 2, actual.height - 64] {
                let rect = CGRect(x: x, y: y, width: 64, height: 64)
                let patches = try [actual, reference].map { image -> [UInt8] in
                    guard let crop = image.cropping(to: rect),
                          let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256,
                                                  space: color, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                          let bytes = context.data else { throw checkError.step("无法读取原图像素") }
                    context.draw(crop, in: CGRect(origin: .zero, size: rect.size))
                    return Array(UnsafeRawBufferPointer(start: bytes, count: 64 * 256))
                }
                for index in patches[0].indices where index % 4 != 3 {
                    difference += abs(Int(patches[0][index]) - Int(patches[1][index]))
                    count += 1
                }
            }
        }
        return Double(difference) / Double(count)
    }
}
