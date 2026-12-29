// version: 1.2
// author: wilbur
// decription: 相似度接入集成检查 S01–S10：数据映射、日期、原生对照、来源、取消、拒绝、重组、对数与构建

import CoreGraphics
import Foundation
import ImageIO

enum checkSimilarity {
    @MainActor
    static func analyze(_ run: checkRun, _ store: appStore, source: groupingSource = .similarity,
                        config: similarityBridgeConfig = .coreDefault,
                        derivation: similarityBridgeCheckDerivation = .none)
        async -> (analysisOutcome, nativeDump?, UUID) {
        let requestId = UUID()
        run.bridge.plan(requestId: requestId, config: config, derivation: derivation)
        let outcome = await store.reanalyzeForCheck(source: source, requestId: requestId)
        let url = checkSupport.nativeURL(run.output, requestId)
        let dump = try? checkSupport.loadNativeDump(url)
        return (outcome, dump, requestId)
    }

    @MainActor
    static func lastRequestId(_ run: checkRun) -> UUID? {
        run.bridge.stageEvents().last?.requestId
    }

    @MainActor
    static func published(_ outcome: analysisOutcome) -> groupingSnapshot? {
        if case .published(let snapshot) = outcome { return snapshot }
        return nil
    }

    @MainActor
    static func failure(_ outcome: analysisOutcome) -> libraryFailure? {
        if case .failed(let failure) = outcome { return failure }
        return nil
    }

    static func message(_ outcome: analysisOutcome) -> String {
        if case .failed(let failure) = outcome { return failure.message }
        return "未失败"
    }

    static func failureText(_ failure: libraryFailure?) -> String {
        failure?.message ?? "未失败"
    }

    static func codeText(_ failure: libraryFailure?) -> Int {
        failure?.code.rawValue ?? -1
    }

    static func reasonText(_ reason: libraryFailure.reason?) -> Int {
        reason?.rawValue ?? -1
    }

    static func sourceText(_ summary: photoAnalysisSummary?) -> String {
        summary?.usedSource?.rawValue ?? "无"
    }

    static func scoreText(_ value: Double?) -> String {
        value.map { String($0) } ?? "无"
    }

    @MainActor
    static func deriveDirectory(_ run: checkRun, _ name: String, count: Int,
                                paired: Bool = false) throws -> URL {
        let directory = try run.derivedDirectory(name)
        let names = try checkSupport.fileNames(run.input)
            .filter { ($0 as NSString).pathExtension.lowercased() == "jpg" }
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        guard names.count >= count else { throw checkError.setup("真实图库 JPG 数量不足 \(count)") }
        for index in 0..<count {
            let source = run.input.appendingPathComponent(names[index])
            let stem = (names[index] as NSString).deletingPathExtension
            try FileManager.default.copyItem(at: source, to: directory.appendingPathComponent("\(stem).JPG"))
            if paired {
                let raw = run.input.appendingPathComponent("\(stem).RW2")
                try FileManager.default.copyItem(at: raw, to: directory.appendingPathComponent("\(stem).RW2"))
            }
        }
        return directory
    }

