// version: 1.1
// author: wilbur
// decription: 画布裁剪离屏像素边界、AppKit 视图裁剪与 RGB 颜色曲线回归检查

import AppKit
import CoreGraphics
import Foundation
import SwiftUI

@MainActor
enum canvasClippingScenarios {
    // E03 调用入口：try await canvasClippingScenarios.e03(run, log)
    static func e03(_ run: checkRun, _ log: checkRecorder) async throws {
        let controller = run.makeStore()
        try execute(log: log, controller: controller)
    }

    static func execute(log: checkRecorder, controller: any appController) throws {
        let pixels = pixelRegression()
        if let setup = pixels.setup {
            log.fail("离屏像素检查准备失败：\(setup)")
        } else {
            log.expect(pixels.outside.isEmpty,
                       "离屏像素：\(pixels.scenarios) 组 160×100 pt 画布外围 32 pt 四边与四角保持原色"
                       + (pixels.outside.isEmpty ? "" : "；\(pixels.outside.summary)"))
            log.expect(pixels.center.isEmpty,
                       "离屏像素：画布内中心保持图像可见"
                       + (pixels.center.isEmpty ? "" : "；\(pixels.center.summary)"))
            log.expect(pixels.coverage.isEmpty,
                       "离屏像素：画布内可见图像比例不低于 25%（最低 \(String(format: "%.1f", pixels.minimumCoverage * 100))%）"
                       + (pixels.coverage.isEmpty ? "" : "；\(pixels.coverage.summary)"))
            log.expect(pixels.dirty.isEmpty,
                       "离屏像素：预置脏区裁剪与本地 bounds 求交"
                       + (pixels.dirty.isEmpty ? "" : "；\(pixels.dirty.summary)"))
            log.expect(pixels.state.isEmpty,
                       "离屏像素：canvasDraw 退出后恢复裁剪、变换与插值状态"
                       + (pixels.state.isEmpty ? "" : "；\(pixels.state.summary)"))
            log.measured("离屏画布裁剪", "\(pixels.scenarios) 组、1×/2× 位图、横竖图、0°/90°/180°/270°、适应/1.5/2/5 倍、四边及越界平移")
        }
        let view = viewClipping(controller: controller)
        log.expect(view.issues.isEmpty,
                   "AppKit 视图裁剪：canvasSurface.makeNSView 创建 \(view.observed)"
                   + (view.issues.isEmpty ? "" : "；\(view.issues.summary)"))
        if let sample = makeImage(width: 320, height: 240) {
            let histogram = rgbHistogram.compute(from: sample)
            let redPeak = histogram.red.max() ?? 0
            let greenPeak = histogram.green.max() ?? 0
            let bluePeak = histogram.blue.max() ?? 0
            log.expect(max(redPeak, greenPeak, bluePeak) > 0.9
                       && redPeak > 0.1 && greenPeak > 0.1 && bluePeak > 0.1
                       && histogram.red.allSatisfy { $0 >= 0 && $0 <= 1 }
                       && histogram.green.allSatisfy { $0 >= 0 && $0 <= 1 }
                       && histogram.blue.allSatisfy { $0 >= 0 && $0 <= 1 },
                       "RGB 颜色曲线从小框采样生成且归一化在 0 至 1")
        } else {
            log.fail("RGB 颜色曲线样本图像创建失败")
        }
    }