    @MainActor
    static func writeDownsampled(_ run: checkRun, to destination: URL, longEdge: Int) throws {
        let names = try checkSupport.fileNames(run.input).filter { $0 == "P1004658.JPG" }
        guard let name = names.first else { throw checkError.setup("真实图库缺少 P1004658.JPG") }
        let source = run.input.appendingPathComponent(name)
        guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil) else {
            throw checkError.setup("无法打开 \(source.path)")
        }
        let index = CGImageSourceGetPrimaryImageIndex(imageSource)
        guard let image = CGImageSourceCreateImageAtIndex(imageSource, index, nil) else {
            throw checkError.setup("无法解码 \(source.path)")
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, index, nil) as? [String: Any] ?? [:]
        let orientation = (properties[kCGImagePropertyOrientation as String] as? Int) ?? 1
        let scale = Double(longEdge) / Double(max(image.width, image.height))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw checkError.setup("无法创建位图上下文")
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        guard let rendered = context.makeImage(),
              let destinationWriter = CGImageDestinationCreateWithURL(destination as CFURL, "public.jpeg" as CFString, 1, nil) else {
            throw checkError.setup("无法写出 \(destination.path)")
        }
        let attributes: [CFString: Any] = [kCGImagePropertyOrientation: orientation,
                                           kCGImageDestinationEmbedThumbnail: false]
        CGImageDestinationAddImage(destinationWriter, rendered, attributes as CFDictionary)
        guard CGImageDestinationFinalize(destinationWriter) else {
            throw checkError.setup("无法完成写出 \(destination.path)")
        }
    }

    static func geometry(_ url: URL) -> (width: Int, height: Int, orientation: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard index < CGImageSourceGetCount(source),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any] else { return nil }
        let width = (properties[kCGImagePropertyPixelWidth as String] as? Int) ?? 0
        let height = (properties[kCGImagePropertyPixelHeight as String] as? Int) ?? 0
        let orientation = (properties[kCGImagePropertyOrientation as String] as? Int) ?? 1
        return (width, height, orientation)
    }

    static func effectiveLongEdge(_ geometry: (width: Int, height: Int, orientation: Int)) -> Int {
        geometry.orientation >= 5 ? max(geometry.height, geometry.width) : max(geometry.width, geometry.height)
    }

    @MainActor
    static func compare(_ log: checkRecorder, _ dump: nativeDump, _ snapshot: groupingSnapshot,
                        _ label: String) -> Int {
        var compared = 0
        func expect(_ condition: Bool, _ message: String) {
            compared += 1
            log.expect(condition, "\(label) \(message)")
        }
        expect(dump.requestId == snapshot.requestId.uuidString, "请求 ID 一致")
        expect(dump.libraryId == snapshot.libraryId, "图库 ID 一致")
        expect(dump.manifestRevision == snapshot.manifestRevision.uuidString, "清单版本一致")
        expect(dump.algorithmVersion == snapshot.algorithmVersion, "算法版本一致（\(dump.algorithmVersion)）")
        expect(dump.featureFingerprint == snapshot.featureFingerprint, "特征指纹一致（\(dump.featureFingerprint)）")
        expect(dump.evidenceFingerprint == snapshot.evidenceFingerprint, "证据指纹一致（\(dump.evidenceFingerprint)）")
        expect(dump.configFingerprint == snapshot.configFingerprint, "配置指纹一致（\(dump.configFingerprint)）")
        if let retrieval = dump.retrievalFingerprint {
            expect(!retrieval.isEmpty, "检索指纹非空（\(retrieval)）")
        }
        expect(dump.config.featureThreads == 8 && dump.config.pairThreads == 6,
               "执行线程数为特征 8、照片对 6（特征 \(dump.config.featureThreads)、照片对 \(dump.config.pairThreads)）")
        let known = snapshot.days.filter { !$0.dayKey.isEmpty }
        let expectedAscending = Array(known.map(\.dayKey).reversed())
        expect(dump.days.map(\.dayKey) == expectedAscending, "原生日期升序与发布降序一一对应")
        for native in dump.days {
            guard let day = snapshot.days.first(where: { $0.dayKey == native.dayKey }) else {
                log.fail("\(label) 发布结果缺少日期 \(native.dayKey)")
                continue
            }
            expect(day.timeFallbackCount == Int(native.timeFallbackCount),
                   "日期 \(native.dayKey) 回退数一致（\(native.timeFallbackCount)）")
            if native.normalMembers.isEmpty {
                expect(day.normalGroup == nil, "日期 \(native.dayKey) 无正常组")
            } else {
                guard let normal = day.normalGroup else {
                    log.fail("\(label) 日期 \(native.dayKey) 缺少正常组")
                    continue
                }
                expect(normal.memberIds == native.normalMembers, "日期 \(native.dayKey) 正常组成员与顺序一致")
                let expected = stableGroupId(kind: .normal, libraryId: snapshot.libraryId, dayKey: native.dayKey,
                                             memberIds: native.normalMembers)
                expect(normal.groupId == expected, "日期 \(native.dayKey) 正常组 ID 按应用规则重算一致")
            }
            expect(day.similarGroups.count == native.similarGroups.count,
                   "日期 \(native.dayKey) 相似组数量一致（\(native.similarGroups.count)）")
            for (index, nativeGroup) in native.similarGroups.enumerated() where day.similarGroups.indices.contains(index) {
                let group = day.similarGroups[index]
                expect(group.groupId == nativeGroup.groupId, "相似组 \(nativeGroup.groupId) 原始 ID 一致")
                expect(group.memberIds == nativeGroup.members, "相似组 \(nativeGroup.groupId) 成员与顺序一致")
                let normalized = nativeGroup.minPairScore == Double(1).nextUp
                expect(nativeGroup.minPairScoreNormalized == normalized,
                       "相似组 \(nativeGroup.groupId) 的归一化标识与原始分数一致")
                let expectedScore = normalized ? 1.0 : nativeGroup.minPairScore
                let publishedScore = group.minPairScore.map { String($0) } ?? "无"
                expect(group.minPairScore == expectedScore,
                       "相似组 \(nativeGroup.groupId) 最低分一致（原生 \(nativeGroup.minPairScore)，发布 \(publishedScore)）")
                expect(group.minPairFirst == nativeGroup.minPairFirst && group.minPairSecond == nativeGroup.minPairSecond,
                       "相似组 \(nativeGroup.groupId) 最低分照片对一致")
            }
            expect(day.failures == native.failures.map { photoFailure(photoId: $0.photoId, reason: $0.reason) },
                   "日期 \(native.dayKey) 失败照片与原因一致（\(native.failures.count)）")
            guard let summaries = day.photoSummaries else {
                log.fail("\(label) 日期 \(native.dayKey) 缺少首次摘要")
                continue
            }
            expect(summaries.count == native.photos.count, "日期 \(native.dayKey) 首次摘要数量一致")
            expect(summaries.map(\.photoId) == native.photos.map(\.photoId), "日期 \(native.dayKey) 首次摘要顺序与原生一致")
            expect(summaries.map(\.photoId) == day.orderedIds, "日期 \(native.dayKey) 首次摘要与日内有序 ID 同序")
            for (index, nativePhoto) in native.photos.enumerated() where summaries.indices.contains(index) {
                let summary = summaries[index]
                expect(summary.analyzed == nativePhoto.analyzed, "照片 \(nativePhoto.photoId) 的 analyzed 一致")
                let expectedSource = nativePhoto.analyzed ? sourceKind(rawValue: nativePhoto.usedSource) : nil
                let publishedSource = summary.usedSource?.rawValue ?? "nil"
                expect(summary.usedSource == expectedSource,
                       "照片 \(nativePhoto.photoId) 的实际来源一致（原生 \(nativePhoto.usedSource)，发布 \(publishedSource)）")
                expect(summary.sourceWidth == nativePhoto.sourceWidth && summary.sourceHeight == nativePhoto.sourceHeight,
                       "照片 \(nativePhoto.photoId) 的有效宽高一致（\(nativePhoto.sourceWidth)×\(nativePhoto.sourceHeight)）")
                expect(summary.keypoints == nativePhoto.keypoints && summary.weakKeypoints == nativePhoto.weakKeypoints,
                       "照片 \(nativePhoto.photoId) 的关键点数一致（\(nativePhoto.keypoints)/\(nativePhoto.weakKeypoints)）")
                expect(summary.quality.exposureGood == nativePhoto.quality.exposureGood
                       && summary.quality.medianLuma == nativePhoto.quality.medianLuma
                       && summary.quality.activeCells == nativePhoto.quality.activeCells
                       && summary.quality.sharpness == nativePhoto.quality.sharpness,
                       "照片 \(nativePhoto.photoId) 的四项质量值一致")
            }
            guard let pairs = day.pairSummary else {
                log.fail("\(label) 日期 \(native.dayKey) 缺少照片对汇总")
                continue
            }
            expect(pairs.totalPairs == native.pairSummary.totalPairs,
                   "日期 \(native.dayKey) 照片对总数一致（\(native.pairSummary.totalPairs)）")
            if let compared = native.pairSummary.comparedPairs, let skipped = native.pairSummary.skippedPairs {
                expect(compared + skipped == native.pairSummary.totalPairs
                       && pairs.comparedPairs == compared && pairs.skippedPairs == skipped,
                       "日期 \(native.dayKey) 稀疏已比较与跳过对数一致（\(compared) + \(skipped)）")
            }
            expect(pairs.sourceUnavailableCount == native.pairSummary.sourceUnavailableCount
                   && pairs.computeFailedCount == native.pairSummary.computeFailedCount,
                   "日期 \(native.dayKey) 不可用与计算失败对数一致")
            let diagnostics = native.pairSummary.diagnostics.map {
                pairDiagnostic(first: $0.first, second: $0.second, reason: $0.reason, details: $0.details)
            }
            expect(pairs.diagnostics == diagnostics,
                   "日期 \(native.dayKey) 诊断照片对、原因、明细和顺序一致（\(diagnostics.count)）")
            if let retrieval = native.retrieval {
                expect(retrieval.totalPairs == native.pairSummary.totalPairs
                       && retrieval.comparedPairs + retrieval.skippedPairs == retrieval.totalPairs
                       && retrieval.comparedPairs == (native.pairSummary.comparedPairs ?? retrieval.comparedPairs)
                       && retrieval.skippedPairs == (native.pairSummary.skippedPairs ?? retrieval.skippedPairs)
                       && (retrieval.indexMode == nil || retrieval.indexMode == "exact" || retrieval.indexMode == "hnsw")
                       && retrieval.indexVersion?.isEmpty != true,
                       "日期 \(native.dayKey) 检索计数与索引诊断自洽（\(retrieval.mode) 比较 \(retrieval.comparedPairs)/\(retrieval.totalPairs)）")
            }
        }
        return compared
    }
}

enum similarityScenarios {
    @MainActor
    static func s01(_ run: checkRun, _ log: checkRecorder) async throws {
        let targets: [(String, URL?)] = [
            ("scan", run.fixtureRoot("scan")), ("access", run.fixtureRoot("access")),
            ("formatsA", run.fixtureRoot("formats")), ("formatsB", run.fixtureRoot("formats", 1)),
            ("names", run.fixtureRoot("names")),
        ]
        for (label, url) in targets {
            guard let url else { log.skip("缺少 \(label) 样本"); continue }
            try await s01Mapping(run, log, label, url)
        }
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, run.input, mode: .preview)
        guard let library = store.state.library else {
            log.fail("真实图库未被接受")
            return
        }
        let photos = try await metadataReader.enrich(library: library, requestId: UUID()) { _, _ in }
        log.expect(photos.count == 136 && photos.allSatisfy(\.isPaired), "真实图库 136 对补全后仍为 136 张")
        log.expect(photos.allSatisfy { $0.captured.source == .rawCapture }, "真实图库全部取 RAW 拍摄时间")
        let rawSizes = Set(photos.compactMap { photo in
            photo.files.first { $0.kind == .raw }.map { "\($0.pixelWidth)×\($0.pixelHeight)" }
        })
        log.measured("真实图库 RAW 原始尺寸", rawSizes.sorted().joined(separator: "、"))
        try requestScenarios.verify(library, photos: photos)
        log.pass("真实图库的 136 张照片与 272 个源逐项核对请求 DTO、源版本和拍摄时间")
    }

    @MainActor
    static func s01Mapping(_ run: checkRun, _ log: checkRecorder, _ label: String, _ url: URL) async throws {
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, url, mode: .preview)
        guard let library = store.state.library, let root = library.manifest.root else {
            log.fail("\(label) 未被接受")
            return
        }
        var info = stat()
        guard lstat(root.path, &info) == 0 else {
            log.fail("\(label) 无法读取根目录属性")
            return
        }
        log.expect(root.device == UInt64(bitPattern: Int64(info.st_dev)) && root.inode == UInt64(info.st_ino),
                   "\(label) 根目录身份与 lstat 一致（\(root.path)）")
        log.expect(library.manifest.libraryId == stableIdentity.id([root.path]), "\(label) 图库 ID 由规范根路径生成")
        let photos = try await metadataReader.enrich(library: library, requestId: UUID()) { _, _ in }
        var ok = true
        for photo in photos {
            for file in photo.files {
                var fileInfo = stat()
                guard lstat(file.url.path, &fileInfo) == 0 else {
                    log.fail("\(label) 无法读取 \(file.relativeName)")
                    ok = false
                    continue
                }
                if file.version.byteSize != UInt64(fileInfo.st_size)
                    || file.version.inode != UInt64(fileInfo.st_ino)
                    || file.contentVersion != file.version.fingerprint {
                    log.fail("\(label) \(file.relativeName) 的扫描属性或版本摘要与实测不一致")
                    ok = false
                }
                if !file.url.path.hasPrefix("/") || file.relativeName.isEmpty {
                    log.fail("\(label) \(file.relativeName) 的路径或相对文件名无效")
                    ok = false
                }
            }
        }
        log.expect(ok, "\(label) 全部源文件的绝对路径、相对文件名、字节数、文件号与版本摘要对应原清单")
        try requestScenarios.verify(library, photos: photos)
        log.pass("\(label) 核对输入 DTO 的路径、源版本、尺寸、方向及完整拍摄时间")
        let paired = photos.filter(\.isPaired)
        log.expect(paired.allSatisfy { $0.files.contains { $0.kind == .raw } && $0.files.contains { $0.kind == .jpeg } },
                   "\(label) 配对照片同时含普通图像与 RAW")
        let requestId = UUID()
        run.bridge.plan(requestId: requestId)
        let outcome = await store.reanalyzeForCheck(source: .similarity, requestId: requestId)
        guard let snapshot = checkSimilarity.published(outcome),
              let dump = try? checkSupport.loadNativeDump(checkSupport.nativeURL(run.output, requestId)) else {
            log.fail("\(label) 未取得原生结果（\(String(describing: checkSimilarity.failure(outcome)?.message))）")
            return
        }
        let batches = try photoDayPartition.batches(photos)
        let known = batches.filter { !$0.dayKey.isEmpty }
        let expectedIds = known.reversed().flatMap { $0.photos.map(\.id) }
        let nativeIds = dump.days.flatMap { $0.photos.map(\.photoId) }
        log.expect(nativeIds == expectedIds, "\(label) 提交核心的已知日期照片序列与日期分区一致（\(nativeIds.count) 张）")
        log.expect(dump.libraryId == library.manifest.libraryId
                   && dump.manifestRevision == library.revision.uuidString,
                   "\(label) 原生请求绑定图库与清单版本")
        log.expect(snapshot.source == .similarity, "\(label) 发布来源为 similarity")
        if label == "names" {
            let names = photos.map(\.displayName)
            log.expect(names.contains("山野之行_01.JPG"), "names 中文名照片进入请求")
        }
    }

    @MainActor
    static func s02(_ run: checkRun, _ log: checkRecorder) async throws {
        guard let times = run.fixtureRoot("times"), let paired = run.fixtureRoot("pairedTimes") else {
            log.skip("缺少 times 或 pairedTimes 样本")
            return
        }
        for (label, url) in [("times", times), ("pairedTimes", paired)] {
            let store = run.makeStore()
            _ = try await checkFlow.importLibrary(run, store, url, mode: .preview)
            guard store.state.library != nil else {
                log.fail("\(label) 未被接受")
                continue
            }
            let requestId = UUID()
            run.bridge.plan(requestId: requestId)
            let outcome = await store.reanalyzeForCheck(source: .similarity, requestId: requestId)
            guard let snapshot = checkSimilarity.published(outcome) else {
                log.fail("\(label) 未发布快照：\(checkSimilarity.message(outcome))")
                continue
            }
            log.expect(snapshot.days.map(\.dayKey) == snapshot.days.map(\.dayKey).sorted(by: >),
                       "\(label) 日期降序排列")
            log.expect(snapshot.days.last?.dayKey.isEmpty != true || snapshot.days.dropLast().allSatisfy { !$0.dayKey.isEmpty },
                       "\(label) 未知日只出现在末尾")
            for day in snapshot.days where !day.dayKey.isEmpty {
                log.expect(day.photoSummaries?.map(\.photoId) == day.orderedIds,
                           "\(label) 日期 \(day.dayKey) 的首次摘要与日内有序 ID 同序")
                log.expect(day.pairSummary != nil, "\(label) 日期 \(day.dayKey) 带照片对汇总")
            }
            let unknown = snapshot.days.filter { $0.dayKey.isEmpty }
            log.expect(unknown.allSatisfy { $0.photoSummaries == nil && $0.pairSummary == nil && $0.similarGroups.isEmpty },
                       "\(label) 未知日无核心摘要、照片对汇总与相似组")
            log.expect(snapshot.algorithmVersion?.isEmpty == false, "\(label) 带算法版本")
            let reference = store.state.photosById.mapValues(\.captured)
            for photo in store.state.photosById.values.filter(\.isPaired).sorted(by: { $0.id < $1.id }) {
                for source in [displaySource.jpeg, .raw] {
                    let fresh = run.makeStore()
                    _ = try await checkFlow.importLibrary(run, fresh, url, mode: .preview)
                    guard let revision = fresh.state.library?.revision else { throw checkError.step("缺少已接受清单") }
                    fresh.send(.selectPhoto(photo.id))
                    fresh.send(.setSource(source))
                    let image = try await fresh.image(for: .init(revision: revision, photoId: photo.id, source: source, role: .single, longEdge: 640))
                    log.expect((source == .jpeg) == (image.source == .jpeg) && fresh.state.viewer.photoId == photo.id,
                               "\(photo.displayName) 首次挑选前实际显示 \(image.source.rawValue)")
                    fresh.send(.switchMode(.pick))
                    guard case .published(let first) = try await run.settleAnalysis(fresh) else { throw checkError.step("首次挑选失败") }
                    log.expect(fresh.state.photosById.mapValues(\.captured) == reference && first.days == snapshot.days,
                               "\(photo.displayName) 从 \(source.rawValue) 进入首次挑选，时间、顺序与分组一致")
                    photoImageService.shared.retire(revision: revision)
                }
            }
        }
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, times, mode: .preview)
        let requestId = UUID()
        run.bridge.plan(requestId: requestId)
        run.bridge.deriveRequest { request in
            let photos = request.photos.map { photo -> photoAsset in
                var copy = photo
                copy.captured = .missing
                return copy
            }
            return groupingRequest(requestId: request.requestId, libraryId: request.libraryId,
                                   manifestRevision: request.manifestRevision, rootIdentity: request.rootIdentity,
                                   photos: photos)
        }
        let outcome = await store.reanalyzeForCheck(source: .similarity, requestId: requestId)
        run.bridge.deriveRequest(nil)
        guard let snapshot = checkSimilarity.published(outcome) else {
            log.fail("全部未知未发布：\(checkSimilarity.message(outcome))")
            return
        }
        log.expect(snapshot.days.count == 1 && snapshot.days[0].dayKey.isEmpty, "全部未知时只有一个未知日")
        log.expect(snapshot.algorithmVersion == nil && snapshot.featureFingerprint == nil
                   && snapshot.evidenceFingerprint == nil && snapshot.configFingerprint == nil,
                   "全部未知时无算法版本与指纹")
        let traces = checkSupport.analysisTraces(run.productionTrace())
        log.expect(traces[requestId.uuidString] == nil, "全部未知时核心调用为零（原生追踪无该请求）")
        log.expect(!FileManager.default.fileExists(atPath: checkSupport.nativeURL(run.output, requestId).path),
                   "全部未知时不产生原生落盘")
    }

    @MainActor
    static func s03(_ run: checkRun, _ log: checkRecorder) async throws {
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, run.input, mode: .preview)
        guard store.state.library != nil else {
            log.fail("真实图库未被接受")
            return
        }
        let requestId = UUID()
        run.bridge.plan(requestId: requestId)
        let inputURL = run.output.appendingPathComponent("request-\(requestId.uuidString).json")
        let started = Date()
        let outcome = await similarityGroupingProvider.$inspectRequest.withValue({ request, value in
            try requestScenarios.inspect(request, value, output: inputURL)
        }) {
            await store.reanalyzeForCheck(source: .similarity, requestId: requestId)
        }
        let elapsed = Date().timeIntervalSince(started)
        log.expect(FileManager.default.fileExists(atPath: inputURL.path), "同次原生请求逐项核对并记录源版本及日内顺序")
        log.attach(inputURL)
        guard let snapshot = checkSimilarity.published(outcome) else {
            log.fail("真实图库相似度分析未发布：\(checkSimilarity.message(outcome))")
            return
        }
        log.measured("真实图库分析耗时", String(format: "%.1f", elapsed) + " 秒")
        let url = checkSupport.nativeURL(run.output, requestId)
        guard let dump = try? checkSupport.loadNativeDump(url) else {
            log.fail("缺少原生落盘文件：\(url.path)")
            return
        }
        log.attach(url)
        let compared = checkSimilarity.compare(log, dump, snapshot, "真实图库")
        log.measured("逐字段比对数", "\(compared)")
        log.expect(dump.totalPairs == 9180, "单日 136 张的照片对总数为 9180（实测 \(dump.totalPairs)）")
        log.expect(snapshot.days.count == 1 && snapshot.days[0].dayKey == "2026-12-20", "真实图库只有一个拍摄日")
        guard let day = snapshot.days.first else {
            log.fail("发布结果缺少真实图库日期")
            return
        }
        log.expect(day.orderedIds.count == 136 && store.state.snapshot == snapshot, "发布到应用的快照覆盖 136 张")
        log.expect(day.similarGroups.count == 27 && day.similarGroups.flatMap(\.memberIds).count == 65
                   && day.normalGroup?.memberIds.count == 71 && day.failures.isEmpty, "实际分组与标定数量一致")
        log.measured("真实分组", "相似组 \(day.similarGroups.count)，相似成员 \(day.similarGroups.reduce(0) { $0 + $1.memberIds.count })，正常组 \(day.normalGroup?.memberIds.count ?? 0)，失败 \(day.failures.count)")
        let progress = run.bridge.progressEvents().filter { $0.requestId == requestId && $0.stage == .analysis }
        if let last = progress.last {
            log.expect(last.photosTotal == 136, "进度照片分母为 136（实测 \(last.photosTotal)）")
            log.expect(last.pairsTotal == 9180, "进度照片对分母为 9180（实测 \(last.pairsTotal)）")
            log.expect(last.daysTotal == 1, "进度日期分母为 1（实测 \(last.daysTotal)）")
            log.expect(progress.contains { $0.photosDone > 0 && $0.photosDone < $0.photosTotal && $0.pairsDone == 0 },
                       "首个照片块提取完成前已收到有效进度")
            log.expect(zip(progress, progress.dropFirst()).allSatisfy { previous, next in
                previous.photosDone <= next.photosDone && previous.pairsDone <= next.pairsDone && previous.daysDone <= next.daysDone
            }, "提取张数、比较对数和分组天数各自单调递增")
            log.expect(progress.allSatisfy { $0.photosDone <= $0.photosTotal && $0.pairsDone <= $0.pairsTotal && $0.daysDone <= $0.daysTotal }, "各次分析进度均未超过总量")
        } else {
            log.fail("未收到原生进度事件")
        }
        log.skip("联调 App 的真实组内左右对比需要界面，由集成阶段的 GUI 检查执行")
    }

    @MainActor
    static func s04(_ run: checkRun, _ log: checkRecorder) async throws {
        let pair = try checkSimilarity.deriveDirectory(run, "s04-pair", count: 1, paired: true)
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, pair, mode: .preview)
        guard store.state.library != nil else {
            log.fail("单对样本未被接受")
            return
        }
        var fingerprints: [String: String] = [:]
        for (label, config) in [("coreDefault", similarityBridgeConfig.coreDefault),
                                ("jpegOnly", .jpegOnly),
                                ("rawPreviewOnly", .rawPreviewOnly),
                                ("rawDecodeOnly", .rawDecodeOnly),
                                ("rawHighMinimum", .rawHighMinimum)] {
            let (outcome, dump, requestId) = await checkSimilarity.analyze(run, store, config: config)
            guard let snapshot = checkSimilarity.published(outcome), let dump else {
                log.fail("\(label) 未发布：\(checkSimilarity.message(outcome))")
                continue
            }
            log.attach(checkSupport.nativeURL(run.output, requestId))
            fingerprints[label] = dump.configFingerprint
            log.expect(dump.configIdentifier == label, "\(label) 原生配置标识为 \(dump.configIdentifier)")
            _ = checkSimilarity.compare(log, dump, snapshot, label)
            let summary = snapshot.days.first?.photoSummaries?.first
            log.expect(summary?.analyzed == true, "\(label) 照片首次提取成功")
            let expected: sourceKind = label == "jpegOnly" ? .jpeg
                : (label == "rawPreviewOnly" ? .rawPreview : (label == "coreDefault" ? .jpeg : .rawDecode))
            log.expect(summary?.usedSource == expected,
                       "\(label) 实际来源为 \(expected.rawValue)（实测 \(checkSimilarity.sourceText(summary))）")
            if label == "rawDecodeOnly" || label == "rawHighMinimum" {
                log.expect(summary?.sourceWidth == 4000 && summary?.sourceHeight == 6000,
                           "\(label) RAW 主图方向校正后为 4000×6000（实测 \(summary?.sourceWidth ?? 0)×\(summary?.sourceHeight ?? 0)）")
            }
            if label == "rawPreviewOnly" {
                log.expect(summary?.sourceWidth == 1280 && summary?.sourceHeight == 1920,
                           "rawPreviewOnly 内嵌预览校正后为 1280×1920（实测 \(summary?.sourceWidth ?? 0)×\(summary?.sourceHeight ?? 0)）")
            }
            log.expect(dump.config.minSourceLongEdge == (label == "rawHighMinimum" ? 6001 : 1600),
                       "\(label) 最低来源长边为 \(dump.config.minSourceLongEdge)")
            if label == "rawHighMinimum" {
                log.expect(fingerprints["coreDefault"] != dump.configFingerprint, "rawHighMinimum 的配置指纹与正式配置不同")
            }
        }
        let (invalid, _, _) = await checkSimilarity.analyze(run, store, config: .emptySourceOrder)
        log.expect(checkSimilarity.failure(invalid)?.code == .invalid,
                   "emptySourceOrder 按无效配置拒绝（实测 \(checkSimilarity.message(invalid))）")
        let (first, firstDump, _) = await checkSimilarity.analyze(run, store)
        let (second, secondDump, _) = await checkSimilarity.analyze(run, store)
        if let firstDump, let secondDump, checkSimilarity.published(first) != nil, checkSimilarity.published(second) != nil {
            log.expect(firstDump.days.map { $0.photos.map(\.photoId) } == secondDump.days.map { $0.photos.map(\.photoId) }
                       && firstDump.days.map { $0.photos.map(\.keypoints) } == secondDump.days.map { $0.photos.map(\.keypoints) }
                       && firstDump.configFingerprint == secondDump.configFingerprint,
                       "同一配置连续两次分析的结果一致")
        } else {
            log.fail("同配置重复分析未取得结果")
        }

        guard let times = run.fixtureRoot("times") else {
            log.skip("缺少 times 样本，f.HEIC 未执行")
            return
        }
        let heicStore = run.makeStore()
        _ = try await checkFlow.importLibrary(run, heicStore, times, mode: .preview)
        let (heicOutcome, heicDump, heicId) = await checkSimilarity.analyze(run, heicStore)
        if let snapshot = checkSimilarity.published(heicOutcome), let heicDump {
            log.attach(checkSupport.nativeURL(run.output, heicId))
            let fId = try checkFlow.photoId(heicStore, "f.HEIC")
            let summary = snapshot.days.flatMap { $0.photoSummaries ?? [] }.first { $0.photoId == fId }
            log.expect(summary?.analyzed == false && summary?.usedSource == nil,
                       "f.HEIC 首次提取失败且实际来源为 nil（实测 analyzed \(summary?.analyzed ?? true)）")
            log.expect(snapshot.days.flatMap { $0.failures }.contains { $0.photoId == fId }, "f.HEIC 有失败记录")
            let compared = checkSimilarity.compare(log, heicDump, snapshot, "times")
            log.measured("times 逐字段比对数", "\(compared)")
        } else {
            log.fail("times 未发布：\(checkSimilarity.message(heicOutcome))")
        }

        let derived: URL
        if let lowPair = run.fixtureRoot("lowPair") {
            derived = lowPair
        } else {
            derived = try run.derivedDirectory("s04-lowPair")
            try checkSimilarity.writeDownsampled(run, to: derived.appendingPathComponent("small.JPG"), longEdge: 1200)
            try FileManager.default.copyItem(at: run.input.appendingPathComponent("P1004658.RW2"),
                                             to: derived.appendingPathComponent("small.RW2"))
        }
        guard let geometry = checkSimilarity.geometry(derived.appendingPathComponent("small.JPG")) else {
            throw checkError.step("无法读回低分辨率 JPG")
        }
        log.expect(checkSimilarity.effectiveLongEdge(geometry) == 1200,
                   "small.JPG 存储 \(geometry.width)×\(geometry.height) 方向 \(geometry.orientation) 校正后长边 1200")
        let lowStore = run.makeStore()
        _ = try await checkFlow.importLibrary(run, lowStore, derived, mode: .preview)
        let (lowOutcome, _, lowId) = await checkSimilarity.analyze(run, lowStore)
        if let snapshot = checkSimilarity.published(lowOutcome) {
            log.attach(checkSupport.nativeURL(run.output, lowId))
            let summary = snapshot.days.first?.photoSummaries?.first
            log.expect(summary?.analyzed == true && summary?.usedSource == .rawPreview,
                       "低分辨率 JPG 回退到 rawPreview（实测 \(checkSimilarity.sourceText(summary))）")
            log.expect(summary?.sourceWidth == 1280 && summary?.sourceHeight == 1920,
                       "回退来源的有效尺寸为 1280×1920（实测 \(summary?.sourceWidth ?? 0)×\(summary?.sourceHeight ?? 0)）")
        } else {
            log.fail("派生低分辨率样本未发布：\(checkSimilarity.message(lowOutcome))")
        }
        if let directory = run.fixtureRoot("orientation") {
            try await verifyOrientation(run, log, directory)
        } else { log.skip("缺少方向样本") }
        log.skip("真实图库的 RAW 内嵌预览仅有 1920×1280，缺少其他分辨率实物")
    }

    @MainActor
    private static func verifyOrientation(_ run: checkRun, _ log: checkRecorder, _ directory: URL) async throws {
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, directory, mode: .preview)
        guard let library = store.state.library else { throw checkError.step("方向样本未被接受") }
        let expected = ["RGBW", "GRWB", "WBGR", "BWRG", "RBGW", "BRWG", "WGBR", "GWRB"]
        let (outcome, dump, id) = await checkSimilarity.analyze(run, store)
        guard let snapshot = checkSimilarity.published(outcome), let dump else { throw checkError.step("方向样本未发布") }
        log.attach(checkSupport.nativeURL(run.output, id))
        _ = checkSimilarity.compare(log, dump, snapshot, "方向")
        let summaries = snapshot.days.flatMap { $0.photoSummaries ?? [] }
        for orientation in 1...8 {
            let name = String(format: "corner_%02d.JPG", orientation)
            let photo = try checkFlow.photoId(store, name)
            let image = try await store.image(for: .init(revision: library.revision, photoId: photo, source: .jpeg, role: .single, longEdge: 1200)).pixels
            let x = image.width / 40
            let y = image.height / 40
            let points = [(x, y), (image.width - x, y), (x, image.height - y), (image.width - x, image.height - y)]
            let colors = points.map { position -> String in
                guard let (red, green, blue) = checkFixtures.samplePixel(image, x: position.0, y: position.1) else { return "?" }
                if min(red, green, blue) > 200 { return "W" }
                if red > 200 && max(green, blue) < 50 { return "R" }
                if green > 200 && max(red, blue) < 50 { return "G" }
                if blue > 200 && max(red, green) < 50 { return "B" }
                return "?"
            }.joined()
            let summary = summaries.first { $0.photoId == photo }
            log.expect(colors == expected[orientation - 1] && image.width == (orientation < 5 ? 6000 : 4000)
                       && image.height == (orientation < 5 ? 4000 : 6000), "EXIF \(orientation) 原图四角 \(colors)，完整尺寸 \(image.width)×\(image.height)")
            log.expect(summary?.sourceWidth == (orientation < 5 ? 6000 : 4000) && summary?.sourceHeight == (orientation < 5 ? 4000 : 6000),
                       "EXIF \(orientation) 分析来源校正尺寸 \(summary?.sourceWidth ?? 0)×\(summary?.sourceHeight ?? 0)")
        }
    }

    @MainActor
    static func s05(_ run: checkRun, _ log: checkRecorder) async throws {
        let small = try checkSimilarity.deriveDirectory(run, "s05-small", count: 2)
        let occupier = try checkSimilarity.deriveDirectory(run, "s05-occupier", count: 30)
        let coordinator = resourceCoordinator.shared
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, small, mode: .preview)
        guard store.state.library != nil else {
            log.fail("小样本未被接受")
            return
        }
        let pause = checkPause()
        let once = checkOnce()
        run.bridge.onStage { stage, _ in
            guard stage == .beforeProvider, once.take() else { return }
            await pause.markReached()
            _ = await pause.wait()
        }
        let task = Task { @MainActor in await store.reanalyzeForCheck(source: .similarity) }
        try await checkFlow.waitReached(pause, "启动前")
        store.send(.cancel)
        await pause.release()
        let cancelled = await task.value
        run.bridge.onStage(nil)
        log.expect({ if case .cancelled = cancelled { return true }; return false }(), "启动前取消生效")
        log.expect(store.state.snapshot == nil, "启动前取消后未发布快照")

        let registrationId = UUID()
        let beforeRegistration = await similarityGroupingProvider.$beforeHandleRegistration.withValue({
            withUnsafeCurrentTask { $0?.cancel() }
        }) {
            await store.reanalyzeForCheck(source: .similarity, requestId: registrationId)
        }
        log.expect({ if case .cancelled = beforeRegistration { return true }; return false }(), "原生已接管且尚未注册句柄时取消")
        try await run.waitUntil("句柄注册前取消资源归还", timeout: 30) {
            let usage = coordinator.usage()
            return usage.analysis.running + usage.analysis.waiting == 0 && usage.analysisBytes + usage.callbackBytes == 0
        }
        let registrationEvents = checkSupport.analysisTraces(run.productionTrace())[registrationId.uuidString] ?? []
        log.expect(registrationEvents.filter { $0.contains("event=completion") }.count == 1, "句柄注册前取消仅交付一次终态")

        let progressOnce = checkOnce()
        run.bridge.onProgress { progress in
            guard progress.stage == .analysis, progress.photosDone > 0 || progress.pairsDone > 0,
                  progressOnce.take() else { return }
            Task { @MainActor in store.send(.cancel) }
        }
        let during = await store.reanalyzeForCheck(source: .similarity)
        run.bridge.onProgress(nil)
        log.expect({ if case .cancelled = during { return true }; return false }(), "计算期间取消生效")

        for stage in [appFlowCheckStage.afterProvider, .beforePublish] {
            let stagePause = checkPause()
            let stageOnce = checkOnce()
            run.bridge.onStage { current, _ in
                guard current == stage, stageOnce.take() else { return }
                await stagePause.markReached()
                _ = await stagePause.wait()
            }
            let stageTask = Task { @MainActor in await store.reanalyzeForCheck(source: .similarity) }
            try await checkFlow.waitReached(stagePause, "\(stage)")
            store.send(.cancel)
            await stagePause.release()
            let outcome = await stageTask.value
            run.bridge.onStage(nil)
            log.expect({ if case .cancelled = outcome { return true }; return false }(), "\(stage) 阶段取消生效")
            log.expect(store.state.snapshot == nil, "\(stage) 阶段取消后未发布快照")
        }

        let occupierStore = run.makeStore()
        _ = try await checkFlow.importLibrary(run, occupierStore, occupier, mode: .preview)
        guard occupierStore.state.library != nil else {
            log.fail("占位样本未被接受")
            return
        }
        coordinator.resetPeaks()
        let occupierTask = Task { @MainActor in await occupierStore.reanalyzeForCheck(source: .similarity) }
        try await run.waitUntil("占位批次开始分析", timeout: 30) { coordinator.usage().analysis.running == 1 }
        for round in 1...3 {
            let queuedTask = Task { @MainActor in await store.reanalyzeForCheck(source: .similarity) }
            try await run.waitUntil("第 \(round) 轮排队", timeout: 60) {
                coordinator.usage().analysis.waiting == 1
            }
            store.send(.cancel)
            let outcome = await queuedTask.value
            log.expect({ if case .cancelled = outcome { return true }; return false }(), "第 \(round) 轮排队取消在前项退出前完成")
            let queuedUsage = coordinator.usage()
            log.expect(queuedUsage.analysis.running == 1 && queuedUsage.analysis.waiting == 0, "第 \(round) 轮取消后执行位仍为 1 且等待项归零")
        }
        let released = await store.reanalyzeForCheck(source: .similarity)
        log.expect(checkSimilarity.published(released) != nil, "最后一次放行成功发布")
        let occupierOutcome = await occupierTask.value
        log.expect(checkSimilarity.published(occupierOutcome) != nil, "占位长批次完成")
        let usage = coordinator.usage()
        log.expect(usage.analysis.peakRunning <= 1 && usage.analysis.peakWaiting <= 1,
                   "分析执行峰值 \(usage.analysis.peakRunning)、等待峰值 \(usage.analysis.peakWaiting) 均不超过 1")
        log.expect(usage.analysis.running == 0 && usage.analysis.waiting == 0, "全部请求结束后分析位置归还")
        log.expect(usage.peakAnalysisBytes <= coordinator.currentBudget.analysisBytes,
                   "分析字节峰值 \(usage.peakAnalysisBytes) 不超过预算 \(coordinator.currentBudget.analysisBytes)")

        var budget = coordinator.currentBudget
        budget.analysisBytes = 4096
        coordinator.setBudget(budget)
        let rejected = await store.reanalyzeForCheck(source: .similarity)
        log.expect(checkSimilarity.failure(rejected)?.code == .resources,
                   "预算不足在构造 DTO 前拒绝（实测 \(checkSimilarity.message(rejected))）")
        budget.analysisBytes = 1 << 20
        coordinator.setBudget(budget)
        let rejectedBeforeCore = await store.reanalyzeForCheck(source: .similarity)
        coordinator.setBudget(.initial)
        log.expect(checkSimilarity.failure(rejectedBeforeCore)?.code == .resources,
                   "峰值超出预算在进入核心前拒绝（实测 \(checkSimilarity.message(rejectedBeforeCore))）")
        log.expect(store.state.snapshot != nil, "预算拒绝后旧快照仍可用")

        let trace = run.productionTrace()
        let traces = checkSupport.analysisTraces(trace)
        var invalidRequests: [String] = []
        for (id, lines) in traces.sorted(by: { $0.key < $1.key }) {
            let entered = lines.filter { $0.contains("event=enter") }.count
            let exited = lines.filter { $0.contains("event=exit") }.count
            let completions = lines.filter { $0.contains("event=completion") }.count
            if completions != 1 || entered != exited || entered > 1 { invalidRequests.append(id) }
            log.note("请求 \(id)：进入 \(entered) 次、退出 \(exited) 次、"
                     + "完成 \(completions) 次、进度 \(lines.filter { $0.contains("event=progress") }.count) 条")
        }
        log.expect(!traces.isEmpty && invalidRequests.isEmpty, "原生记录中的各请求均完成一次，核心进入与退出成对，异常请求 \(invalidRequests)")
        let verifications = checkSupport.verificationTraces(trace)
        log.measured("Swift 整批复核记录", "\(verifications.count) 条")
        log.expect(usage.analysisBytes == 0 && usage.callbackBytes == 0, "分析及回调字节归零")
        try await nativeBoundaryScenarios.rawCancellation(run, log)
    }

    @MainActor
    static func s06(_ run: checkRun, _ log: checkRecorder) async throws {
        let pair = try run.derivedDirectory("s06-twoSame")
        let source = run.input.appendingPathComponent("P1004658.JPG")
        try FileManager.default.copyItem(at: source, to: pair.appendingPathComponent("one.JPG"))
        try FileManager.default.copyItem(at: source, to: pair.appendingPathComponent("two.JPG"))
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, pair, mode: .preview)
        guard store.state.library != nil else {
            log.fail("两副本样本未被接受")
            return
        }
        let baseline = await checkSimilarity.analyze(run, store)
        guard let snapshot = checkSimilarity.published(baseline.0), let dump = baseline.1 else {
            log.fail("基线分析未发布：\(checkSimilarity.message(baseline.0))")
            return
        }
        let group = snapshot.days.first?.similarGroups.first
        log.expect(group?.memberIds.count == 2, "两副本形成两张成员的相似组（实测 \(group?.memberIds.count ?? 0)）")
        log.attach(checkSupport.nativeURL(run.output, baseline.2))
        if let group, let native = dump.days.first?.similarGroups.first {
            log.measured("基线最低分", "原生 \(native.minPairScore)、归一化 \(native.minPairScoreNormalized)、发布 \(checkSimilarity.scoreText(group.minPairScore))")
        }
        let cases: [(String, similarityBridgeCheckDerivation, libraryFailure.reason?, Bool)] = [
            ("最低分上界一个 ULP", .scoreOneUlp, nil, true),
            ("最低分超过一个 ULP", .scoreBeyondUlp, .unreadable, false),
            ("最低分为负值", .scoreNegative, .unreadable, false),
            ("最低分非有限", .scoreNonFinite, .unreadable, false),
            ("最低分无穷", .scoreInfinite, .unreadable, false),
            ("组内判定改为 different", .groupVerdictDifferent, .unreadable, false),
            ("只改组内最低分", .minScoreOnly, .unreadable, false),
            ("只改最低分照片对", .minPairOnly, .unreadable, false),
            ("改一对证据指纹", .evidenceFingerprint, .unreadable, false),
            ("组内一对改为计算失败", .computeFailed, .calculation, false),
            ("首次成功却有失败记录", .refetchFailure, .unreadable, false),
            ("交换两张首次摘要", .summaryOrder, .unreadable, false),
            ("回退数加一", .fallbackCount, .unreadable, false),
            ("减少一条照片对记录", .pairCount, .unreadable, false),
            ("未关联失败照片的不可用对", .unavailableWithoutFailure, .unreadable, false),
        ]
        for (label, derivation, expected, shouldPublish) in cases {
            let previous = store.state.snapshot
            let (outcome, _, requestId) = await checkSimilarity.analyze(run, store, derivation: derivation)
            if shouldPublish {
                if let published = checkSimilarity.published(outcome) {
                    let score = published.days.first?.similarGroups.first?.minPairScore
                    log.expect(score == 1.0, "\(label) 通过且发布最低分归一为 1.0（实测 \(checkSimilarity.scoreText(score))）")
                } else {
                    log.fail("\(label) 应通过但被拒绝：\(checkSimilarity.message(outcome))")
                }
            } else {
                let failure = checkSimilarity.failure(outcome)
                log.expect(failure?.code == expected,
                           "\(label) 按 \(checkSimilarity.reasonText(expected)) 拒绝（实测 \(checkSimilarity.codeText(failure))：\(checkSimilarity.failureText(failure))）")
                log.expect(previous != nil && store.state.snapshot == previous,
                           "\(label) 拒绝后保留原快照")
            }
            log.attach(checkSupport.nativeURL(run.output, requestId))
        }
        let (invalid, _, _) = await checkSimilarity.analyze(run, store, config: .emptySourceOrder)
        log.expect(checkSimilarity.failure(invalid)?.code == .invalid, "emptySourceOrder 按 code 2 拒绝")

        for (label, index, expectFailed, expectUnavailable) in [("oneSide", 0, 0, 0), ("bothSides", 1, 2, 1), ("partial", 2, 1, 2)] {
            guard let root = run.fixtureRoot("damaged", index) else {
                log.skip("缺少 damaged/\(label) 样本")
                continue
            }
            let damagedStore = run.makeStore()
            _ = try await checkFlow.importLibrary(run, damagedStore, root, mode: .preview)
            let (outcome, _, requestId) = await checkSimilarity.analyze(run, damagedStore)
            guard let published = checkSimilarity.published(outcome) else {
                log.fail("damaged/\(label) 未发布：\(checkSimilarity.message(outcome))")
                continue
            }
            log.attach(checkSupport.nativeURL(run.output, requestId))
            let summaries = published.days.flatMap { $0.photoSummaries ?? [] }
            let failed = summaries.filter { !$0.analyzed }
            log.expect(failed.count == expectFailed,
                       "damaged/\(label) 首次提取失败 \(expectFailed) 张（实测 \(failed.count)）")
            log.expect(failed.allSatisfy { $0.usedSource == nil }, "damaged/\(label) 失败项无实际来源")
            let unavailable = published.days.reduce(UInt64(0)) { $0 + ($1.pairSummary?.sourceUnavailableCount ?? 0) }
            log.expect(unavailable == UInt64(expectUnavailable),
                       "damaged/\(label) 未比较 \(expectUnavailable) 对（实测 \(unavailable)）")
            log.expect(published.days.allSatisfy { $0.pairSummary?.computeFailedCount == 0 },
                       "damaged/\(label) 无计算失败对")
        }

        let changeRoot = try run.derivedDirectory("s06-change")
        try FileManager.default.copyItem(at: run.input.appendingPathComponent("P1004658.JPG"),
                                         to: changeRoot.appendingPathComponent("one.JPG"))
        try FileManager.default.copyItem(at: run.input.appendingPathComponent("P1004658.RW2"),
                                         to: changeRoot.appendingPathComponent("one.RW2"))
        try FileManager.default.copyItem(at: run.input.appendingPathComponent("P1004659.JPG"),
                                         to: changeRoot.appendingPathComponent("two.JPG"))
        let changeStore = run.makeStore()
        _ = try await checkFlow.importLibrary(run, changeStore, changeRoot, mode: .preview)
        let changeOnce = checkOnce()
        let moved = changeRoot.appendingPathComponent("moved-one.JPG")
        run.bridge.onProgress { progress in
            guard progress.stage == .analysis, progress.photosDone > 0, changeOnce.take() else { return }
            try? FileManager.default.moveItem(at: changeRoot.appendingPathComponent("one.JPG"), to: moved)
        }
        let changeOutcome = await changeStore.reanalyzeForCheck(source: .similarity)
        run.bridge.onProgress(nil)
        let changeFailure = checkSimilarity.failure(changeOutcome)
        log.expect(changeFailure?.code == .changed, "计算期间移走源文件按输入变化失败（实测 \(checkSimilarity.codeText(changeFailure))：\(checkSimilarity.failureText(changeFailure))）")
        log.expect(changeStore.state.invalidInputs.contains { scope in
            if case .source(_, let name, _) = scope { return name == "one.JPG" }
            return false
        }, "精确登记 one.JPG 的失效记录")
        log.expect(changeStore.state.snapshot == nil, "输入变化后未发布快照")
        try await nativeBoundaryScenarios.failures(run, log)
        try await deliveryScenarios.lateChange(run, log, replace: false)
        try await deliveryScenarios.lateChange(run, log, replace: true)
    }

    @MainActor
    static func s07(_ run: checkRun, _ log: checkRecorder) async throws {
        guard let trio = run.fixtureRoot("sameDay", 1), let quartet = run.fixtureRoot("sameDay", 2) else {
            log.skip("缺少 sameDay 样本")
            return
        }
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, quartet, mode: .preview)
        guard store.state.library != nil else {
            log.fail("四副本样本未被接受")
            return
        }
        let first = await checkSimilarity.analyze(run, store)
        guard let snapshot = checkSimilarity.published(first.0) else {
            log.fail("四副本首次分析未发布：\(checkSimilarity.message(first.0))")
            return
        }
        let group = snapshot.days.first?.similarGroups.first
        log.expect(group?.memberIds.count == 4, "四副本形成四张成员的相似组（实测 \(group?.memberIds.count ?? 0)）")
        guard let group else { return }
        let dayKey = snapshot.days[0].dayKey
        checkFlow.openGroup(store, day: dayKey, groupId: group.groupId)
        store.send(.decide(.keepRight))
        log.expect(!store.state.reviews.group(group.groupId).history.isEmpty, "在相似组提交一次真实决策")
        let second = await checkSimilarity.analyze(run, store)
        guard let regrouped = checkSimilarity.published(second.0) else {
            log.fail("四副本重新分析未发布：\(checkSimilarity.message(second.0))")
            return
        }
        let sameGroup = regrouped.days.flatMap(\.groups).first { $0.groupId == group.groupId }
        log.expect(sameGroup?.memberIds == group.memberIds, "相同配置下组 ID 与成员不变")
        log.expect(!store.state.reviews.group(group.groupId).history.isEmpty, "相同组沿用历史")
        checkFlow.openGroup(store, day: dayKey, groupId: group.groupId)
        let keptBefore = store.state.reviews.photo(group.memberIds[0]).disposition
        store.send(.undo)
        log.expect(store.state.reviews.photo(group.memberIds[0]).disposition == .pending, "重新分析后仍可实际撤回")
        log.expect(keptBefore == .deleted, "撤回前首张为删除标记")

        for remaining in [0, 1] {
            let changed = run.makeStore(dateOnly: true)
            guard case .published(let dates) = try await checkFlow.importLibrary(run, changed, trio, mode: .pick),
                  let oldDay = dates.days.first, let normal = oldDay.normalGroup, normal.memberIds.count == 3 else {
                log.fail("重组前缺少三张正常组")
                continue
            }
            checkFlow.openGroup(changed, day: oldDay.dayKey, groupId: normal.groupId)
            for _ in 0..<(3 - remaining) { changed.send(.decide(.keep)) }
            let before = changed.state.reviews.photos
            let outcome = await changed.reanalyzeForCheck(source: .similarity)
            guard let result = checkSimilarity.published(outcome), let day = result.days.first,
                  let similar = day.similarGroups.first, similar.memberIds.count == 3 else {
                log.fail("重组未形成三张相似组，\(checkSimilarity.message(outcome))")
                continue
            }
            checkFlow.openGroup(changed, day: day.dayKey, groupId: similar.groupId)
            log.expect(similar.groupId != normal.groupId && changed.state.reviews.group(normal.groupId).history.isEmpty,
                       "变化组清除原历史")
            log.expect(changed.state.reviews.photos == before && changed.state.pendingIds.count == remaining,
                       "重组保留照片状态及 \(remaining) 张待选")
            log.expect(!changed.state.canUndo, "变化组初始无撤回记录")
            if remaining == 0 {
                changed.send(.undo)
                log.expect(changed.state.route == .buffer && changed.state.pendingIds.isEmpty, "已完成组进入缓冲页且忽略撤回")
                continue
            }
            log.expect(changed.state.route == .review && !changed.state.isComparing, "单张待选进入单图挑选")
            changed.send(.decide(.keep))
            log.expect(changed.state.route == .buffer && changed.state.canUndo, "单图决策后进入缓冲页并可撤回")
            changed.send(.undo)
            log.expect(changed.state.pendingIds.count == 1 && !changed.state.canUndo, "撤回只恢复本步")
        }
    }

    @MainActor
    static func s08(_ run: checkRun, _ log: checkRecorder) async throws {
        guard let quartet = run.fixtureRoot("sameDay", 2) else {
            log.skip("缺少 sameDay/quartet 样本")
            return
        }
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, quartet, mode: .preview)
        guard store.state.library != nil else {
            log.fail("四张样本未被接受")
            return
        }
        let (outcome, dump, requestId) = await checkSimilarity.analyze(run, store)
        guard let snapshot = checkSimilarity.published(outcome), let dump else {
            log.fail("四张样本未发布：\(checkSimilarity.message(outcome))")
            return
        }
        log.attach(checkSupport.nativeURL(run.output, requestId))
        log.expect(dump.totalPairs == 6, "四张同日的照片对总数为 6（实测 \(dump.totalPairs)）")
        log.measured("峰值估算", "\(dump.peakEstimateBytes) 字节")
        guard let group = snapshot.days.first?.similarGroups.first else {
            log.fail("四张样本未形成相似组")
            return
        }
        checkFlow.openGroup(store, day: snapshot.days[0].dayKey, groupId: group.groupId)
        store.send(.decide(.keepRight))
        let coordinator = resourceCoordinator.shared
        var budget = coordinator.currentBudget
        budget.analysisBytes = 1 << 20
        coordinator.setBudget(budget)
        let rejected = await store.reanalyzeForCheck(source: .similarity)
        coordinator.setBudget(.initial)
        log.expect(checkSimilarity.failure(rejected)?.code == .resources,
                   "超限在进入核心前拒绝（实测 \(checkSimilarity.message(rejected))）")
        log.expect(store.state.snapshot?.requestId == snapshot.requestId, "超限后旧快照保留")
        log.expect(!store.state.reviews.group(group.groupId).history.isEmpty, "超限后原组历史保留")
        checkFlow.openGroup(store, day: snapshot.days[0].dayKey, groupId: group.groupId)
        store.send(.undo)
        log.expect(checkFlow.pending(store, group) == group.memberIds, "超限后原组仍可实际撤回")
        for name in ["loadThousand", "loadSameDay", "loadThreeDays"] {
            if let root = run.fixtureRoot(name) {
                try await loadScenarios.analyze(run, log, name, root)
            } else {
                log.skip("\(name) 负载需要 --heavy 或指定对应样本组")
            }
        }
    }

    @MainActor
    static func s09(_ run: checkRun, _ log: checkRecorder) async throws {
        let pair = try checkSimilarity.deriveDirectory(run, "s09-pair", count: 2, paired: true)
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, pair, mode: .preview)
        guard let library = store.state.library else {
            log.fail("样本未被接受")
            return
        }
        let (outcome, _, _) = await checkSimilarity.analyze(run, store)
        guard let snapshot = checkSimilarity.published(outcome) else {
            log.fail("样本未发布：\(checkSimilarity.message(outcome))")
            return
        }
        let before = snapshot.days.map { day in
            (day.dayKey, day.orderedIds, day.groups.map { ($0.groupId, $0.kind, $0.memberIds) })
        }
        let first = library.manifest.photos[0].id
        store.send(.switchMode(.preview))
        for source in [displaySource.jpeg, .raw, .jpeg] {
            store.send(.setSource(source))
            let image = try await store.image(for: displayRequest(revision: library.revision, photoId: first, source: source,
                                                                  role: .single, longEdge: 640))
            log.expect(image.source == (source == .jpeg ? .jpeg : .rawDecode) && max(image.pixels.width, image.pixels.height) == 6000,
                       "切换 \(source.rawValue) 实际交付 \(image.source.rawValue) 的 \(image.pixels.width)×\(image.pixels.height) 原图")
        }
        store.send(.rotate(90))
        store.send(.zoom(1.0))
        store.send(.pan(CGSize(width: 30, height: 10)))
        store.send(.fit)
        store.send(.toggleLike)
        store.send(.toggleFavorites)
        store.send(.toggleFavorites)
        store.send(.switchMode(.pick))
        guard let current = store.state.snapshot else {
            log.fail("切回挑选后快照丢失")
            return
        }
        let after = current.days.map { day in
            (day.dayKey, day.orderedIds, day.groups.map { ($0.groupId, $0.kind, $0.memberIds) })
        }
        log.expect(before.map(\.0) == after.map(\.0) && before.map(\.1) == after.map(\.1)
                   && before.map(\.2).map { $0.map { "\($0.0)|\($0.1.rawValue)|\($0.2.joined(separator: ","))" } }
                   == after.map(\.2).map { $0.map { "\($0.0)|\($0.1.rawValue)|\($0.2.joined(separator: ","))" } },
                   "切源、旋转、缩放、喜欢筛选与模式切换不改变日期、组 ID 与固定成员")
        log.expect(current.requestId == snapshot.requestId, "显示操作不触发重新分析")
    }

    @MainActor
    static func s10(_ run: checkRun, _ log: checkRecorder) async throws {
        let pair = try checkSimilarity.deriveDirectory(run, "s10-pair", count: 1, paired: true)
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, pair, mode: .preview)
        let (outcome, dump, requestId) = await checkSimilarity.analyze(run, store)
        guard let dump, checkSimilarity.published(outcome) != nil else {
            log.fail("未取得原生结果：\(checkSimilarity.message(outcome))")
            return
        }
        log.attach(checkSupport.nativeURL(run.output, requestId))
        log.expect(!dump.algorithmVersion.isEmpty && !dump.featureFingerprint.isEmpty
                   && !dump.evidenceFingerprint.isEmpty && !dump.configFingerprint.isEmpty,
                   "运行时算法版本与三个指纹非空（\(dump.algorithmVersion)、\(dump.featureFingerprint)、\(dump.evidenceFingerprint)、\(dump.configFingerprint)）")
        log.expect(dump.config.featureThreads == 8 && dump.config.pairThreads == 6, "执行线程数为特征 8、照片对 6")
        log.expect(dump.config.sourceOrder == ["jpeg", "rawPreview", "rawDecode"], "正式配置来源顺序未改动（\(dump.config.sourceOrder.joined(separator: "、"))）")
        log.expect(dump.config.detailLongEdge == 1280 && dump.config.minSourceLongEdge == 1600,
                   "算法规格保持默认（细节长边 \(dump.config.detailLongEdge)、最低来源长边 \(dump.config.minSourceLongEdge)）")
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        if let dependencies = try? checkSupport.command("/usr/bin/xcrun", ["otool", "-L", executable.path]) {
            log.measured("检查程序动态依赖", dependencies.split(separator: "\n").dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "；"))
            log.expect(dependencies.contains("libc++"), "检查程序链接 libc++")
        } else {
            log.fail("无法读取检查程序的动态依赖")
        }
        if let archs = try? checkSupport.command("/usr/bin/xcrun", ["lipo", "-archs", executable.path]) {
            let archText = archs.trimmingCharacters(in: .whitespacesAndNewlines)
            log.expect(archs.contains("arm64"), "检查程序为 arm64（实测 \(archText)）")
        }
        let appBinary = run.app.appendingPathComponent("Contents/MacOS/pickpick")
        if FileManager.default.fileExists(atPath: appBinary.path) {
            if let archs = try? checkSupport.command("/usr/bin/xcrun", ["lipo", "-archs", appBinary.path]) {
                let archText = archs.trimmingCharacters(in: .whitespacesAndNewlines)
                log.expect(archs.contains("arm64"), "应用可执行文件为 arm64（实测 \(archText)）")
            }
            if let dependencies = try? checkSupport.command("/usr/bin/xcrun", ["otool", "-L", appBinary.path]) {
                log.measured("应用动态依赖", dependencies.split(separator: "\n").dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "；"))
            }
        } else {
            log.skip("未提供应用可执行文件，跳过架构与动态依赖核对")
        }
        log.expect(FileManager.default.fileExists(atPath: run.samplesRoot.path), "应用包资源目录可读")
        log.skip("带与不带联调参数启动 App、链接映射与静态归档逐成员核对由集成阶段的构建检查执行")
        log.skip("线程部分创建失败的回收与异常传播记录由核心任务提供，本检查不修改核心")
    }
}