    private static func pixelRegression() -> canvasPixelReport {
        var report = canvasPixelReport()
        let canvasSize = CGSize(width: 160, height: 100)
        let band: CGFloat = 32
        let totalWidth = canvasSize.width + band * 2
        let totalHeight = canvasSize.height + band * 2
        let bounds = CGRect(x: band, y: band, width: canvasSize.width, height: canvasSize.height)
        guard let landscape = makeImage(width: 320, height: 240),
              let portrait = makeImage(width: 240, height: 320) else {
            report.setup = "无法创建横图与竖图位图"
            return report
        }
        let images: [(String, CGImage)] = [("横图", landscape), ("竖图", portrait)]
        let rotations = [0, 90, 180, 270]
        let zooms: [Double] = [1, 1.5, 2, 5]
        let scales: [CGFloat] = [1, 2]
        for scale in scales {
            let widthPx = Int(totalWidth * scale)
            let heightPx = Int(totalHeight * scale)
            for (imageName, image) in images {
                for rotation in rotations {
                    for zoom in zooms {
                        let limit = canvasPlacement(canvas: canvasSize, pixels: image, rotation: rotation,
                                                    zoom: zoom, pan: .zero).limit
                        let candidates: [(String, CGSize)] = [
                            ("居中", .zero),
                            ("左极限", CGSize(width: limit.width, height: 0)),
                            ("右极限", CGSize(width: -limit.width, height: 0)),
                            ("上极限", CGSize(width: 0, height: limit.height)),
                            ("下极限", CGSize(width: 0, height: -limit.height)),
                            ("越界角", CGSize(width: 100000, height: -100000)),
                        ]
                        var seen = Set<String>()
                        var pans: [(String, CGSize)] = []
                        for candidate in candidates {
                            let clamped = canvasPlacement(canvas: canvasSize, pixels: image, rotation: rotation,
                                                          zoom: zoom, pan: candidate.1).offset
                            let key = "\(clamped.width),\(clamped.height)"
                            if seen.insert(key).inserted { pans.append(candidate) }
                        }
                        for (panName, pan) in pans {
                            report.scenarios += 1
                            let label = "\(imageName) \(rotation)° \(zoom)× \(panName) \(Int(scale))×"
                            guard let context = makeBitmap(width: widthPx, height: heightPx) else {
                                report.outside.record("\(label)：无法创建 \(widthPx)×\(heightPx) 位图")
                                continue
                            }
                            context.scaleBy(x: scale, y: scale)
                            fillBand(context, width: totalWidth, height: totalHeight)
                            let bandWord = context.data!.assumingMemoryBound(to: UInt32.self)[0]
                            canvasDraw(image, in: context, bounds: bounds, rotation: rotation, zoom: zoom, pan: pan)
                            let words = context.data!.assumingMemoryBound(to: UInt32.self)
                            let rowWords = context.bytesPerRow / 4
                            let minX = Int(bounds.minX * scale)
                            let maxX = Int(bounds.maxX * scale)
                            let minY = Int(bounds.minY * scale)
                            let maxY = Int(bounds.maxY * scale)
                            checkBand(words, rowWords: rowWords, width: widthPx, height: heightPx,
                                      minX: minX, maxX: maxX, minY: minY, maxY: maxY,
                                      bandWord: bandWord, label: label, report: &report)

                            let centerX = widthPx / 2
                            let centerY = heightPx / 2
                            let radius = max(1, Int(scale))
                            var centerVisible = true
                            var visible = 0
                            for y in minY..<maxY {
                                let base = y * rowWords
                                for x in minX..<maxX {
                                    let word = words[base + x]
                                    if word != bandWord { visible += 1 }
                                    if abs(x - centerX) <= radius, abs(y - centerY) <= radius, word == bandWord {
                                        centerVisible = false
                                    }
                                }
                            }
                            let total = (maxX - minX) * (maxY - minY)
                            let fraction = total > 0 ? Double(visible) / Double(total) : 0
                            report.minimumCoverage = min(report.minimumCoverage, fraction)
                            if !centerVisible {
                                report.center.record("\(label) 中心 (\(centerX),\(centerY)) 为色带色 \(hex(bandWord))")
                            }
                            if fraction < 0.25 {
                                report.coverage.record("\(label) 可见比例 \(String(format: "%.1f", fraction * 100))%")
                            }
                        }
                    }
                }
            }
        }
        dirtyRectRegression(&report, landscape: landscape, portrait: portrait)
        stateRestoreRegression(&report, image: landscape)
        return report
    }

    private static func checkBand(_ words: UnsafePointer<UInt32>, rowWords: Int, width: Int, height: Int,
                                  minX: Int, maxX: Int, minY: Int, maxY: Int,
                                  bandWord: UInt32, label: String, report: inout canvasPixelReport) {
        if let hit = firstMismatch(words, rowWords: rowWords, xRange: 0..<width, yRange: 0..<minY, expected: bandWord) {
            report.outside.record("\(label) 上边及上角 (\(hit.x),\(hit.y))=\(hex(hit.value)) 期望 \(hex(bandWord))")
        }
        if let hit = firstMismatch(words, rowWords: rowWords, xRange: 0..<width, yRange: maxY..<height, expected: bandWord) {
            report.outside.record("\(label) 下边及下角 (\(hit.x),\(hit.y))=\(hex(hit.value)) 期望 \(hex(bandWord))")
        }
        if let hit = firstMismatch(words, rowWords: rowWords, xRange: 0..<minX, yRange: minY..<maxY, expected: bandWord) {
            report.outside.record("\(label) 左边 (\(hit.x),\(hit.y))=\(hex(hit.value)) 期望 \(hex(bandWord))")
        }
        if let hit = firstMismatch(words, rowWords: rowWords, xRange: maxX..<width, yRange: minY..<maxY, expected: bandWord) {
            report.outside.record("\(label) 右边 (\(hit.x),\(hit.y))=\(hex(hit.value)) 期望 \(hex(bandWord))")
        }
    }

    private static func dirtyRectRegression(_ report: inout canvasPixelReport,
                                            landscape: CGImage, portrait: CGImage) {
        let canvasSize = CGSize(width: 160, height: 100)
        let band: CGFloat = 32
        let totalWidth = canvasSize.width + band * 2
        let totalHeight = canvasSize.height + band * 2
        let bounds = CGRect(x: band, y: band, width: canvasSize.width, height: canvasSize.height)
        let dirty = CGRect(x: 92, y: 72, width: 120, height: 70)
        let cases: [(String, CGImage, Int, Double)] = [
            ("横图 90° 5×", landscape, 90, 5),
            ("竖图 0° 2×", portrait, 0, 2),
        ]
        for scale in [CGFloat(1), 2] {
            let widthPx = Int(totalWidth * scale)
            let heightPx = Int(totalHeight * scale)
            for (name, image, rotation, zoom) in cases {
                let label = "脏区 \(name) \(Int(scale))×"
                guard let context = makeBitmap(width: widthPx, height: heightPx) else {
                    report.dirty.record("\(label)：无法创建位图")
                    continue
                }
                context.scaleBy(x: scale, y: scale)
                fillBand(context, width: totalWidth, height: totalHeight)
                context.clip(to: dirty)
                let bandWord = context.data!.assumingMemoryBound(to: UInt32.self)[0]
                canvasDraw(image, in: context, bounds: bounds, rotation: rotation, zoom: zoom,
                           pan: CGSize(width: 100000, height: -100000))
                let words = context.data!.assumingMemoryBound(to: UInt32.self)
                let rowWords = context.bytesPerRow / 4
                let dirtyMinX = Int(dirty.minX * scale)
                let dirtyMaxX = Int(dirty.maxX * scale)
                let dirtyMinY = Int((totalHeight - dirty.maxY) * scale)
                let dirtyMaxY = Int((totalHeight - dirty.minY) * scale)
                let boundMinX = Int(bounds.minX * scale)
                let boundMaxX = Int(bounds.maxX * scale)
                let boundMinY = Int(bounds.minY * scale)
                let boundMaxY = Int(bounds.maxY * scale)
                let minX = max(dirtyMinX, boundMinX)
                let maxX = min(dirtyMaxX, boundMaxX)
                let minY = max(dirtyMinY, boundMinY)
                let maxY = min(dirtyMaxY, boundMaxY)
                var hit: (x: Int, y: Int, value: UInt32)?
                if let top = firstMismatch(words, rowWords: rowWords, xRange: 0..<widthPx, yRange: 0..<minY, expected: bandWord) {
                    hit = top
                } else if let bottom = firstMismatch(words, rowWords: rowWords, xRange: 0..<widthPx, yRange: maxY..<heightPx, expected: bandWord) {
                    hit = bottom
                } else if let left = firstMismatch(words, rowWords: rowWords, xRange: 0..<minX, yRange: minY..<maxY, expected: bandWord) {
                    hit = left
                } else if let right = firstMismatch(words, rowWords: rowWords, xRange: maxX..<widthPx, yRange: minY..<maxY, expected: bandWord) {
                    hit = right
                }
                if let hit {
                    report.dirty.record("\(label) 脏区与本地 bounds 交集外 (\(hit.x),\(hit.y))=\(hex(hit.value)) 期望 \(hex(bandWord))")
                }
                let center = (heightPx / 2) * rowWords + widthPx / 2
                if words[center] == bandWord {
                    report.dirty.record("\(label) 脏区与本地 bounds 交集内中心仍为色带色 \(hex(bandWord))")
                }
            }
        }
    }

    private static func stateRestoreRegression(_ report: inout canvasPixelReport, image: CGImage) {
        let canvasSize = CGSize(width: 160, height: 100)
        let band: CGFloat = 32
        let totalWidth = canvasSize.width + band * 2
        let totalHeight = canvasSize.height + band * 2
        let bounds = CGRect(x: band, y: band, width: canvasSize.width, height: canvasSize.height)
        let marker = (red: CGFloat(250) / 255, green: CGFloat(240) / 255, blue: CGFloat(10) / 255)
        let expected = solidWord(red: marker.red, green: marker.green, blue: marker.blue)
        for scale in [CGFloat(1), 2] {
            let widthPx = Int(totalWidth * scale)
            let heightPx = Int(totalHeight * scale)
            let label = "状态恢复 \(Int(scale))×"
            guard let context = makeBitmap(width: widthPx, height: heightPx) else {
                report.state.record("\(label)：无法创建位图")
                continue
            }
            context.scaleBy(x: scale, y: scale)
            fillBand(context, width: totalWidth, height: totalHeight)
            context.interpolationQuality = .none
            canvasDraw(image, in: context, bounds: bounds, rotation: 270, zoom: 5,
                       pan: CGSize(width: 100000, height: -100000))
            if context.interpolationQuality != .none {
                report.state.record("\(label) 插值质量未恢复")
            }
            context.setFillColor(red: marker.red, green: marker.green, blue: marker.blue, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: totalWidth, height: totalHeight))
            let words = context.data!.assumingMemoryBound(to: UInt32.self)
            let rowWords = context.bytesPerRow / 4
            if let hit = firstMismatch(words, rowWords: rowWords, xRange: 0..<widthPx, yRange: 0..<heightPx, expected: expected) {
                report.state.record("\(label) 填色遗留 (\(hit.x),\(hit.y))=\(hex(hit.value)) 期望 \(hex(expected))")
            }
        }
    }

    private static func firstMismatch(_ words: UnsafePointer<UInt32>, rowWords: Int,
                                      xRange: Range<Int>, yRange: Range<Int>,
                                      expected: UInt32) -> (x: Int, y: Int, value: UInt32)? {
        for y in yRange {
            let base = y * rowWords
            for x in xRange where words[base + x] != expected {
                return (x, y, words[base + x])
            }
        }
        return nil
    }

    private static func viewClipping(controller: any appController) -> (issues: canvasIssueCollector, observed: String) {
        let hosting = NSHostingView(rootView: photoCanvas(store: controller, photoId: "", role: .single, rotation: 0))
        hosting.frame = NSRect(x: 0, y: 0, width: 160, height: 100)
        hosting.layoutSubtreeIfNeeded()
        hosting.displayIfNeeded()
        var matches = photoCanvasViews(in: hosting)
        if matches.isEmpty {
            _ = NSApplication.shared
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 160, height: 100),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = hosting
            window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
            hosting.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            hosting.layoutSubtreeIfNeeded()
            matches = photoCanvasViews(in: hosting)
            window.contentView = nil
            window.orderOut(nil)
        }
        var issues = canvasIssueCollector()
        guard matches.count == 1, let view = matches.first else {
            issues.record("找到 \(matches.count) 个 photoCanvas 视图，期望 1 个")
            return (issues, "未定位到唯一画布视图")
        }
        let typeName = String(describing: type(of: view))
        if !view.clipsToBounds {
            issues.record("\(typeName) 的 clipsToBounds=false，期望 true")
        }
        let observed = "\(typeName)（clipsToBounds=\(view.clipsToBounds)，frame=\(Int(view.frame.width))×\(Int(view.frame.height)) pt）"
        return (issues, observed)
    }

    private static func photoCanvasViews(in root: NSView) -> [NSView] {
        var result: [NSView] = []
        func visit(_ view: NSView) {
            if view.accessibilityIdentifier() == "photoCanvas" { result.append(view) }
            for sub in view.subviews { visit(sub) }
        }
        visit(root)
        return result
    }

    private static func makeBitmap(width: Int, height: Int) -> CGContext? {
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)
    }

    private static func makeImage(width: Int, height: Int) -> CGImage? {
        guard let context = makeBitmap(width: width, height: height) else { return nil }
        context.setFillColor(red: 210.0 / 255, green: 70.0 / 255, blue: 50.0 / 255, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 50.0 / 255, green: 180.0 / 255, blue: 90.0 / 255, alpha: 1)
        context.fill(CGRect(x: Double(width) * 0.35, y: 0, width: Double(width) * 0.30, height: Double(height)))
        context.setFillColor(red: 60.0 / 255, green: 90.0 / 255, blue: 210.0 / 255, alpha: 1)
        context.fill(CGRect(x: 0, y: Double(height) * 0.35, width: Double(width), height: Double(height) * 0.30))
        return context.makeImage()
    }

    private static func fillBand(_ context: CGContext, width: CGFloat, height: CGFloat) {
        context.setFillColor(red: 16.0 / 255, green: 32.0 / 255, blue: 48.0 / 255, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }

    private static func solidWord(red: CGFloat, green: CGFloat, blue: CGFloat) -> UInt32 {
        guard let context = makeBitmap(width: 1, height: 1) else { return 0 }
        context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        return context.data!.assumingMemoryBound(to: UInt32.self)[0]
    }

    private static func hex(_ word: UInt32) -> String {
        String(format: "#%02X%02X%02X%02X", Int(word & 255), Int((word >> 8) & 255),
               Int((word >> 16) & 255), Int((word >> 24) & 255))
    }
}

private struct canvasIssueCollector {
    private(set) var count = 0
    private(set) var samples: [String] = []

    mutating func record(_ text: String) {
        count += 1
        if samples.count < 6 { samples.append(text) }
    }

    var isEmpty: Bool { count == 0 }

    var summary: String {
        guard count > 0 else { return "" }
        return "\(count) 处：" + samples.joined(separator: "；") + (count > samples.count ? "；…" : "")
    }
}

private struct canvasPixelReport {
    var scenarios = 0
    var minimumCoverage = 1.0
    var setup: String?
    var outside = canvasIssueCollector()
    var center = canvasIssueCollector()
    var coverage = canvasIssueCollector()
    var dirty = canvasIssueCollector()
    var state = canvasIssueCollector()
}
