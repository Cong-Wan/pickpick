// version: 1.0
// author: wilbur
// decription: 验收样本生成、读回校验与逐文件期望值

import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO

struct checkFixtures {

    struct options: Sendable {
        let library: URL
        let resources: URL
        let output: URL
        var timeZone: TimeZone = .current
        var groups: Set<group> = Set(group.allCases)
        var loadPhotoCount: Int = 136
        var thousandCount: Int = 1000
        var workerCount: Int = 4
    }

    enum group: String, CaseIterable, Sendable {
        case times, pairedTimes, scan, formats, days, load, lowPair, access, changes, names
        case orientation, damaged, sameDay, loadSameDay, loadThreeDays, loadThousand
    }

    enum failure: LocalizedError {
        case setup(String)
        case verification(report: report, failures: [String])

        var errorDescription: String? {
            switch self {
            case .setup(let message): return message
            case .verification(_, let failures): return "验收样本读回校验失败：\n" + failures.joined(separator: "\n")
            }
        }
    }

    struct report: Codable, Sendable {
        let version: String
        let generatedAt: String
        let library: String
        let resources: String
        let output: String
        let timeZone: String
        let parameters: parameters
        let libraryFacts: libraryFacts
        let groups: [groupRecord]
        let notExecuted: [String]
        let failures: [String]
    }

    struct parameters: Codable, Sendable {
        let groups: [String]
        let loadPhotoCount: Int
        let thousandCount: Int
        let workerCount: Int
        let jpegQuality: Double
        let fixedModifiedWall: String
    }

    struct libraryFacts: Codable, Sendable {
        let jpgCount: Int
        let rawCount: Int
        let pairCount: Int
        let captureDays: [String]
        let referenceName: String
        let rawMainWidth: Int
        let rawMainHeight: Int
        let rawMainOrientation: Int
        let rawPreviewOffset: Int
        let rawPreviewLength: Int
        let rawPreviewWidth: Int
        let rawPreviewHeight: Int
        let rawPreviewOrientation: Int
        let rawOriginalOffset: Int
        let rawDigitizedOffset: Int
        let embeddedTiffDateTimeOffset: Int
        let embeddedOriginalOffset: Int
        let embeddedDigitizedOffset: Int
        let dateStringOccurrences: Int
        let distinctPreviewSizes: [String]
    }

    struct groupRecord: Codable, Sendable {
        let group: String
        let roots: [String]
        let files: [fileRecord]
        let sources: [sourceRecord]
        let counts: [countsRecord]
        let dayOrder: [dayOrderRecord]
        let changes: [changeSample]
        let expectedPairs: Int?
        let notes: [String]
        let failures: [String]
    }

    struct countsRecord: Codable, Sendable {
        let root: String
        let sources: Int
        let pairs: Int
        let photos: Int
        let measuredSources: Int
        let measuredPairs: Int
        let measuredPhotos: Int
        let pairedStems: [String]
    }

    struct dayOrderRecord: Codable, Sendable {
        let dayKey: String
        let names: [String]
        let timeFallbackCount: Int
    }

    struct changeSample: Codable, Sendable {
        let stage: String
        let type: String
        let root: String
        let retain: String?
        let replacement: String?
        let linkTarget: String?
        let newRoot: String?
        let rewriteOffset: Int?
        let rewriteLength: Int?
        let notes: [String]
    }

    struct sourceRecord: Codable, Sendable {
        let label: String
        let path: String
        let digest: String
        let size: Int
    }

    struct fileRecord: Codable, Sendable {
        let path: String
        let kind: String
        let source: String?
        let sourceDigest: String?
        let digest: String?
        let size: Int
        let version: versionRecord
        let image: imageRecord?
        let patchedOffsets: [Int]
        let symlinkTarget: String?
        let readable: Bool?
        let expectation: fileExpectation
        let verified: Bool
        let issues: [String]
        let notes: [String]
    }

    struct versionRecord: Codable, Sendable {
        let device: UInt64
        let inode: UInt64
        let mode: UInt32
        let links: UInt32
        let size: UInt64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int
        let changedSeconds: Int64
        let changedNanoseconds: Int
    }

    struct imageRecord: Codable, Sendable {
        let type: String?
        let frameCount: Int
        let primaryIndex: Int
        let frames: [frameRecord]
        let nestedJpegCount: Int?
        let decodable: Bool?
        let thumbnailWidth: Int?
        let thumbnailHeight: Int?
        let cornerSamples: [String]?
    }

    struct frameRecord: Codable, Sendable {
        let index: Int
        let pixelWidth: Int
        let pixelHeight: Int
        let orientation: Int
        let primaryFlag: Bool?
        let original: String?
        let originalSubsec: String?
        let originalOffset: String?
        let digitized: String?
        let digitizedSubsec: String?
        let digitizedOffset: String?
        let tiffDateTime: String?
        let subsecTime: String?
        let offsetTime: String?
    }

    struct fileExpectation: Codable, Sendable {
        var type: String?
        var frameCount: Int?
        var primaryIndex: Int?
        var pixelWidth: Int?
        var pixelHeight: Int?
        var orientation: Int?
        var original: String?
        var originalSubsec: String?
        var originalOffset: String?
        var digitized: String?
        var digitizedSubsec: String?
        var digitizedOffset: String?
        var tiffDateTime: String?
        var subsecTime: String?
        var offsetTime: String?
        var absentFields: [String]
        var size: Int?
        var mode: UInt32?
        var modifiedWall: String?
        var modifiedEpoch: Int64?
        var readable: Bool?
        var noThumbnail: Bool?
        var decodable: Bool?
        var thumbnail: Bool?
        var cornerColors: [String]?
        var capture: captureExpectation?
        var notes: [String]
    }

    struct captureExpectation: Codable, Sendable {
        let timeSource: String
        let dayKey: String
        let wallTime: String
        let nanosecond: Int
        let utcOffsetMinutes: Int?
    }

    private struct wallTime: Sendable, Hashable {
        let year: Int
        let month: Int
        let day: Int
        let hour: Int
        let minute: Int
        let second: Int

        var text: String { String(format: "%04d-%02d-%02d %02d:%02d:%02d", year, month, day, hour, minute, second) }
        var dayKey: String { String(format: "%04d-%02d-%02d", year, month, day) }

        func date(in zone: TimeZone) -> Date? {
            var components = DateComponents()
            components.year = year
            components.month = month
            components.day = day
            components.hour = hour
            components.minute = minute
            components.second = second
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            return calendar.date(from: components)
        }

        func epoch(in zone: TimeZone) -> Int64? {
            guard let date = date(in: zone) else { return nil }
            return Int64(date.timeIntervalSince1970.rounded())
        }

        func offsetMinutes(in zone: TimeZone) -> Int? {
            guard let date = date(in: zone) else { return nil }
            return zone.secondsFromGMT(for: date) / 60
        }

        static func parseExif(_ text: String) -> wallTime? {
            let parts = text.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count == 2 else { return nil }
            let date = parts[0].split(separator: ":")
            let clock = parts[1].split(separator: ":")
            guard date.count == 3, clock.count == 3,
                  let year = Int(date[0]), let month = Int(date[1]), let day = Int(date[2]),
                  let hour = Int(clock[0]), let minute = Int(clock[1]), let second = Int(clock[2]) else { return nil }
            return wallTime(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        }
    }

    private struct pixelSize: Sendable {
        let width: Int
        let height: Int
    }

    private struct metadataSpec: Sendable {
        var original: String?
        var originalSubsec: String?
        var originalOffset: String?
        var digitized: String?
        var digitizedSubsec: String?
        var digitizedOffset: String?
        var subsecTime: String?
        var offsetTime: String?
        var tiffDateTime: String?
        var orientation: Int?
        var primary: Bool?
    }

    private struct frameSpec: Sendable {
        let source: URL
        let target: pixelSize?
        let crop: Bool
        let cornerBlocks: Bool
        let preserveOrientation: Bool
        let metadata: metadataSpec
    }

    private struct encodeSpec: Sendable {
        let uti: String
        let quality: Double?
        let frames: [frameSpec]
    }

    private enum patchSpec: Sendable {
        case none
        case zeroAllOccurrences(String)
        case zeroOriginalTimes
    }

    private struct fileJob: Sendable {
        let path: String
        let kind: String
        let source: URL?
        let sourceLabel: String?
        let encode: encodeSpec?
        let patch: patchSpec
        let truncatedLength: Int?
        let symlinkTarget: String?
        let mode: UInt32?
        let modified: wallTime?
        let expectation: fileExpectation
        let digestWanted: Bool
        let notes: [String]
    }

    private struct generationResult: Sendable {
        let patchedOffsets: [Int]
        let prefixDigest: String?
    }

    private struct accumulator {
        var files: [fileRecord] = []
        var sources: [sourceRecord] = []
        var seenSources: Set<String> = []
        var failures: [String] = []
    }

    private final class digestCache {
        private var storage: [String: String] = [:]

        func digest(_ url: URL) throws -> String {
            if let value = storage[url.path] { return value }
            let value = try checkFixtures.digestFile(url)
            storage[url.path] = value
            return value
        }
    }

    private struct context {
        let options: options
        let output: URL
        let zone: TimeZone
        let jpegs: [URL]
        let raws: [URL]
        let referenceJPG: URL
        let referenceRAW: URL
        let facts: libraryFacts
        let digests: digestCache
    }

    private static let jpegQuality = 0.9
    private static let fixedModified = wallTime(year: 2026, month: 6, day: 16, hour: 12, minute: 0, second: 0)
    private static let cornerBlockSize = 320
    private static let supportedExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "avif", "heic", "heif", "cr2", "rw2"]
    private static let cornerBlockSpecs: [(name: String, isLeft: Bool, isTop: Bool, red: CGFloat, green: CGFloat, blue: CGFloat)] = [
        ("topLeft", true, true, 1, 0, 0),
        ("topRight", false, true, 0, 1, 0),
        ("bottomLeft", true, false, 0, 0, 1),
        ("bottomRight", false, false, 1, 1, 1),
    ]

    static func prepare(_ options: options) throws -> report {
        let context = try makeContext(options)
        var groups: [groupRecord] = []
        var failures: [String] = []
        for item in group.allCases where options.groups.contains(item) {
            let record = try make(item, context)
            groups.append(record)
            failures.append(contentsOf: record.failures)
        }
        let report = report(
            version: "1.0",
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            library: context.options.library.path,
            resources: context.options.resources.path,
            output: context.output.path,
            timeZone: context.zone.identifier,
            parameters: parameters(
                groups: group.allCases.filter { options.groups.contains($0) }.map(\.rawValue),
                loadPhotoCount: options.loadPhotoCount,
                thousandCount: options.thousandCount,
                workerCount: max(1, min(options.workerCount, 8)),
                jpegQuality: jpegQuality,
                fixedModifiedWall: fixedModified.text
            ),
            libraryFacts: context.facts,
            groups: groups,
            notExecuted: makeNotExecuted(context),
            failures: failures
        )
        try writeReport(report, to: context.output.appendingPathComponent("fixtures.json"), output: context.output)
        if !failures.isEmpty { throw failure.verification(report: report, failures: failures) }
        return report
    }

    private static func makeContext(_ options: options) throws -> context {
        let library = options.library.standardizedFileURL
        let resources = options.resources.standardizedFileURL
        let output = options.output.standardizedFileURL
        guard library != output, !output.path.hasPrefix(library.path + "/") else {
            throw failure.setup("输出目录不能位于真实图库内：\(output.path)")
        }
        guard resources != output, !output.path.hasPrefix(resources.path + "/") else {
            throw failure.setup("输出目录不能位于资源根内：\(output.path)")
        }
        var outputInfo = stat()
        if lstat(output.path, &outputInfo) == 0 {
            guard (outputInfo.st_mode & S_IFMT) == S_IFDIR else { throw failure.setup("输出路径不是目录：\(output.path)") }
            let existing = try FileManager.default.contentsOfDirectory(atPath: output.path)
            guard existing.isEmpty else { throw failure.setup("输出目录必须为全新空目录：\(output.path)") }
        } else {
            try makeDirectory(output)
        }
        guard options.loadPhotoCount >= 1, options.thousandCount >= 1 else {
            throw failure.setup("负载样本数量必须为正数")
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: library.path)
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        var jpegs: [URL] = []
        var raws: [URL] = []
        for name in names {
            let url = library.appendingPathComponent(name)
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            let ext = (name as NSString).pathExtension.lowercased()
            if ext == "jpg" || ext == "jpeg" { jpegs.append(url) }
            if ext == "rw2" || ext == "cr2" { raws.append(url) }
        }
        guard let referenceJPG = jpegs.first(where: { $0.lastPathComponent == "P1004658.JPG" }),
              let referenceRAW = raws.first(where: { $0.lastPathComponent == "P1004658.RW2" }) else {
            throw failure.setup("真实图库缺少基准文件 P1004658.JPG 或 P1004658.RW2")
        }
        let facts = try makeLibraryFacts(library: library, jpegs: jpegs, raws: raws, reference: referenceRAW)
        return context(
            options: options,
            output: output,
            zone: options.timeZone,
            jpegs: jpegs,
            raws: raws,
            referenceJPG: referenceJPG,
            referenceRAW: referenceRAW,
            facts: facts,
            digests: digestCache()
        )
    }

    private static func makeLibraryFacts(library: URL, jpegs: [URL], raws: [URL], reference: URL) throws -> libraryFacts {
        var jpgStems = Set<String>()
        for url in jpegs { jpgStems.insert((url.lastPathComponent as NSString).deletingPathExtension) }
        var pairCount = 0
        for url in raws where jpgStems.contains((url.lastPathComponent as NSString).deletingPathExtension) { pairCount += 1 }

        var captureDays = Set<String>()
        for url in jpegs {
            if let original = originalTime(url)?.date, let wall = wallTime.parseExif(original) {
                captureDays.insert(wall.dayKey)
            }
        }

        let header = try readRange(reference, offset: 0, length: 1 << 16)
        let directory = try makeRawDirectory(Array(header))
        guard let ifd0 = directory.ifd0,
              let preview = directory.entries(ifd0).first(where: { $0.tag == 0x002E }), preview.count > 4 else {
            throw failure.setup("基准 RAW 缺少 0x002E 内嵌预览记录")
        }
        let previewData = try readRange(reference, offset: preview.valueOffset, length: preview.count)
        let previewBytes = Array(previewData)
        guard let previewImage = imageSummary(previewData) else { throw failure.setup("基准 RAW 内嵌预览无法读取") }
        guard let exifIfd = directory.entries(ifd0).first(where: { $0.tag == 0x8769 })?.valueOffset else {
            throw failure.setup("基准 RAW 缺少 EXIF 目录")
        }
        let exifEntries = directory.entries(exifIfd)
        guard let original = exifEntries.first(where: { $0.tag == 0x9003 }), original.count > 4,
              let digitized = exifEntries.first(where: { $0.tag == 0x9004 }), digitized.count > 4 else {
            throw failure.setup("基准 RAW 缺少 DateTimeOriginal 或 DateTimeDigitized")
        }
        guard let embeddedBase = embeddedExifBase(previewBytes) else { throw failure.setup("基准 RAW 内嵌预览缺少 EXIF") }
        let embedded = try makeTiffDirectory(bytes: previewBytes, base: embeddedBase)
        guard let embeddedIfd0 = embedded.ifd0 else { throw failure.setup("基准 RAW 内嵌预览 EXIF 目录无效") }
        let embeddedEntries = embedded.entries(embeddedIfd0)
        guard let embeddedExif = embeddedEntries.first(where: { $0.tag == 0x8769 })?.valueOffset else {
            throw failure.setup("基准 RAW 内嵌预览缺少 EXIF 子目录")
        }
        let embeddedExifEntries = embedded.entries(embeddedExif)
        func embeddedOffset(_ tag: Int) throws -> Int {
            guard let entry = embeddedExifEntries.first(where: { $0.tag == tag }), entry.count > 4 else {
                throw failure.setup("基准 RAW 内嵌预览缺少标签 0x\(String(tag, radix: 16))")
            }
            return preview.valueOffset + embeddedBase + entry.valueOffset
        }
        let embeddedTiffDateTime: Int
        if let entry = embeddedEntries.first(where: { $0.tag == 0x0132 }), entry.count > 4 {
            embeddedTiffDateTime = preview.valueOffset + embeddedBase + entry.valueOffset
        } else {
            embeddedTiffDateTime = -1
        }

        let whole = try readFile(reference)
        let needle = Data("2026:12:20 18:40:42".utf8)
        var occurrences = 0
        var search = whole.startIndex
        while let range = whole.range(of: needle, in: search..<whole.endIndex) {
            occurrences += 1
            search = range.upperBound
        }

        guard let main = imageSummary(whole) else { throw failure.setup("基准 RAW 主图无法读取") }

        var previewSizes = Set<String>()
        for url in raws {
            let head = try readRange(url, offset: 0, length: 1 << 16)
            guard let item = try? makeRawDirectory(Array(head)), let itemIfd0 = item.ifd0 else { continue }
            guard let record = item.entries(itemIfd0).first(where: { $0.tag == 0x002E }), record.count > 4 else { continue }
            let data = try readRange(url, offset: record.valueOffset, length: record.count)
            guard let summary = imageSummary(data) else { continue }
            previewSizes.insert("\(summary.width)x\(summary.height)")
        }

        return libraryFacts(
            jpgCount: jpegs.count,
            rawCount: raws.count,
            pairCount: pairCount,
            captureDays: captureDays.sorted(),
            referenceName: reference.lastPathComponent,
            rawMainWidth: main.width,
            rawMainHeight: main.height,
            rawMainOrientation: main.orientation,
            rawPreviewOffset: preview.valueOffset,
            rawPreviewLength: preview.count,
            rawPreviewWidth: previewImage.width,
            rawPreviewHeight: previewImage.height,
            rawPreviewOrientation: previewImage.orientation,
            rawOriginalOffset: original.valueOffset,
            rawDigitizedOffset: digitized.valueOffset,
            embeddedTiffDateTimeOffset: embeddedTiffDateTime,
            embeddedOriginalOffset: try embeddedOffset(0x9003),
            embeddedDigitizedOffset: try embeddedOffset(0x9004),
            dateStringOccurrences: occurrences,
            distinctPreviewSizes: previewSizes.sorted()
        )
    }

    private static func makeNotExecuted(_ context: context) -> [String] {
        var notes = [
            "真实 CR2（canon.CR2）：授权输入的 \(context.facts.jpgCount) 个 JPG 与 \(context.facts.rawCount) 个 RAW 中没有 CR2，未生成该实物样本。",
            "非 HEVC 编码的 HEIF：本机 ImageIO 目标类型不含 public.heif，lake.HeIf 以 public.heic 写出，读回容器类型为 public.heif（实测）。",
            "触控板与设备设置样本不属于本模块。",
        ]
        let small = context.facts.distinctPreviewSizes.filter { size in
            guard let separator = size.firstIndex(of: "x") else { return false }
            let width = Int(size[size.startIndex..<separator]) ?? 0
            let height = Int(size[size.index(after: separator)...]) ?? 0
            return max(width, height) < 1600
        }
        if small.isEmpty {
            notes.append("真实低分辨率内嵌预览 RAW：实测 \(context.facts.rawCount) 个 RAW 的内嵌预览尺寸为 \(context.facts.distinctPreviewSizes.joined(separator: "、"))，没有长边低于 1600 的实物，未生成该样本。")
        }
        return notes
    }

    private static func make(_ item: group, _ context: context) throws -> groupRecord {
        switch item {
        case .times: return try makeTimes(context)
        case .pairedTimes: return try makePairedTimes(context)
        case .scan: return try makeScan(context)
        case .formats: return try makeFormats(context)
        case .days: return try makeDays(context)
        case .load: return try makeLoad(context)
        case .lowPair: return try makeLowPair(context)
        case .access: return try makeAccess(context)
        case .changes: return try makeChanges(context)
        case .names: return try makeNames(context)
        case .orientation: return try makeOrientation(context)
        case .damaged: return try makeDamaged(context)
        case .sameDay: return try makeSameDay(context)
        case .loadSameDay: return try makeLoadTimes(context, kind: .sameDay)
        case .loadThreeDays: return try makeLoadTimes(context, kind: .threeDays)
        case .loadThousand: return try makeLoadTimes(context, kind: .thousand)
        }
    }

    private static func makeTimes(_ context: context) throws -> groupRecord {
        var accumulator = accumulator()
        let root = "times"
        let pair = try jpeg(context, 6)
        let gModified = wallTime(year: 2026, month: 6, day: 19, hour: 23, minute: 59, second: 59)
        let iModified = wallTime(year: 2026, month: 6, day: 19, hour: 22, minute: 0, second: 0)
        var jobs: [fileJob] = []

        jobs.append(reencodeJob(
            path: "\(root)/a.JPG", source: try jpeg(context, 0), sourceLabel: libraryLabel(try jpeg(context, 0)),
            metadata: metadataSpec(original: "2026:06:17 23:59:59", originalOffset: "-04:00"),
            modified: fixedModified,
            expectation: expectation(
                original: "2026:06:17 23:59:59", originalOffset: "-04:00",
                absent: timeFields(except: ["original", "originalOffset"]),
                noThumbnail: true,
                capture: captureExpectation(timeSource: "jpegCapture", dayKey: "2026-06-17", wallTime: "2026-06-17 23:59:59", nanosecond: 0, utcOffsetMinutes: -240)
            )
        ))
        jobs.append(reencodeJob(
            path: "\(root)/b.JPG", source: try jpeg(context, 1), sourceLabel: libraryLabel(try jpeg(context, 1)),
            metadata: metadataSpec(original: "2026:06:18 00:00:01", originalSubsec: "900", originalOffset: "+09:00"),
            modified: fixedModified,
            expectation: expectation(
                original: "2026:06:18 00:00:01", originalSubsec: "900", originalOffset: "+09:00",
                absent: timeFields(except: ["original", "originalSubsec", "originalOffset"]),
                noThumbnail: true,
                capture: captureExpectation(timeSource: "jpegCapture", dayKey: "2026-06-18", wallTime: "2026-06-18 00:00:01", nanosecond: 900_000_000, utcOffsetMinutes: 540)
            )
        ))
        jobs.append(reencodeJob(
            path: "\(root)/c.JPG", source: try jpeg(context, 2), sourceLabel: libraryLabel(try jpeg(context, 2)),
            metadata: metadataSpec(original: "2026:06:18 00:00:01", originalSubsec: "100", originalOffset: "+09:00"),
            modified: fixedModified,
            expectation: expectation(
                original: "2026:06:18 00:00:01", originalSubsec: "100", originalOffset: "+09:00",
                absent: timeFields(except: ["original", "originalSubsec", "originalOffset"]),
                noThumbnail: true,
                capture: captureExpectation(timeSource: "jpegCapture", dayKey: "2026-06-18", wallTime: "2026-06-18 00:00:01", nanosecond: 100_000_000, utcOffsetMinutes: 540)
            )
        ))
        jobs.append(reencodeJob(
            path: "\(root)/d.JPG", source: try jpeg(context, 3), sourceLabel: libraryLabel(try jpeg(context, 3)),
            metadata: metadataSpec(original: "2026:06:18 08:00:00", digitized: "2026:06:16 12:00:00", digitizedSubsec: "700", digitizedOffset: "+08:00"),
            modified: fixedModified,
            expectation: expectation(
                original: "2026:06:18 08:00:00", digitized: "2026:06:16 12:00:00", digitizedSubsec: "700", digitizedOffset: "+08:00",
                absent: timeFields(except: ["original", "digitized", "digitizedSubsec", "digitizedOffset"]),
                noThumbnail: true,
                capture: captureExpectation(timeSource: "jpegCapture", dayKey: "2026-06-18", wallTime: "2026-06-18 08:00:00", nanosecond: 0, utcOffsetMinutes: nil)
            )
        ))
        jobs.append(reencodeJob(
            path: "\(root)/e.JPG", source: try jpeg(context, 4), sourceLabel: libraryLabel(try jpeg(context, 4)),
            metadata: metadataSpec(digitized: "2026:06:18 06:00:00", digitizedSubsec: "750"),
            modified: fixedModified,
            expectation: expectation(
                digitized: "2026:06:18 06:00:00", digitizedSubsec: "750",
                absent: timeFields(except: ["digitized", "digitizedSubsec"]),
                noThumbnail: true,
                capture: captureExpectation(timeSource: "otherMetadata", dayKey: "2026-06-18", wallTime: "2026-06-18 06:00:00", nanosecond: 750_000_000, utcOffsetMinutes: nil)
            )
        ))
        let heicSource = try jpeg(context, 5)
        jobs.append(reencodeJob(
            path: "\(root)/f.HEIC", source: heicSource, sourceLabel: libraryLabel(heicSource),
            uti: "public.heic",
            frames: [
                frameSpec(source: heicSource, target: pixelSize(width: 800, height: 600), crop: true, cornerBlocks: false, preserveOrientation: false,
                          metadata: metadataSpec(original: "2026:06:16 09:00:00", primary: false)),
                frameSpec(source: heicSource, target: pixelSize(width: 1440, height: 1200), crop: true, cornerBlocks: false, preserveOrientation: false,
                          metadata: metadataSpec(subsecTime: "500", offsetTime: "+08:00", tiffDateTime: "2026:06:18 10:00:00", primary: true)),
            ],
            modified: fixedModified,
            expectation: expectation(
                type: "public.heic", frameCount: 2, primaryIndex: 1, pixelWidth: 1440, pixelHeight: 1200, orientation: 1,
                tiffDateTime: "2026:06:18 10:00:00", subsecTime: "500", offsetTime: "+08:00",
                absent: timeFields(except: ["tiffDateTime", "subsecTime", "offsetTime"]),
                capture: captureExpectation(timeSource: "otherMetadata", dayKey: "2026-06-18", wallTime: "2026-06-18 10:00:00", nanosecond: 500_000_000, utcOffsetMinutes: 480),
                notes: ["首帧 800×600 另设 Original 2026:06:16 09:00:00，主图索引为 1，排序秒值对应 02:00:00"]
            )
        ))
        jobs.append(reencodeJob(
            path: "\(root)/g.JPG", source: pair, sourceLabel: libraryLabel(pair),
            metadata: metadataSpec(),
            modified: gModified,
            expectation: expectation(
                absent: timeFields(except: []),
                noThumbnail: true,
                capture: captureExpectation(timeSource: "fileModified", dayKey: "2026-06-19", wallTime: gModified.text, nanosecond: 0, utcOffsetMinutes: gModified.offsetMinutes(in: context.zone))
            )
        ))
        jobs.append(patchJob(
            path: "\(root)/g.RW2", source: context.referenceRAW, sourceLabel: libraryLabel(context.referenceRAW),
            patch: .zeroAllOccurrences("2026:12:20 18:40:42"),
            modified: wallTime(year: 2026, month: 6, day: 20, hour: 0, minute: 0, second: 1),
            expectation: expectation(
                type: "com.panasonic.rw2-raw-image", pixelWidth: context.facts.rawMainWidth, pixelHeight: context.facts.rawMainHeight,
                orientation: context.facts.rawMainOrientation, absent: ["original", "originalOffset", "digitized", "digitizedOffset", "tiffDateTime", "offsetTime"], thumbnail: true,
                notes: ["5 处 ASCII 时间等长置零，ImageIO 仍可读取图像", "同级子秒标签仍在，但没有对应时间字段时不参与解析"]
            )
        ))
        let heicSingle = try jpeg(context, 7)
        jobs.append(reencodeJob(
            path: "\(root)/h.HEIC", source: heicSingle, sourceLabel: libraryLabel(heicSingle),
            uti: "public.heic",
            frames: [frameSpec(source: heicSingle, target: nil, crop: false, cornerBlocks: false, preserveOrientation: false,
                               metadata: metadataSpec(original: "2026:06:18 08:00:01"))],
            modified: fixedModified,
            expectation: expectation(
                type: "public.heic", frameCount: 1, primaryIndex: 0, orientation: 1,
                original: "2026:06:18 08:00:01",
                absent: timeFields(except: ["original"]),
                capture: captureExpectation(timeSource: "otherMetadata", dayKey: "2026-06-18", wallTime: "2026-06-18 08:00:01", nanosecond: 0, utcOffsetMinutes: nil)
            )
        ))
        jobs.append(reencodeJob(
            path: "\(root)/i.JPG", source: try jpeg(context, 8), sourceLabel: libraryLabel(try jpeg(context, 8)),
            metadata: metadataSpec(),
            modified: iModified,
            expectation: expectation(
                absent: timeFields(except: []),
                noThumbnail: true,
                capture: captureExpectation(timeSource: "fileModified", dayKey: "2026-06-19", wallTime: iModified.text, nanosecond: 0, utcOffsetMinutes: iModified.offsetMinutes(in: context.zone))
            )
        ))

        try run(jobs, context, &accumulator)
        let order = [
            dayOrderRecord(dayKey: "2026-06-19", names: ["i.JPG", "g.JPG"], timeFallbackCount: 2),
            dayOrderRecord(dayKey: "2026-06-18", names: ["c.JPG", "b.JPG", "f.HEIC", "e.JPG", "d.JPG", "h.HEIC"], timeFallbackCount: 0),
            dayOrderRecord(dayKey: "2026-06-17", names: ["a.JPG"], timeFallbackCount: 0),
        ]
        return try finishGroup(
            group: .times, roots: [root], accumulator: accumulator, context: context,
            counts: [counts(root, sources: 10, pairs: 1, photos: 9)],
            dayOrder: order, changes: [], expectedPairs: nil,
            notes: ["日期降序与日内顺序按方案 §9.2 的期望记录，配对显示 JPG 名", "未列出的修改时间固定为 \(fixedModified.text)（导入时区）"]
        )
    }

    private static func makePairedTimes(_ context: context) throws -> groupRecord {
        var accumulator = accumulator()
        let root = "pairedTimes"
        var jobs: [fileJob] = []

        jobs.append(copyJob(
            path: "\(root)/original.RW2", source: context.referenceRAW, sourceLabel: libraryLabel(context.referenceRAW),
            expectation: expectation(
                type: "com.panasonic.rw2-raw-image", pixelWidth: context.facts.rawMainWidth, pixelHeight: context.facts.rawMainHeight,
                orientation: context.facts.rawMainOrientation, original: "2026:12:20 18:40:42", originalSubsec: "377",
                absent: ["originalOffset"],
                capture: captureExpectation(timeSource: "rawCapture", dayKey: "2026-12-20", wallTime: "2026-12-20 18:40:42", nanosecond: 377_000_000, utcOffsetMinutes: nil),
                notes: ["本机 ImageIO 读 RAW 主图的 Original 偏移缺失，按未知处理，内嵌 JPEG 的 +08:00 不参与"]
            )
        ))
        jobs.append(reencodeJob(
            path: "\(root)/original.JPG", source: try jpeg(context, 1), sourceLabel: libraryLabel(try jpeg(context, 1)),
            metadata: metadataSpec(original: "2026:06:18 09:10:11", originalSubsec: "125", originalOffset: "-04:00"),
            modified: fixedModified,
            expectation: expectation(
                original: "2026:06:18 09:10:11", originalSubsec: "125", originalOffset: "-04:00",
                absent: timeFields(except: ["original", "originalSubsec", "originalOffset"]),
                noThumbnail: true,
                notes: ["配对中 RAW 的 Original 优先，本文件时间不参与结果"]
            )
        ))
        jobs.append(patchJob(
            path: "\(root)/secondary.RW2", source: context.referenceRAW, sourceLabel: libraryLabel(context.referenceRAW),
            patch: .zeroOriginalTimes,
            modified: nil,
            expectation: expectation(
                type: "com.panasonic.rw2-raw-image", pixelWidth: context.facts.rawMainWidth, pixelHeight: context.facts.rawMainHeight,
                orientation: context.facts.rawMainOrientation, digitized: "2026:12:20 18:40:42",
                absent: ["original"], thumbnail: true,
                notes: ["RAW 与内嵌 JPEG 的 DateTimeOriginal 按目录定位等长置零，Digitized 保留"]
            )
        ))
        jobs.append(reencodeJob(
            path: "\(root)/secondary.JPG", source: try jpeg(context, 2), sourceLabel: libraryLabel(try jpeg(context, 2)),
            metadata: metadataSpec(original: "2026:06:17 08:00:01", originalSubsec: "240", originalOffset: "+09:00"),
            modified: fixedModified,
            expectation: expectation(
                original: "2026:06:17 08:00:01", originalSubsec: "240", originalOffset: "+09:00",
                absent: timeFields(except: ["original", "originalSubsec", "originalOffset"]),
                noThumbnail: true,
                capture: captureExpectation(timeSource: "jpegCapture", dayKey: "2026-06-17", wallTime: "2026-06-17 08:00:01", nanosecond: 240_000_000, utcOffsetMinutes: 540)
            )
        ))
        for (name, index) in [("tieA.JPG", 3), ("tieB.JPG", 4)] {
            let source = try jpeg(context, index)
            jobs.append(reencodeJob(
                path: "\(root)/\(name)", source: source, sourceLabel: libraryLabel(source),
                metadata: metadataSpec(original: "2026:06:16 12:00:00", originalSubsec: "123456789", originalOffset: "+08:00"),
                modified: fixedModified,
                expectation: expectation(
                    original: "2026:06:16 12:00:00", originalSubsec: "123456789", originalOffset: "+08:00",
                    absent: timeFields(except: ["original", "originalSubsec", "originalOffset"]),
                    noThumbnail: true,
                    capture: captureExpectation(timeSource: "jpegCapture", dayKey: "2026-06-16", wallTime: "2026-06-16 12:00:00", nanosecond: 123_456_789, utcOffsetMinutes: 480),
                    notes: ["与另一张同秒同纳秒，顺序按稳定 ID 升序"]
                )
            ))
        }
        jobs.append(reencodeJob(
            path: "\(root)/invalid.JPG", source: try jpeg(context, 5), sourceLabel: libraryLabel(try jpeg(context, 5)),
            metadata: metadataSpec(original: "2026:02:30 12:00:00", originalSubsec: "999", originalOffset: "+01:00",
                                   digitized: "2026:06:15 13:14:15", digitizedSubsec: "035", digitizedOffset: "-03:00"),
            modified: fixedModified,
            expectation: expectation(
                original: "2026:02:30 12:00:00", originalSubsec: "999", originalOffset: "+01:00",
                digitized: "2026:06:15 13:14:15", digitizedSubsec: "035", digitizedOffset: "-03:00",
                absent: timeFields(except: ["original", "originalSubsec", "originalOffset", "digitized", "digitizedSubsec", "digitizedOffset"]),
                noThumbnail: true,
                capture: captureExpectation(timeSource: "otherMetadata", dayKey: "2026-06-15", wallTime: "2026-06-15 13:14:15", nanosecond: 35_000_000, utcOffsetMinutes: -180),
                notes: ["Original 日期 2026:02:30 无效应被跳过；本机 ImageIO 写出后未规范化，读回保持原字符串"]
            )
        ))

        try run(jobs, context, &accumulator)
        let order = [
            dayOrderRecord(dayKey: "2026-12-20", names: ["original.JPG"], timeFallbackCount: 0),
            dayOrderRecord(dayKey: "2026-06-17", names: ["secondary.JPG"], timeFallbackCount: 0),
            dayOrderRecord(dayKey: "2026-06-16", names: ["tieA.JPG", "tieB.JPG"], timeFallbackCount: 0),
            dayOrderRecord(dayKey: "2026-06-15", names: ["invalid.JPG"], timeFallbackCount: 0),
        ]
        return try finishGroup(
            group: .pairedTimes, roots: [root], accumulator: accumulator, context: context,
            counts: [counts(root, sources: 7, pairs: 2, photos: 5)],
            dayOrder: order, changes: [], expectedPairs: nil,
            notes: ["tieA 与 tieB 同秒同纳秒，实际顺序由检查程序按稳定 ID 判定", "RAW 副本保留来源修改时间，重编码 JPG 的修改时间固定为 \(fixedModified.text)"]
        )
    }

    private static func makeScan(_ context: context) throws -> groupRecord {
        var accumulator = accumulator()
        let root = "scan"
        let webps = try sampleWebps(context.options.resources)
        guard webps.count >= 10 else {
            throw failure.setup("资源根 \(context.options.resources.path) 的 WebP 数量不足 10 份，实有 \(webps.count) 份")
        }
        let sample = webps[9]
        let scene2Source = try jpeg(context, 4)
        let jobs: [fileJob] = [
            copyJob(path: "\(root)/pair.JPG", source: context.referenceJPG, sourceLabel: libraryLabel(context.referenceJPG), expectation: expectation()),
            copyJob(path: "\(root)/pair.RW2", source: context.referenceRAW, sourceLabel: libraryLabel(context.referenceRAW), expectation: expectation()),
            copyJob(path: "\(root)/solo.RW2", source: try raw(context, 1), sourceLabel: libraryLabel(try raw(context, 1)), expectation: expectation()),
            copyJob(path: "\(root)/amb.JPG", source: try jpeg(context, 2), sourceLabel: libraryLabel(try jpeg(context, 2)), expectation: expectation()),
            copyJob(path: "\(root)/amb.JPEG", source: try jpeg(context, 3), sourceLabel: libraryLabel(try jpeg(context, 3)), expectation: expectation()),
            copyJob(path: "\(root)/amb.RW2", source: try raw(context, 2), sourceLabel: libraryLabel(try raw(context, 2)), expectation: expectation()),
            reencodeJob(
                path: "\(root)/scene2.PNG", source: scene2Source, sourceLabel: libraryLabel(scene2Source),
                uti: "public.png", preserveOrientation: false,
                frames: [frameSpec(source: scene2Source, target: pixelSize(width: 2048, height: 1365), crop: false, cornerBlocks: false, preserveOrientation: false, metadata: metadataSpec())],
                modified: fixedModified,
                expectation: expectation(type: "public.png", pixelWidth: 2048, pixelHeight: 1365, orientation: 1, notes: ["真实 PNG，由真实 JPG 降采样写出，未写方向标签"])
            ),
            copyJob(path: "\(root)/scene10.WebP", source: sample, sourceLabel: resourceLabel(sample), expectation: expectation(notes: ["离线示例资源副本，来源为资源根按名称排序的第 10 份 WebP"])),
            truncateJob(path: "\(root)/bad.JPG", source: try jpeg(context, 5), sourceLabel: libraryLabel(try jpeg(context, 5)), length: 8,
                        modified: fixedModified, expectation: expectation(size: 8, decodable: false, notes: ["只含来源 JPG 的前 8 字节"])),
            copyJob(path: "\(root)/.hidden.JPG", source: try jpeg(context, 6), sourceLabel: libraryLabel(try jpeg(context, 6)), expectation: expectation(notes: ["隐藏文件，扫描应跳过"])),
            copyJob(path: "\(root)/child/inner.JPG", source: try jpeg(context, 7), sourceLabel: libraryLabel(try jpeg(context, 7)), expectation: expectation(notes: ["子目录内文件，扫描不递归"])),
            copyJob(path: "\(root)/item.app/inner.JPG", source: try jpeg(context, 8), sourceLabel: libraryLabel(try jpeg(context, 8)), expectation: expectation(notes: ["包目录内文件，扫描不递归"])),
            symlinkJob(path: "\(root)/link.JPG", target: "child/inner.JPG", expectation: expectation(notes: ["指向副本的符号链接，扫描应跳过"])),
        ]
        try run(jobs, context, &accumulator)
        try makeDirectory(context.output.appendingPathComponent("empty"))
        return try finishGroup(
            group: .scan, roots: [root, "empty"], accumulator: accumulator, context: context,
            counts: [counts(root, sources: 9, pairs: 1, photos: 8), counts("empty", sources: 0, pairs: 0, photos: 0)],
            dayOrder: [], changes: [], expectedPairs: nil,
            notes: ["amb 三项独立并应产生歧义警告", "bad.JPG 可打开但内容损坏，应保留并显示占位", "自然序下 scene2 应排在 scene10 之前"]
        )
    }

    private static func makeFormats(_ context: context) throws -> groupRecord {
        var accumulator = accumulator()
        let rootA = "formatsA"
        let rootB = "formatsB"
        let skySource = try jpeg(context, 9)
        let lakeSource = try jpeg(context, 10)
        let jobs: [fileJob] = [
            reencodeJob(
                path: "\(rootA)/sky.AvIf", source: skySource, sourceLabel: libraryLabel(skySource),
                uti: "public.avif",
                frames: [frameSpec(source: skySource, target: pixelSize(width: 3000, height: 2000), crop: false, cornerBlocks: false, preserveOrientation: true, metadata: metadataSpec())],
                modified: fixedModified,
                expectation: expectation(type: "public.avif", pixelWidth: 3000, pixelHeight: 2000, notes: ["真实 AVIF，由真实 JPG 降采样写出"])
            ),
            reencodeJob(
                path: "\(rootA)/lake.HeIf", source: lakeSource, sourceLabel: libraryLabel(lakeSource),
                uti: "public.heic",
                frames: [frameSpec(source: lakeSource, target: pixelSize(width: 3000, height: 2000), crop: false, cornerBlocks: false, preserveOrientation: true, metadata: metadataSpec())],
                modified: fixedModified,
                expectation: expectation(type: "public.heif", pixelWidth: 3000, pixelHeight: 2000, notes: ["以 public.heic 写出的 HEIF 容器，读回类型为实测值"])
            ),
            copyJob(path: "\(rootA)/pair.JpEg", source: context.referenceJPG, sourceLabel: libraryLabel(context.referenceJPG), expectation: expectation()),
            copyJob(path: "\(rootA)/pair.rW2", source: context.referenceRAW, sourceLabel: libraryLabel(context.referenceRAW), expectation: expectation()),
            copyJob(path: "\(rootA)/Rose.JpG", source: try jpeg(context, 11), sourceLabel: libraryLabel(try jpeg(context, 11)), expectation: expectation()),
            copyJob(path: "\(rootA)/rose.Rw2", source: try raw(context, 3), sourceLabel: libraryLabel(try raw(context, 3)), expectation: expectation()),
        ]
        try run(jobs, context, &accumulator)

        let skyURL = context.output.appendingPathComponent("\(rootA)/sky.AvIf")
        let lakeURL = context.output.appendingPathComponent("\(rootA)/lake.HeIf")
        let damaged: [fileJob] = [
            truncateJob(path: "\(rootA)/bad.AvIf", source: skyURL, sourceLabel: outputLabel("\(rootA)/sky.AvIf"), length: 8,
                        modified: nil, expectation: expectation(size: 8, decodable: false, notes: ["只含 sky.AvIf 的前 8 字节"])),
            truncateJob(path: "\(rootA)/bad.HeIf", source: lakeURL, sourceLabel: outputLabel("\(rootA)/lake.HeIf"), length: 8,
                        modified: nil, expectation: expectation(size: 8, decodable: false, notes: ["只含 lake.HeIf 的前 8 字节"])),
        ]
        try run(damaged, context, &accumulator)

        var copies: [fileJob] = []
        for name in ["sky.AvIf", "lake.HeIf", "pair.JpEg", "pair.rW2", "Rose.JpG", "rose.Rw2", "bad.AvIf", "bad.HeIf"] {
            copies.append(copyJob(
                path: "\(rootB)/\(name)", source: context.output.appendingPathComponent("\(rootA)/\(name)"),
                sourceLabel: outputLabel("\(rootA)/\(name)"), expectation: expectation(notes: ["formatsA 同名文件的独立副本"])
            ))
        }
        try run(copies, context, &accumulator)

        return try finishGroup(
            group: .formats, roots: [rootA, rootB], accumulator: accumulator, context: context,
            counts: [counts(rootA, sources: 8, pairs: 1, photos: 7), counts(rootB, sources: 8, pairs: 1, photos: 7)],
            dayOrder: [], changes: [], expectedPairs: nil,
            notes: ["Rose.JpG 与 rose.Rw2 的 stem 大小写不同，应分属不同照片", "两个根目录内容相同但身份不同，图库与照片 ID 应不同"]
        )
    }

    private static func makeDays(_ context: context) throws -> groupRecord {
        var accumulator = accumulator()
        let root = "days"
        guard context.jpegs.count >= 24 else {
            throw failure.setup("真实图库 JPG 数量不足 24 张，实有 \(context.jpegs.count) 张")
        }
        var jobs: [fileJob] = []
        for index in 0..<24 {
            let source = context.jpegs[index]
            let day = index + 1
            jobs.append(reencodeJob(
                path: "\(root)/day\(String(format: "%02d", day)).JPG", source: source, sourceLabel: libraryLabel(source),
                metadata: metadataSpec(original: String(format: "2026:06:%02d 12:00:00", day)),
                modified: fixedModified,
                expectation: expectation(
                    original: String(format: "2026:06:%02d 12:00:00", day),
                    absent: timeFields(except: ["original"]),
                    noThumbnail: true,
                    capture: captureExpectation(timeSource: "jpegCapture", dayKey: String(format: "2026-06-%02d", day),
                                                wallTime: String(format: "2026-06-%02d 12:00:00", day), nanosecond: 0, utcOffsetMinutes: nil)
                )
            ))
        }
        try run(jobs, context, &accumulator)
        var order: [dayOrderRecord] = []
        for day in stride(from: 24, through: 1, by: -1) {
            order.append(dayOrderRecord(dayKey: String(format: "2026-06-%02d", day), names: ["day\(String(format: "%02d", day)).JPG"], timeFallbackCount: 0))
        }
        return try finishGroup(
            group: .days, roots: [root], accumulator: accumulator, context: context,
            counts: [counts(root, sources: 24, pairs: 0, photos: 24)],
            dayOrder: order, changes: [], expectedPairs: nil,
            notes: ["按原名排序取前 24 张真实 JPG 解码后写入，Original 为 2026 年 6 月对应日期 12:00:00，无偏移"]
        )
    }

    private static func makeLoad(_ context: context) throws -> groupRecord {
        var accumulator = accumulator()
        let root = "load"
        let count = min(context.options.loadPhotoCount, context.jpegs.count)
        guard count == context.options.loadPhotoCount else {
            throw failure.setup("真实图库 JPG 数量 \(context.jpegs.count) 少于 loadPhotoCount \(context.options.loadPhotoCount)")
        }
        var jobs: [fileJob] = []
        for round in 1...3 {
            for index in 0..<count {
                let source = context.jpegs[index]
                let name = String(format: "%02d_", round) + source.lastPathComponent
                jobs.append(copyJob(
                    path: "\(root)/\(name)", source: source, sourceLabel: libraryLabel(source),
                    digestWanted: index == 0,
                    expectation: expectation(notes: index == 0 ? [] : ["三轮独立副本，未逐个计算摘要"])
                ))
            }
        }
        try run(jobs, context, &accumulator)
        let total = count * 3
        let pairs = context.facts.captureDays.count == 1 ? total * (total - 1) / 2 : nil
        return try finishGroup(
            group: .load, roots: [root], accumulator: accumulator, context: context,
            counts: [counts(root, sources: total, pairs: 0, photos: total)],
            dayOrder: [], changes: [], expectedPairs: pairs,
            notes: ["从 \(count) 个真实 JPG 按原名排序生成三轮独立副本，前缀依次为 01_、02_、03_",
                    "仅每轮首张计算摘要，其余按来源与克隆方式保证内容一致"]
        )
    }

    private static func makeLowPair(_ context: context) throws -> groupRecord {
        var accumulator = accumulator()
        let root = "lowPair"
        let source = context.referenceJPG
        let jobs: [fileJob] = [
            reencodeJob(
                path: "\(root)/small.JPG", source: source, sourceLabel: libraryLabel(source),
                frames: [frameSpec(source: source, target: pixelSize(width: 1200, height: 800), crop: false, cornerBlocks: false, preserveOrientation: true, metadata: metadataSpec())],
                modified: fixedModified,
                expectation: expectation(
                    pixelWidth: 1200, pixelHeight: 800, orientation: context.facts.rawMainOrientation,
                    absent: timeFields(except: []), noThumbnail: true,
                    notes: ["方向校正后长边 1200，低于核心 minSourceLongEdge 1600"]
                )
            ),
            copyJob(path: "\(root)/small.RW2", source: context.referenceRAW, sourceLabel: libraryLabel(context.referenceRAW), expectation: expectation()),
        ]
        try run(jobs, context, &accumulator)
        return try finishGroup(
            group: .lowPair, roots: [root], accumulator: accumulator, context: context,
            counts: [counts(root, sources: 2, pairs: 1, photos: 1)],
            dayOrder: [], changes: [], expectedPairs: 0,
            notes: ["默认分析应先因长边不足跳过普通图，再使用 rawPreview"]
        )
    }

    private static func makeAccess(_ context: context) throws -> groupRecord {
        var accumulator = accumulator()
        let root = "access"
        let denied = "accessDenied"
        let other = try jpeg(context, 12)
        var jobs: [fileJob] = [
            copyJob(path: "\(root)/pair.JPG", source: context.referenceJPG, sourceLabel: libraryLabel(context.referenceJPG), expectation: expectation()),
            copyJob(path: "\(root)/pair.RW2", source: context.referenceRAW, sourceLabel: libraryLabel(context.referenceRAW), expectation: expectation()),
            copyJob(path: "\(root)/other.JPG", source: other, sourceLabel: libraryLabel(other), expectation: expectation()),
        ]
        try run(jobs, context, &accumulator)
        jobs = [
            copyJob(path: "\(denied)/pair.JPG", source: context.output.appendingPathComponent("\(root)/pair.JPG"),
                    sourceLabel: outputLabel("\(root)/pair.JPG"), mode: 0, digestWanted: false,
                    expectation: expectation(mode: 0, readable: false, notes: ["读取权限已撤销，普通文件属性仍可取得"])),
            copyJob(path: "\(denied)/pair.RW2", source: context.output.appendingPathComponent("\(root)/pair.RW2"),
                    sourceLabel: outputLabel("\(root)/pair.RW2"), expectation: expectation()),
            copyJob(path: "\(denied)/other.JPG", source: context.output.appendingPathComponent("\(root)/other.JPG"),
                    sourceLabel: outputLabel("\(root)/other.JPG"), expectation: expectation()),
        ]
        try run(jobs, context, &accumulator)
        return try finishGroup(
            group: .access, roots: [root, denied], accumulator: accumulator, context: context,
            counts: [counts(root, sources: 3, pairs: 1, photos: 2), counts(denied, sources: 3, pairs: 1, photos: 2)],
            dayOrder: [], changes: [], expectedPairs: nil,
            notes: ["accessDenied 的 pair.JPG 权限为 0，用于扫描前不可读；接受后失权需由检查程序在独立副本上按阶段撤销读权限"]
        )
    }

    private static func makeChanges(_ context: context) throws -> groupRecord {
        var accumulator = accumulator()
        let stages = ["scan", "candidateVerify", "acceptedVerify", "decode", "cacheHitBefore", "metadataAfter", "coldDecodeAfter", "providerReturn"]
        let types = ["moved", "replaced", "symlink", "rewritten", "unreadable", "rootReplaced", "fifo"]
        let other = try jpeg(context, 13)
        let replacement = try jpeg(context, 14)
        let linkTarget = try jpeg(context, 15)
        let newJPG = try jpeg(context, 16)
        let newRAW = try raw(context, 4)
        let newOther = try jpeg(context, 17)
        var jobs: [fileJob] = []
        var samples: [changeSample] = []
        for stage in stages {
            for type in types {
                let base = "changes/\(stage)/\(type)"
                let root = "\(base)/root"
                jobs.append(copyJob(path: "\(root)/pair.JPG", source: context.referenceJPG, sourceLabel: libraryLabel(context.referenceJPG), expectation: expectation()))
                jobs.append(copyJob(path: "\(root)/pair.RW2", source: context.referenceRAW, sourceLabel: libraryLabel(context.referenceRAW), expectation: expectation()))
                jobs.append(copyJob(path: "\(root)/other.JPG", source: other, sourceLabel: libraryLabel(other), expectation: expectation()))
                var retain: String?
                var replacementPath: String?
                var linkPath: String?
                var newRoot: String?
                var rewriteOffset: Int?
                var rewriteLength: Int?
                var notes: [String] = []
                switch type {
                case "moved", "fifo":
                    retain = "\(base)/retain"
                    notes.append(type == "moved" ? "将 pair.JPG 移入保留目录后原路径保持缺失" : "将 pair.JPG 移入保留目录后原路径以无写端 FIFO 占位")
                case "replaced":
                    retain = "\(base)/retain"
                    replacementPath = "\(base)/replace/pair.JPG"
                    jobs.append(copyJob(path: replacementPath!, source: replacement, sourceLabel: libraryLabel(replacement),
                                        expectation: expectation(notes: ["另一张同名副本，用于替换原路径"])))
                    notes.append("先移走原 JPG，再放入另一张同名副本")
                case "symlink":
                    retain = "\(base)/retain"
                    linkPath = "\(base)/link/pair.JPG"
                    jobs.append(copyJob(path: linkPath!, source: linkTarget, sourceLabel: libraryLabel(linkTarget),
                                        expectation: expectation(notes: ["链接目标副本"])))
                    notes.append("先移走原 JPG，再在原路径创建指向另一副本的链接")
                case "rewritten":
                    let size = try fileSize(context.referenceJPG)
                    rewriteOffset = size / 2
                    rewriteLength = 32
                    notes.append("在 pair.JPG 的 offset \(size / 2) 处等长改写 32 字节，文件号、大小不变，修改与状态变更时间变化")
                case "unreadable":
                    notes.append("接受后撤销 pair.JPG 的读权限")
                case "rootReplaced":
                    retain = "\(base)/retain"
                    newRoot = "\(base)/newRoot"
                    jobs.append(copyJob(path: "\(newRoot!)/pair.JPG", source: newJPG, sourceLabel: libraryLabel(newJPG), expectation: expectation()))
                    jobs.append(copyJob(path: "\(newRoot!)/pair.RW2", source: newRAW, sourceLabel: libraryLabel(newRAW), expectation: expectation()))
                    jobs.append(copyJob(path: "\(newRoot!)/other.JPG", source: newOther, sourceLabel: libraryLabel(newOther), expectation: expectation()))
                    notes.append("整体移走原根目录后，在原路径放入同名文件齐全的新目录")
                default:
                    break
                }
                if let retain {
                    try makeDirectory(context.output.appendingPathComponent(retain))
                }
                samples.append(changeSample(stage: stage, type: type, root: root, retain: retain, replacement: replacementPath,
                                            linkTarget: linkPath, newRoot: newRoot, rewriteOffset: rewriteOffset,
                                            rewriteLength: rewriteLength, notes: notes))
            }
        }
        try run(jobs, context, &accumulator)
        return try finishGroup(
            group: .changes, roots: ["changes"], accumulator: accumulator, context: context,
            counts: [], dayOrder: [], changes: samples, expectedPairs: nil,
            notes: ["每个样本根只含 pair.JPG、pair.RW2 和 other.JPG，辅助材料位于同级目录",
                    "保留目录 replace、link 与 newRoot 均在扫描根之外，不影响样本计数",
                    "变化操作由检查程序在对应阶段执行，本模块只提供材料"]
        )
    }

    private static func makeNames(_ context: context) throws -> groupRecord {
        var accumulator = accumulator()
        let directory = longDirectoryName()
        let stem = longFileStem()
        guard directory.count == 64, directory.allSatisfy({ $0.isASCII }), stem.count == 60, stem.allSatisfy({ $0.isASCII }) else {
            throw failure.setup("长名称样本未满足 64 个 ASCII 字符")
        }
        let root = "names/\(directory)"
        let chinese = try jpeg(context, 18)
        let jobs: [fileJob] = [
            copyJob(path: "\(root)/\(stem).JPG", source: context.referenceJPG, sourceLabel: libraryLabel(context.referenceJPG), expectation: expectation()),
            copyJob(path: "\(root)/\(stem).RW2", source: context.referenceRAW, sourceLabel: libraryLabel(context.referenceRAW), expectation: expectation()),
            copyJob(path: "\(root)/山野之行_01.JPG", source: chinese, sourceLabel: libraryLabel(chinese), expectation: expectation(notes: ["含中文与全角字符的文件名"])),
        ]
        try run(jobs, context, &accumulator)
        return try finishGroup(
            group: .names, roots: [root], accumulator: accumulator, context: context,
            counts: [counts(root, sources: 3, pairs: 1, photos: 2)],
            dayOrder: [], changes: [], expectedPairs: nil,
            notes: ["目录名 \(directory.count) 个 ASCII 字符，文件名 \(stem.count + 4) 个 ASCII 字符（含扩展名）",
                    "目录内只保留这三个文件"]
        )
    }

    private static func makeOrientation(_ context: context) throws -> groupRecord {
        var accumulator = accumulator()
        let root = "orientation"
        let source = try jpeg(context, 19)
        var jobs: [fileJob] = []
        let colors = cornerBlockSpecs.map { "\($0.name)=\(Int($0.red * 255)),\(Int($0.green * 255)),\(Int($0.blue * 255))" }
        for orientation in 1...8 {
            jobs.append(reencodeJob(
                path: "\(root)/corner_\(String(format: "%02d", orientation)).JPG", source: source, sourceLabel: libraryLabel(source),
                frames: [frameSpec(source: source, target: nil, crop: false, cornerBlocks: true, preserveOrientation: false,
                                   metadata: metadataSpec(orientation: orientation))],
                modified: fixedModified,
                expectation: expectation(
                    pixelWidth: context.facts.rawMainWidth, pixelHeight: context.facts.rawMainHeight, orientation: orientation,
                    absent: timeFields(except: []), noThumbnail: true, cornerColors: colors,
                    notes: ["角落色块按未校正像素空间记录，方向校正后的位置由检查程序按 EXIF 方向推导"]
                )
            ))
        }
        try run(jobs, context, &accumulator)
        return try finishGroup(
            group: .orientation, roots: [root], accumulator: accumulator, context: context,
            counts: [counts(root, sources: 8, pairs: 0, photos: 8)],
            dayOrder: [], changes: [], expectedPairs: nil,
            notes: ["非正方形真实照片叠加四个已知颜色角落色块，EXIF 方向 1–8", "色块边长 \(cornerBlockSize) 像素"]
        )
    }

    private static func makeDamaged(_ context: context) throws -> groupRecord {
        var accumulator = accumulator()
        let day = captureDay(context)
        let stamp = wallTime(year: day.year, month: day.month, day: day.day, hour: 12, minute: 0, second: 0)
        let oneSide = "damaged/oneSide"
        let bothSides = "damaged/bothSides"
        let partial = "damaged/partial"
        let first = try jpeg(context, 0)
        let second = try jpeg(context, 1)
        let third = try jpeg(context, 2)
        let fourth = try jpeg(context, 3)
        let okOne = try jpeg(context, 20)
        let okTwo = try jpeg(context, 21)
        let jobs: [fileJob] = [
            truncateJob(path: "\(oneSide)/pair.JPG", source: first, sourceLabel: libraryLabel(first), length: 8, modified: stamp,
                        expectation: expectation(size: 8, decodable: false, notes: ["配对一侧损坏，另一侧 RAW 可回退"])),
            copyJob(path: "\(oneSide)/pair.RW2", source: context.referenceRAW, sourceLabel: libraryLabel(context.referenceRAW), expectation: expectation()),
            truncateJob(path: "\(bothSides)/a.JPG", source: second, sourceLabel: libraryLabel(second), length: 8, modified: stamp,
                        expectation: expectation(size: 8, decodable: false)),
            truncateJob(path: "\(bothSides)/a.RW2", source: try raw(context, 1), sourceLabel: libraryLabel(try raw(context, 1)), length: 8, modified: stamp,
                        expectation: expectation(size: 8, decodable: false)),
            truncateJob(path: "\(bothSides)/b.JPG", source: third, sourceLabel: libraryLabel(third), length: 8, modified: stamp,
                        expectation: expectation(size: 8, decodable: false, notes: ["两张照片的全部来源均损坏"])),
            truncateJob(path: "\(partial)/c.JPG", source: fourth, sourceLabel: libraryLabel(fourth), length: 8, modified: stamp,
                        expectation: expectation(size: 8, decodable: false, notes: ["部分失败样本中的损坏照片"])),
            copyJob(path: "\(partial)/d.JPG", source: okOne, sourceLabel: libraryLabel(okOne), expectation: expectation()),
            copyJob(path: "\(partial)/e.JPG", source: okTwo, sourceLabel: libraryLabel(okTwo), expectation: expectation()),
        ]
        try run(jobs, context, &accumulator)
        return try finishGroup(
            group: .damaged, roots: [oneSide, bothSides, partial], accumulator: accumulator, context: context,
            counts: [counts(oneSide, sources: 2, pairs: 1, photos: 1), counts(bothSides, sources: 3, pairs: 1, photos: 2), counts(partial, sources: 3, pairs: 0, photos: 3)],
            dayOrder: [], changes: [], expectedPairs: nil,
            notes: ["损坏副本只保留来源的前 8 字节，修改时间固定在可读照片的拍摄日 \(stamp.dayKey)（导入时区）",
                    "bothSides 期望全部失败 2 张、1 对未比较；partial 期望部分失败 1 张、2 对未比较"]
        )
    }

    private static func makeSameDay(_ context: context) throws -> groupRecord {
        var accumulator = accumulator()
        let pairRoot = "sameDay/pair"
        let trioRoot = "sameDay/trio"
        let quartetRoot = "sameDay/quartet"
        let one = try jpeg(context, 22)
        let two = try jpeg(context, 23)
        let trio = try jpeg(context, 24)
        let quartet = try jpeg(context, 25)
        var jobs: [fileJob] = [
            copyJob(path: "\(pairRoot)/one.JPG", source: one, sourceLabel: libraryLabel(one), expectation: expectation()),
            copyJob(path: "\(pairRoot)/two.JPG", source: two, sourceLabel: libraryLabel(two), expectation: expectation()),
        ]
        for name in ["one.JPG", "two.JPG", "three.JPG"] {
            jobs.append(copyJob(path: "\(trioRoot)/\(name)", source: trio, sourceLabel: libraryLabel(trio),
                                expectation: expectation(notes: ["同一张真实 JPG 的不同名称副本"])))
        }
        for name in ["one.JPG", "two.JPG", "three.JPG", "four.JPG"] {
            jobs.append(copyJob(path: "\(quartetRoot)/\(name)", source: quartet, sourceLabel: libraryLabel(quartet),
                                expectation: expectation(notes: ["同一张真实 JPG 的不同名称副本"])))
        }
        try run(jobs, context, &accumulator)
        return try finishGroup(
            group: .sameDay, roots: [pairRoot, trioRoot, quartetRoot], accumulator: accumulator, context: context,
            counts: [counts(pairRoot, sources: 2, pairs: 0, photos: 2), counts(trioRoot, sources: 3, pairs: 0, photos: 3), counts(quartetRoot, sources: 4, pairs: 0, photos: 4)],
            dayOrder: [], changes: [], expectedPairs: nil,
            notes: ["pair 为两张不同的同日真实照片；trio 与 quartet 为同一张有纹理真实 JPG 的同日副本"]
        )
    }

    private enum loadKind { case sameDay, threeDays, thousand }

    private static func makeLoadTimes(_ context: context, kind: loadKind) throws -> groupRecord {
        var accumulator = accumulator()
        let root: String
        let total: Int
        let count = min(context.options.loadPhotoCount, context.jpegs.count)
        guard count == context.options.loadPhotoCount else {
            throw failure.setup("真实图库 JPG 数量 \(context.jpegs.count) 少于 loadPhotoCount \(context.options.loadPhotoCount)")
        }
        let roundDates = [16, 17, 18]
        switch kind {
        case .sameDay:
            root = "loadSameDay"
            total = count * 3
        case .threeDays:
            root = "loadThreeDays"
            total = count * 3
        case .thousand:
            root = "loadThousand"
            total = context.options.thousandCount
        }
        let maxRound = max(1, (total + count - 1) / count)
        let width = max(2, String(maxRound).count)
        var jobs: [fileJob] = []
        var perRound = Set<Int>()
        for index in 0..<total {
            let source = context.jpegs[index % count]
            let round = index / count + 1
            let day: Int
            switch kind {
            case .sameDay, .thousand: day = 18
            case .threeDays: day = roundDates[min(round, 3) - 1]
            }
            guard let metadata = originalTime(source), let wall = wallTime.parseExif(metadata.date) else {
                throw failure.setup("来源 \(source.lastPathComponent) 缺少 DateTimeOriginal")
            }
            let subsec = metadata.subsec
            let offset = metadata.offset
            let rewritten = String(format: "2026:06:%02d %02d:%02d:%02d", day, wall.hour, wall.minute, wall.second)
            let name = String(format: "%0\(width)d_", round) + source.lastPathComponent
            jobs.append(reencodeJob(
                path: "\(root)/\(name)", source: source, sourceLabel: libraryLabel(source),
                metadata: metadataSpec(original: rewritten, originalSubsec: subsec, originalOffset: offset),
                modified: fixedModified,
                digestWanted: index % count == 0,
                expectation: expectation(
                    original: rewritten, originalSubsec: subsec, originalOffset: offset,
                    absent: timeFields(except: ["original", "originalSubsec", "originalOffset"]),
                    notes: index % count == 0 ? [] : ["负载样本，未逐个计算摘要与缩略图标记"]
                )
            ))
            perRound.insert(day)
        }
        try run(jobs, context, &accumulator)
        let pairs: Int
        switch kind {
        case .sameDay, .thousand: pairs = total * (total - 1) / 2
        case .threeDays: pairs = 3 * (count * (count - 1) / 2)
        }
        return try finishGroup(
            group: kind == .sameDay ? .loadSameDay : (kind == .threeDays ? .loadThreeDays : .loadThousand),
            roots: [root], accumulator: accumulator, context: context,
            counts: [counts(root, sources: total, pairs: 0, photos: total)],
            dayOrder: [], changes: [], expectedPairs: pairs,
            notes: ["用 ImageIO 保留真实图像并改写 Original 日期，时间、秒与偏移沿用来源",
                    "实际照片数 \(total)，负载参数 loadPhotoCount=\(context.options.loadPhotoCount)",
                    perRound.count > 1 ? "按轮次分别使用 6 月 \(perRound.sorted().map(String.init).joined(separator: "、")) 日" : "全部照片使用 2026 年 6 月 18 日"]
        )
    }

    private static func expectation(
        type: String? = nil,
        frameCount: Int? = nil,
        primaryIndex: Int? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        orientation: Int? = nil,
        original: String? = nil,
        originalSubsec: String? = nil,
        originalOffset: String? = nil,
        digitized: String? = nil,
        digitizedSubsec: String? = nil,
        digitizedOffset: String? = nil,
        tiffDateTime: String? = nil,
        subsecTime: String? = nil,
        offsetTime: String? = nil,
        absent: [String] = [],
        size: Int? = nil,
        mode: UInt32? = nil,
        readable: Bool? = nil,
        noThumbnail: Bool? = nil,
        decodable: Bool? = nil,
        thumbnail: Bool? = nil,
        cornerColors: [String]? = nil,
        capture: captureExpectation? = nil,
        notes: [String] = []
    ) -> fileExpectation {
        fileExpectation(
            type: type, frameCount: frameCount, primaryIndex: primaryIndex, pixelWidth: pixelWidth, pixelHeight: pixelHeight,
            orientation: orientation, original: original, originalSubsec: originalSubsec, originalOffset: originalOffset,
            digitized: digitized, digitizedSubsec: digitizedSubsec, digitizedOffset: digitizedOffset, tiffDateTime: tiffDateTime,
            subsecTime: subsecTime, offsetTime: offsetTime, absentFields: absent, size: size, mode: mode,
            modifiedWall: nil, modifiedEpoch: nil, readable: readable, noThumbnail: noThumbnail, decodable: decodable,
            thumbnail: thumbnail, cornerColors: cornerColors, capture: capture, notes: notes
        )
    }

    private static func reencodeJob(
        path: String,
        source: URL,
        sourceLabel: String,
        uti: String = "public.jpeg",
        metadata: metadataSpec = metadataSpec(),
        preserveOrientation: Bool = true,
        frames: [frameSpec]? = nil,
        modified: wallTime?,
        digestWanted: Bool = true,
        expectation: fileExpectation
    ) -> fileJob {
        let resolved = frames ?? [frameSpec(source: source, target: nil, crop: false, cornerBlocks: false,
                                            preserveOrientation: preserveOrientation, metadata: metadata)]
        return fileJob(
            path: path, kind: "reencoded", source: source, sourceLabel: sourceLabel,
            encode: encodeSpec(uti: uti, quality: jpegQuality, frames: resolved),
            patch: .none, truncatedLength: nil, symlinkTarget: nil, mode: nil, modified: modified,
            expectation: expectation, digestWanted: digestWanted, notes: []
        )
    }

    private static func copyJob(
        path: String, source: URL, sourceLabel: String, mode: UInt32? = nil, digestWanted: Bool = true, expectation: fileExpectation
    ) -> fileJob {
        fileJob(path: path, kind: "copy", source: source, sourceLabel: sourceLabel, encode: nil, patch: .none,
                truncatedLength: nil, symlinkTarget: nil, mode: mode, modified: nil,
                expectation: expectation, digestWanted: digestWanted, notes: [])
    }

    private static func truncateJob(
        path: String, source: URL, sourceLabel: String, length: Int, modified: wallTime?, expectation: fileExpectation
    ) -> fileJob {
        fileJob(path: path, kind: "truncated", source: source, sourceLabel: sourceLabel, encode: nil, patch: .none,
                truncatedLength: length, symlinkTarget: nil, mode: nil, modified: modified,
                expectation: expectation, digestWanted: true, notes: [])
    }

    private static func patchJob(
        path: String, source: URL, sourceLabel: String, patch: patchSpec, modified: wallTime?, expectation: fileExpectation
    ) -> fileJob {
        fileJob(path: path, kind: "patched", source: source, sourceLabel: sourceLabel, encode: nil, patch: patch,
                truncatedLength: nil, symlinkTarget: nil, mode: nil, modified: modified,
                expectation: expectation, digestWanted: true, notes: [])
    }

    private static func symlinkJob(path: String, target: String, expectation: fileExpectation) -> fileJob {
        fileJob(path: path, kind: "symlink", source: nil, sourceLabel: nil, encode: nil, patch: .none,
                truncatedLength: nil, symlinkTarget: target, mode: nil, modified: nil,
                expectation: expectation, digestWanted: false, notes: [])
    }

    private static func counts(_ root: String, sources: Int, pairs: Int, photos: Int) -> countsRecord {
        countsRecord(root: root, sources: sources, pairs: pairs, photos: photos,
                     measuredSources: -1, measuredPairs: -1, measuredPhotos: -1, pairedStems: [])
    }

    private static func run(_ jobs: [fileJob], _ context: context, _ accumulator: inout accumulator) throws {
        let output = context.output
        let zone = context.zone
        let results = try mapConcurrently(jobs, workers: context.options.workerCount) { _, job in
            try generate(job, output: output, zone: zone)
        }
        for (index, job) in jobs.enumerated() {
            let record = try finish(job, generation: results[index], context: context, accumulator: &accumulator)
            accumulator.files.append(record)
            accumulator.failures.append(contentsOf: record.issues)
        }
    }

    private static func generate(_ job: fileJob, output: URL, zone: TimeZone) throws -> generationResult {
        let destination = output.appendingPathComponent(job.path)
        try ensureWritable(destination, output: output)
        try makeDirectory(destination.deletingLastPathComponent())
        var patched: [Int] = []
        var prefixDigest: String?
        if let spec = job.encode {
            try encode(spec, to: destination)
        } else if let target = job.symlinkTarget {
            guard symlink(target, destination.path) == 0 else {
                throw failure.setup("无法创建符号链接 \(job.path)：\(String(cString: strerror(errno)))")
            }
        } else if let length = job.truncatedLength {
            guard let source = job.source else { throw failure.setup("样本 \(job.path) 缺少来源") }
            let data = try readFile(source)
            let prefix = Data(data.prefix(length))
            prefixDigest = sha256Hex(prefix)
            try writeNewFile(destination, data: prefix)
        } else if let source = job.source {
            switch job.patch {
            case .none:
                try cloneFile(source, to: destination)
            case .zeroAllOccurrences(let needle):
                var data = try readFile(source)
                patched = try zeroOccurrences(&data, needle: needle)
                try writeNewFile(destination, data: data)
            case .zeroOriginalTimes:
                var data = try readFile(source)
                patched = try zeroOriginalTimes(&data)
                try writeNewFile(destination, data: data)
            }
        } else {
            throw failure.setup("样本 \(job.path) 缺少来源")
        }
        if let mode = job.mode {
            guard chmod(destination.path, mode_t(mode)) == 0 else {
                throw failure.setup("无法设置权限 \(job.path)：\(String(cString: strerror(errno)))")
            }
        }
        if let modified = job.modified {
            guard let epoch = modified.epoch(in: zone) else { throw failure.setup("无法换算修改时间 \(modified.text)") }
            var times = [timespec(tv_sec: Int(epoch), tv_nsec: 0), timespec(tv_sec: Int(epoch), tv_nsec: 0)]
            let result = destination.withUnsafeFileSystemRepresentation { path in
                times.withUnsafeMutableBufferPointer { buffer in
                    utimensat(AT_FDCWD, path!, buffer.baseAddress, 0)
                }
            }
            guard result == 0 else {
                throw failure.setup("无法设置修改时间 \(job.path)：\(String(cString: strerror(errno)))")
            }
        }
        return generationResult(patchedOffsets: patched, prefixDigest: prefixDigest)
    }

    private static func finish(
        _ job: fileJob, generation: generationResult, context: context, accumulator: inout accumulator
    ) throws -> fileRecord {
        let url = context.output.appendingPathComponent(job.path)
        var issues: [String] = []
        var expectation = job.expectation
        if let modified = job.modified, let epoch = modified.epoch(in: context.zone) {
            expectation.modifiedWall = modified.text
            expectation.modifiedEpoch = epoch
        }
        var notes = job.notes + expectation.notes
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw failure.setup("样本缺失：\(job.path)") }
        let version = makeVersionRecord(info)
        let isSymlink = (info.st_mode & S_IFMT) == S_IFLNK
        var readable: Bool?
        var image: imageRecord?
        var digest: String?
        var symlinkTarget: String?
        var sourceDigest: String?

        if let source = job.source {
            let label = job.sourceLabel ?? source.lastPathComponent
            let value = try context.digests.digest(source)
            sourceDigest = value
            if !accumulator.seenSources.contains(source.path) {
                accumulator.seenSources.insert(source.path)
                var sourceInfo = stat()
                lstat(source.path, &sourceInfo)
                accumulator.sources.append(sourceRecord(label: label, path: source.path, digest: value, size: Int(sourceInfo.st_size)))
            }
        }

        if isSymlink {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let length = readlink(url.path, &buffer, buffer.count - 1)
            if length > 0 {
                symlinkTarget = String(decoding: buffer[0..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
            if let expected = job.symlinkTarget, symlinkTarget != expected {
                issues.append("\(job.path)：链接目标期望 \(expected) 实测 \(symlinkTarget ?? "nil")")
            }
        } else {
            let descriptor = url.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
            if descriptor >= 0 {
                close(descriptor)
                readable = true
                image = readImage(url, expectation: expectation)
                if job.digestWanted { digest = try context.digests.digest(url) }
            } else {
                readable = false
                notes.append("只读打开被拒绝：\(String(cString: strerror(errno)))")
            }
        }

        if let expected = expectation.size, Int(info.st_size) != expected {
            issues.append("\(job.path)：大小期望 \(expected) 实测 \(info.st_size)")
        }
        if let expected = expectation.mode, (info.st_mode & 0o7777) != expected {
            issues.append("\(job.path)：权限期望 \(String(expected, radix: 8)) 实测 \(String(info.st_mode & 0o7777, radix: 8))")
        }
        if let expected = expectation.readable, readable != expected {
            issues.append("\(job.path)：可读性期望 \(expected) 实测 \(readable.map(String.init) ?? "nil")")
        }
        if let expected = expectation.modifiedEpoch {
            if Int64(info.st_mtimespec.tv_sec) != expected || info.st_mtimespec.tv_nsec != 0 {
                issues.append("\(job.path)：修改时间期望 \(expectation.modifiedWall ?? "")（\(expected)）实测 \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)")
            }
        }
        if let expected = generation.prefixDigest, digest != expected {
            issues.append("\(job.path)：截断内容摘要与来源前 8 字节不一致")
        }
        if job.kind == "copy", let sourceDigest, let digest, digest != sourceDigest {
            issues.append("\(job.path)：副本摘要与来源不一致")
        }
        verifyImage(image, expectation, path: job.path, issues: &issues)

        return fileRecord(
            path: job.path, kind: job.kind, source: job.sourceLabel, sourceDigest: sourceDigest, digest: digest,
            size: Int(info.st_size), version: version, image: image, patchedOffsets: generation.patchedOffsets,
            symlinkTarget: symlinkTarget, readable: readable, expectation: expectation,
            verified: issues.isEmpty, issues: issues, notes: notes
        )
    }

    private static func verifyImage(
        _ record: imageRecord?, _ expectation: fileExpectation, path: String, issues: inout [String]
    ) {
        let wantsImage = expectation.type != nil || expectation.frameCount != nil || expectation.pixelWidth != nil
            || expectation.original != nil || expectation.digitized != nil || expectation.tiffDateTime != nil
            || !expectation.absentFields.isEmpty || expectation.noThumbnail != nil || expectation.decodable != nil
            || expectation.thumbnail != nil || expectation.cornerColors != nil
        let wantsFrame = expectation.type != nil || expectation.frameCount != nil || expectation.primaryIndex != nil
            || expectation.pixelWidth != nil || expectation.pixelHeight != nil || expectation.orientation != nil
            || expectation.original != nil || expectation.digitized != nil || expectation.tiffDateTime != nil
            || expectation.subsecTime != nil || expectation.offsetTime != nil || !expectation.absentFields.isEmpty
        guard let record else {
            if wantsImage { issues.append("\(path)：无法读取图像属性") }
            return
        }
        if let expected = expectation.type, record.type != expected {
            issues.append("\(path)：容器类型期望 \(expected) 实测 \(record.type ?? "nil")")
        }
        if let expected = expectation.frameCount, record.frameCount != expected {
            issues.append("\(path)：帧数期望 \(expected) 实测 \(record.frameCount)")
        }
        if let expected = expectation.primaryIndex, record.primaryIndex != expected {
            issues.append("\(path)：主图索引期望 \(expected) 实测 \(record.primaryIndex)")
        }
        if let expected = expectation.noThumbnail {
            if let measured = record.nestedJpegCount, (measured == 0) != expected {
                issues.append("\(path)：无缩略图期望 \(expected)，实测嵌套 JPEG 数 \(measured)")
            } else if record.nestedJpegCount == nil {
                issues.append("\(path)：未取得嵌套 JPEG 计数")
            }
        }
        if let expected = expectation.decodable, record.decodable != expected {
            issues.append("\(path)：可解码性期望 \(expected) 实测 \(record.decodable.map(String.init) ?? "nil")")
        }
        if expectation.thumbnail == true, record.thumbnailWidth == nil {
            issues.append("\(path)：ImageIO 无法从该文件生成缩略图")
        }
        if let expected = expectation.cornerColors {
            guard let measured = record.cornerSamples, measured.count == expected.count else {
                issues.append("\(path)：未取得角落色块采样")
                return
            }
            for (index, name) in expected.enumerated() {
                let expectedParts = name.split(separator: "=")
                let measuredParts = measured[index].split(separator: "=")
                guard expectedParts.count == 2, measuredParts.count == 2 else {
                    issues.append("\(path)：角落色块记录格式错误")
                    continue
                }
                let expectedValues = expectedParts[1].split(separator: ",").compactMap { Int($0) }
                let measuredValues = measuredParts[1].split(separator: ",").compactMap { Int($0) }
                guard expectedValues.count == 3, measuredValues.count == 3 else {
                    issues.append("\(path)：角落色块数值格式错误")
                    continue
                }
                for channel in 0..<3 where abs(expectedValues[channel] - measuredValues[channel]) > 12 {
                    issues.append("\(path)：角落 \(expectedParts[0]) 通道 \(channel) 期望 \(expectedValues[channel]) 实测 \(measuredValues[channel])")
                }
            }
        }
        guard let frame = record.frames.first(where: { $0.index == record.primaryIndex }) else {
            if wantsFrame { issues.append("\(path)：主图索引 \(record.primaryIndex) 无属性") }
            return
        }
        if let expected = expectation.pixelWidth, frame.pixelWidth != expected {
            issues.append("\(path)：主图宽期望 \(expected) 实测 \(frame.pixelWidth)")
        }
        if let expected = expectation.pixelHeight, frame.pixelHeight != expected {
            issues.append("\(path)：主图高期望 \(expected) 实测 \(frame.pixelHeight)")
        }
        if let expected = expectation.orientation, frame.orientation != expected {
            issues.append("\(path)：方向期望 \(expected) 实测 \(frame.orientation)")
        }
        let fields: [(String, String?, String?)] = [
            ("original", expectation.original, frame.original),
            ("originalSubsec", expectation.originalSubsec, frame.originalSubsec),
            ("originalOffset", expectation.originalOffset, frame.originalOffset),
            ("digitized", expectation.digitized, frame.digitized),
            ("digitizedSubsec", expectation.digitizedSubsec, frame.digitizedSubsec),
            ("digitizedOffset", expectation.digitizedOffset, frame.digitizedOffset),
            ("tiffDateTime", expectation.tiffDateTime, frame.tiffDateTime),
            ("subsecTime", expectation.subsecTime, frame.subsecTime),
            ("offsetTime", expectation.offsetTime, frame.offsetTime),
        ]
        for (name, expected, measured) in fields {
            if let expected, expected != measured {
                issues.append("\(path)：\(name) 期望 \(expected) 实测 \(measured ?? "nil")")
            }
        }
        for name in expectation.absentFields {
            guard let entry = fields.first(where: { $0.0 == name }), let measured = entry.2, !measured.isEmpty else { continue }
            issues.append("\(path)：\(name) 期望缺失 实测 \(measured)")
        }
    }

    private static func finishGroup(
        group item: group, roots: [String], accumulator: accumulator, context: context,
        counts expected: [countsRecord], dayOrder: [dayOrderRecord], changes: [changeSample],
        expectedPairs: Int?, notes: [String]
    ) throws -> groupRecord {
        var measured: [countsRecord] = []
        var failures = accumulator.failures
        for record in expected {
            let root = context.output.appendingPathComponent(record.root)
            let value = try measureCounts(root)
            if value.sources != record.sources || value.pairs != record.pairs || value.photos != record.photos {
                failures.append("\(record.root)：计数期望 源 \(record.sources)/对 \(record.pairs)/张 \(record.photos) 实测 源 \(value.sources)/对 \(value.pairs)/张 \(value.photos)")
            }
            measured.append(countsRecord(root: record.root, sources: record.sources, pairs: record.pairs, photos: record.photos,
                                         measuredSources: value.sources, measuredPairs: value.pairs, measuredPhotos: value.photos,
                                         pairedStems: value.pairedStems))
        }
        return groupRecord(
            group: item.rawValue, roots: roots, files: accumulator.files, sources: accumulator.sources,
            counts: measured, dayOrder: dayOrder, changes: changes, expectedPairs: expectedPairs,
            notes: notes, failures: failures
        )
    }

    private static func measureCounts(_ root: URL) throws -> (sources: Int, pairs: Int, photos: Int, pairedStems: [String]) {
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        var regular: [String] = []
        for name in names.sorted() {
            if name.hasPrefix(".") { continue }
            var info = stat()
            guard lstat(root.appendingPathComponent(name).path, &info) == 0 else { continue }
            guard (info.st_mode & S_IFMT) == S_IFREG else { continue }
            let ext = (name as NSString).pathExtension.lowercased()
            guard supportedExtensions.contains(ext) else { continue }
            regular.append(name)
        }
        var jpgStems: [String: [String]] = [:]
        var rawStems: [String: [String]] = [:]
        for name in regular {
            let stem = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension.lowercased()
            if ext == "jpg" || ext == "jpeg" { jpgStems[stem, default: []].append(name) }
            if ext == "cr2" || ext == "rw2" { rawStems[stem, default: []].append(name) }
        }
        var pairs = 0
        var pairedStems: [String] = []
        var consumed = Set<String>()
        for (stem, jpgs) in jpgStems.sorted(by: { $0.key < $1.key }) where jpgs.count == 1 && (rawStems[stem]?.count ?? 0) == 1 {
            pairs += 1
            pairedStems.append(stem)
            consumed.insert(jpgs[0])
            consumed.insert(rawStems[stem]![0])
        }
        let photos = regular.count - pairs
        return (regular.count, pairs, photos, pairedStems)
    }

    private static func longDirectoryName() -> String {
        let base = "pickpickLongLibraryName"
        return base + String(repeating: "0123456789", count: 4) + String(repeating: "x", count: 64 - base.count - 40)
    }

    private static func longFileStem() -> String {
        let base = "DSC_0001_"
        return base + String(repeating: "abcdefghij", count: 5) + String(repeating: "y", count: 60 - base.count - 50)
    }

    private static func libraryLabel(_ url: URL) -> String { "library:\(url.lastPathComponent)" }
    private static func resourceLabel(_ url: URL) -> String { "resources:\(url.lastPathComponent)" }
    private static func outputLabel(_ path: String) -> String { "output:\(path)" }

    private static func timeFields(except keep: [String]) -> [String] {
        let all = ["original", "originalSubsec", "originalOffset", "digitized", "digitizedSubsec", "digitizedOffset",
                   "tiffDateTime", "subsecTime", "offsetTime"]
        return all.filter { !keep.contains($0) }
    }

    private static func captureDay(_ context: context) -> wallTime {
        guard let original = originalTime(context.referenceJPG)?.date, let wall = wallTime.parseExif(original) else {
            return wallTime(year: 2026, month: 12, day: 20, hour: 12, minute: 0, second: 0)
        }
        return wall
    }

    private static func jpeg(_ context: context, _ index: Int) throws -> URL {
        guard index < context.jpegs.count else {
            throw failure.setup("真实图库 JPG 数量不足：需要第 \(index + 1) 张，实有 \(context.jpegs.count) 张")
        }
        return context.jpegs[index]
    }

    private static func raw(_ context: context, _ index: Int) throws -> URL {
        guard index < context.raws.count else {
            throw failure.setup("真实图库 RAW 数量不足：需要第 \(index + 1) 个，实有 \(context.raws.count) 个")
        }
        return context.raws[index]
    }

    private static func sampleWebps(_ root: URL) throws -> [URL] {
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { ($0 as NSString).pathExtension.lowercased() == "webp" }
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        return names.map { root.appendingPathComponent($0) }
    }

    private static func fileSize(_ url: URL) throws -> Int {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw failure.setup("无法读取大小：\(url.path)") }
        return Int(info.st_size)
    }

    private static func ensureWritable(_ url: URL, output: URL) throws {
        let target = url.standardizedFileURL.path
        guard target.hasPrefix(output.standardizedFileURL.path + "/") else {
            throw failure.setup("拒绝写入输出目录之外：\(target)")
        }
        var info = stat()
        if lstat(target, &info) == 0 {
            throw failure.setup("目标已存在，拒绝覆盖：\(target)")
        }
    }

    private static func makeDirectory(_ url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw failure.setup("无法创建目录 \(url.path)：\(error.localizedDescription)")
        }
    }

    private static func readFile(_ url: URL) throws -> Data {
        let descriptor = url.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY | O_NOFOLLOW) }
        guard descriptor >= 0 else {
            throw failure.setup("无法读取 \(url.path)：\(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw failure.setup("来源不是普通文件：\(url.path)")
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw failure.setup("读取失败 \(url.path)：\(String(cString: strerror(errno)))")
            }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }
        return data
    }

    private static func readRange(_ url: URL, offset: Int, length: Int) throws -> Data {
        let descriptor = url.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY | O_NOFOLLOW) }
        guard descriptor >= 0 else {
            throw failure.setup("无法读取 \(url.path)：\(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(length, 1 << 20))
        var remaining = length
        var position = off_t(offset)
        while remaining > 0 {
            let want = min(remaining, buffer.count)
            let count = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, want, position) }
            if count < 0 {
                if errno == EINTR { continue }
                throw failure.setup("读取失败 \(url.path)：\(String(cString: strerror(errno)))")
            }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
            position += off_t(count)
            remaining -= count
        }
        return data
    }

    private static func writeNewFile(_ url: URL, data: Data) throws {
        let descriptor = url.withUnsafeFileSystemRepresentation { open($0!, O_WRONLY | O_CREAT | O_EXCL, 0o644) }
        guard descriptor >= 0 else {
            throw failure.setup("无法创建 \(url.path)：\(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw failure.setup("写入失败 \(url.path)：\(String(cString: strerror(errno)))")
                }
                offset += written
            }
        }
    }

    private static func cloneFile(_ source: URL, to destination: URL) throws {
        var sourceInfo = stat()
        guard lstat(source.path, &sourceInfo) == 0, (sourceInfo.st_mode & S_IFMT) == S_IFREG else {
            throw failure.setup("来源不是普通文件：\(source.path)")
        }
        let result = source.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to in clonefile(from!, to!, 0) }
        }
        if result == 0 { return }
        let data = try readFile(source)
        try writeNewFile(destination, data: data)
        chmod(destination.path, sourceInfo.st_mode & 0o7777)
        var times = [sourceInfo.st_mtimespec, sourceInfo.st_atimespec]
        _ = destination.withUnsafeFileSystemRepresentation { path in
            times.withUnsafeMutableBufferPointer { buffer in utimensat(AT_FDCWD, path!, buffer.baseAddress, 0) }
        }
    }

    private static func digestFile(_ url: URL) throws -> String {
        let descriptor = url.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY | O_NOFOLLOW) }
        guard descriptor >= 0 else {
            throw failure.setup("无法读取 \(url.path)：\(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw failure.setup("读取失败 \(url.path)：\(String(cString: strerror(errno)))")
            }
            if count == 0 { break }
            buffer.withUnsafeBytes { raw in
                hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: raw[0..<count]))
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func makeVersionRecord(_ info: stat) -> versionRecord {
        versionRecord(
            device: UInt64(info.st_dev), inode: UInt64(info.st_ino), mode: UInt32(info.st_mode), links: UInt32(info.st_nlink),
            size: UInt64(info.st_size), modifiedSeconds: Int64(info.st_mtimespec.tv_sec),
            modifiedNanoseconds: Int(info.st_mtimespec.tv_nsec), changedSeconds: Int64(info.st_ctimespec.tv_sec),
            changedNanoseconds: Int(info.st_ctimespec.tv_nsec)
        )
    }

    private static func encode(_ spec: encodeSpec, to destination: URL) throws {
        guard let creator = CGImageDestinationCreateWithURL(destination as CFURL, spec.uti as CFString, spec.frames.count, nil) else {
            throw failure.setup("无法创建图像目标：\(destination.path)")
        }
        let destinationProperties: [CFString: Any] = [kCGImageDestinationEmbedThumbnail: false]
        CGImageDestinationSetProperties(creator, destinationProperties as CFDictionary)
        for frame in spec.frames {
            let decoded = try decodeImage(frame.source)
            let rendered = try render(decoded.image, target: frame.target, crop: frame.crop, cornerBlocks: frame.cornerBlocks)
            var properties = imageProperties(frame.metadata, sourceOrientation: frame.preserveOrientation ? decoded.orientation : nil)
            if let quality = spec.quality { properties[kCGImageDestinationLossyCompressionQuality] = quality }
            CGImageDestinationAddImage(creator, rendered, properties as CFDictionary)
        }
        guard CGImageDestinationFinalize(creator) else {
            throw failure.setup("无法写出图像：\(destination.path)")
        }
    }

    private static func decodeImage(_ url: URL) throws -> (image: CGImage, orientation: Int) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw failure.setup("无法打开来源：\(url.path)")
        }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let image = CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            throw failure.setup("无法解码来源：\(url.path)")
        }
        var orientation = 1
        if let raw = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any],
           let value = raw[kCGImagePropertyOrientation as String] as? Int {
            orientation = value
        }
        return (image, orientation)
    }

    private static func render(_ image: CGImage, target: pixelSize?, crop: Bool, cornerBlocks: Bool) throws -> CGImage {
        let width = target?.width ?? image.width
        let height = target?.height ?? image.height
        guard width > 0, height > 0 else { throw failure.setup("无效目标尺寸") }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw failure.setup("无法创建位图上下文")
        }
        context.interpolationQuality = .high
        var drawRect = CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height))
        if let target {
            if crop {
                let targetAspect = Double(target.width) / Double(target.height)
                let sourceAspect = Double(image.width) / Double(image.height)
                var cropWidth = Double(image.width)
                var cropHeight = Double(image.height)
                if sourceAspect > targetAspect { cropWidth = cropHeight * targetAspect } else { cropHeight = cropWidth / targetAspect }
                let fullWidth = Double(image.width) * Double(width) / cropWidth
                let fullHeight = Double(image.height) * Double(height) / cropHeight
                drawRect = CGRect(x: -CGFloat((fullWidth - Double(width)) / 2), y: -CGFloat((fullHeight - Double(height)) / 2),
                                  width: CGFloat(fullWidth), height: CGFloat(fullHeight))
            } else {
                drawRect = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
            }
        }
        context.draw(image, in: drawRect)
        if cornerBlocks {
            let size = CGFloat(cornerBlockSize)
            guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw failure.setup("无法取得 sRGB 色彩空间") }
            for block in cornerBlockSpecs {
                guard let color = CGColor(colorSpace: space, components: [block.red, block.green, block.blue, 1]) else {
                    throw failure.setup("无法创建色块颜色")
                }
                context.setFillColor(color)
                let originX = block.isLeft ? 0 : CGFloat(width) - size
                let originY = block.isTop ? CGFloat(height) - size : 0
                context.fill(CGRect(x: originX, y: originY, width: size, height: size))
            }
        }
        guard let result = context.makeImage() else { throw failure.setup("无法生成位图") }
        return result
    }

    private static func imageProperties(_ spec: metadataSpec, sourceOrientation: Int?) -> [CFString: Any] {
        var exif: [CFString: Any] = [:]
        if let value = spec.original { exif[kCGImagePropertyExifDateTimeOriginal] = value }
        if let value = spec.originalSubsec { exif[kCGImagePropertyExifSubsecTimeOriginal] = value }
        if let value = spec.originalOffset { exif[kCGImagePropertyExifOffsetTimeOriginal] = value }
        if let value = spec.digitized { exif[kCGImagePropertyExifDateTimeDigitized] = value }
        if let value = spec.digitizedSubsec { exif[kCGImagePropertyExifSubsecTimeDigitized] = value }
        if let value = spec.digitizedOffset { exif[kCGImagePropertyExifOffsetTimeDigitized] = value }
        if let value = spec.subsecTime { exif[kCGImagePropertyExifSubsecTime] = value }
        if let value = spec.offsetTime { exif[kCGImagePropertyExifOffsetTime] = value }
        var tiff: [CFString: Any] = [:]
        if let value = spec.tiffDateTime { tiff[kCGImagePropertyTIFFDateTime] = value }
        var result: [CFString: Any] = [:]
        if !exif.isEmpty { result[kCGImagePropertyExifDictionary] = exif }
        if !tiff.isEmpty { result[kCGImagePropertyTIFFDictionary] = tiff }
        if let orientation = spec.orientation ?? sourceOrientation { result[kCGImagePropertyOrientation] = orientation }
        if let primary = spec.primary { result[kCGImagePropertyPrimaryImage] = primary }
        return result
    }

    private static func readImage(_ url: URL, expectation: fileExpectation) -> imageRecord? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let frameCount = CGImageSourceGetCount(source)
        let primaryIndex = CGImageSourceGetPrimaryImageIndex(source)
        var frames: [frameRecord] = []
        for index in 0..<frameCount {
            guard let raw = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any] else { continue }
            frames.append(makeFrameRecord(index: index, raw: raw))
        }
        var nested: Int?
        if expectation.noThumbnail != nil {
            nested = try? nestedJpegCount(url)
        }
        var decodable: Bool?
        if expectation.decodable != nil {
            decodable = frameCount > 0 && CGImageSourceCreateImageAtIndex(source, primaryIndex, nil) != nil
        }
        var thumbnailWidth: Int?
        var thumbnailHeight: Int?
        if expectation.thumbnail == true, frameCount > 0 {
            let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, primaryIndex, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 256,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ] as CFDictionary)
            thumbnailWidth = thumbnail?.width
            thumbnailHeight = thumbnail?.height
        }
        var corners: [String]?
        if expectation.cornerColors != nil, let image = CGImageSourceCreateImageAtIndex(source, primaryIndex, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) {
            corners = cornerBlockSpecs.map { block in
                let x = block.isLeft ? cornerBlockSize / 2 : image.width - cornerBlockSize / 2
                let y = block.isTop ? cornerBlockSize / 2 : image.height - cornerBlockSize / 2
                guard let sample = samplePixel(image, x: x, y: y) else { return "\(block.name)=nil" }
                return "\(block.name)=\(sample.0),\(sample.1),\(sample.2)"
            }
        }
        return imageRecord(
            type: CGImageSourceGetType(source) as String?, frameCount: frameCount, primaryIndex: primaryIndex, frames: frames,
            nestedJpegCount: nested, decodable: decodable, thumbnailWidth: thumbnailWidth, thumbnailHeight: thumbnailHeight,
            cornerSamples: corners
        )
    }

    private static func makeFrameRecord(index: Int, raw: [String: Any]) -> frameRecord {
        let exif = raw[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let tiff = raw[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        func exifValue(_ key: CFString) -> String? { exif[key as String] as? String }
        func tiffValue(_ key: CFString) -> String? { tiff[key as String] as? String }
        return frameRecord(
            index: index,
            pixelWidth: raw[kCGImagePropertyPixelWidth as String] as? Int ?? 0,
            pixelHeight: raw[kCGImagePropertyPixelHeight as String] as? Int ?? 0,
            orientation: raw[kCGImagePropertyOrientation as String] as? Int ?? 1,
            primaryFlag: raw[kCGImagePropertyPrimaryImage as String] as? Bool,
            original: exifValue(kCGImagePropertyExifDateTimeOriginal),
            originalSubsec: exifValue(kCGImagePropertyExifSubsecTimeOriginal),
            originalOffset: exifValue(kCGImagePropertyExifOffsetTimeOriginal),
            digitized: exifValue(kCGImagePropertyExifDateTimeDigitized),
            digitizedSubsec: exifValue(kCGImagePropertyExifSubsecTimeDigitized),
            digitizedOffset: exifValue(kCGImagePropertyExifOffsetTimeDigitized),
            tiffDateTime: tiffValue(kCGImagePropertyTIFFDateTime),
            subsecTime: exifValue(kCGImagePropertyExifSubsecTime),
            offsetTime: exifValue(kCGImagePropertyExifOffsetTime)
        )
    }

    private static func imageSummary(_ data: Data) -> (width: Int, height: Int, orientation: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let raw = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [String: Any],
              let width = raw[kCGImagePropertyPixelWidth as String] as? Int,
              let height = raw[kCGImagePropertyPixelHeight as String] as? Int else { return nil }
        let orientation = raw[kCGImagePropertyOrientation as String] as? Int ?? 1
        return (width, height, orientation)
    }

    private static func originalTime(_ url: URL) -> (date: String, subsec: String?, offset: String?)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let raw = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [String: Any],
              let exif = raw[kCGImagePropertyExifDictionary as String] as? [String: Any],
              let date = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String else { return nil }
        return (date, exif[kCGImagePropertyExifSubsecTimeOriginal as String] as? String,
                exif[kCGImagePropertyExifOffsetTimeOriginal as String] as? String)
    }

    static func samplePixel(_ image: CGImage, x: Int, y: Int) -> (Int, Int, Int)? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = context.data else { return nil }
        context.draw(image, in: CGRect(x: -CGFloat(x), y: -CGFloat(image.height - 1 - y),
                                        width: CGFloat(image.width), height: CGFloat(image.height)))
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        return (Int(bytes[0]), Int(bytes[1]), Int(bytes[2]))
    }

    private static func nestedJpegCount(_ url: URL) throws -> Int {
        let data = try readFile(url)
        let bytes = [UInt8](data)
        var cursor = 2
        var count = 0
        while cursor + 4 <= bytes.count {
            guard bytes[cursor] == 0xFF else { break }
            let marker = bytes[cursor + 1]
            let length = Int(bytes[cursor + 2]) << 8 | Int(bytes[cursor + 3])
            guard length >= 2, cursor + 2 + length <= bytes.count else { break }
            if marker >= 0xE0 && marker <= 0xEF {
                var index = cursor + 4
                while index + 1 < cursor + 2 + length {
                    if bytes[index] == 0xFF && bytes[index + 1] == 0xD8 { count += 1 }
                    index += 1
                }
            }
            if marker == 0xDA || marker == 0xD9 { break }
            cursor += 2 + length
        }
        return count
    }

    private struct tiffEntry {
        let tag: Int
        let type: Int
        let count: Int
        let valueOffset: Int
    }

    private struct tiffDirectory {
        let bytes: [UInt8]
        let base: Int
        let littleEndian: Bool

        var ifd0: Int? { u32(4) }

        func u16(_ offset: Int) -> Int? {
            let index = base + offset
            guard index >= base, index + 2 <= bytes.count else { return nil }
            return littleEndian ? Int(bytes[index]) | Int(bytes[index + 1]) << 8 : Int(bytes[index]) << 8 | Int(bytes[index + 1])
        }

        func u32(_ offset: Int) -> Int? {
            let index = base + offset
            guard index >= base, index + 4 <= bytes.count else { return nil }
            return littleEndian
                ? Int(bytes[index]) | Int(bytes[index + 1]) << 8 | Int(bytes[index + 2]) << 16 | Int(bytes[index + 3]) << 24
                : Int(bytes[index]) << 24 | Int(bytes[index + 1]) << 16 | Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
        }

        func entries(_ ifdOffset: Int) -> [tiffEntry] {
            guard let count = u16(ifdOffset) else { return [] }
            var result: [tiffEntry] = []
            for index in 0..<count {
                let entry = ifdOffset + 2 + index * 12
                guard let tag = u16(entry), let type = u16(entry + 2), let itemCount = u32(entry + 4), let value = u32(entry + 8) else { break }
                result.append(tiffEntry(tag: tag, type: type, count: itemCount, valueOffset: value))
            }
            return result
        }
    }

    private static func makeRawDirectory(_ bytes: [UInt8]) throws -> tiffDirectory {
        let directory = try makeTiffDirectory(bytes: bytes, base: 0)
        guard let version = directory.u16(2), version == 85 || version == 42, directory.ifd0 != nil else {
            throw failure.setup("RAW 头部版本或首个目录无效")
        }
        return directory
    }

    private static func makeTiffDirectory(bytes: [UInt8], base: Int) throws -> tiffDirectory {
        guard base >= 0, base + 8 <= bytes.count else { throw failure.setup("TIFF 头过短") }
        let littleEndian = bytes[base] == 0x49 && bytes[base + 1] == 0x49
        guard littleEndian || (bytes[base] == 0x4D && bytes[base + 1] == 0x4D) else {
            throw failure.setup("TIFF 标识无效")
        }
        return tiffDirectory(bytes: bytes, base: base, littleEndian: littleEndian)
    }

    private static func embeddedExifBase(_ bytes: [UInt8]) -> Int? {
        var cursor = 2
        while cursor + 4 <= bytes.count {
            guard bytes[cursor] == 0xFF else { return nil }
            let marker = bytes[cursor + 1]
            let length = Int(bytes[cursor + 2]) << 8 | Int(bytes[cursor + 3])
            guard length >= 2 else { return nil }
            if marker == 0xE1, cursor + 10 <= bytes.count,
               bytes[cursor + 4] == 0x45, bytes[cursor + 5] == 0x78, bytes[cursor + 6] == 0x69,
               bytes[cursor + 7] == 0x66, bytes[cursor + 8] == 0x00, bytes[cursor + 9] == 0x00 {
                return cursor + 10
            }
            if marker == 0xDA || marker == 0xD9 { return nil }
            cursor += 2 + length
        }
        return nil
    }

    private static func zeroOccurrences(_ data: inout Data, needle: String) throws -> [Int] {
        let pattern = Data(needle.utf8)
        var offsets: [Int] = []
        var search = data.startIndex
        while let range = data.range(of: pattern, in: search..<data.endIndex) {
            offsets.append(range.lowerBound - data.startIndex)
            search = range.upperBound
        }
        guard !offsets.isEmpty else { throw failure.setup("未找到待置零的时间字符串 \(needle)") }
        for offset in offsets {
            let start = data.startIndex + offset
            data.replaceSubrange(start..<(start + pattern.count), with: Data(repeating: 0, count: pattern.count))
        }
        return offsets
    }

    private static func zeroOriginalTimes(_ data: inout Data) throws -> [Int] {
        let headerLength = min(data.count, 1 << 16)
        let header = [UInt8](data.prefix(headerLength))
        let directory = try makeRawDirectory(header)
        guard let ifd0 = directory.ifd0 else { throw failure.setup("RAW 首个目录无效") }
        let entries = directory.entries(ifd0)
        guard let preview = entries.first(where: { $0.tag == 0x002E }), preview.count > 4 else {
            throw failure.setup("RAW 缺少 0x002E 内嵌预览记录")
        }
        guard let exifIfd = entries.first(where: { $0.tag == 0x8769 })?.valueOffset else {
            throw failure.setup("RAW 缺少 EXIF 目录")
        }
        guard let rawOriginal = directory.entries(exifIfd).first(where: { $0.tag == 0x9003 }), rawOriginal.count > 4 else {
            throw failure.setup("RAW 缺少 DateTimeOriginal")
        }
        let previewStart = preview.valueOffset
        let previewEnd = preview.valueOffset + preview.count
        guard previewStart >= 0, previewEnd <= data.count else { throw failure.setup("内嵌预览区间越界") }
        let previewBytes = [UInt8](data.subdata(in: data.startIndex + previewStart..<(data.startIndex + previewEnd)))
        guard let embeddedBase = embeddedExifBase(previewBytes) else { throw failure.setup("内嵌预览缺少 EXIF") }
        let embedded = try makeTiffDirectory(bytes: previewBytes, base: embeddedBase)
        guard let embeddedIfd0 = embedded.ifd0 else { throw failure.setup("内嵌预览 EXIF 目录无效") }
        guard let embeddedExif = embedded.entries(embeddedIfd0).first(where: { $0.tag == 0x8769 })?.valueOffset else {
            throw failure.setup("内嵌预览缺少 EXIF 子目录")
        }
        guard let embeddedOriginal = embedded.entries(embeddedExif).first(where: { $0.tag == 0x9003 }), embeddedOriginal.count > 4 else {
            throw failure.setup("内嵌预览缺少 DateTimeOriginal")
        }
        let offsets = [rawOriginal.valueOffset, preview.valueOffset + embeddedBase + embeddedOriginal.valueOffset]
        for offset in offsets {
            let start = data.startIndex + offset
            guard start + 19 <= data.endIndex else { throw failure.setup("偏移 \(offset) 越界") }
            let text = String(decoding: data[start..<(start + 19)], as: UTF8.self)
            guard isExifDate(text) else { throw failure.setup("偏移 \(offset) 处不是 EXIF 日期字符串：\(text)") }
            data.replaceSubrange(start..<(start + 19), with: Data(repeating: 0, count: 19))
        }
        return offsets
    }

    private static func isExifDate(_ text: String) -> Bool {
        let characters = Array(text)
        guard characters.count == 19 else { return false }
        let digits: Set<Int> = [0, 1, 2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 17, 18]
        for index in digits where !characters[index].isNumber { return false }
        return characters[4] == ":" && characters[7] == ":" && characters[10] == " " && characters[13] == ":" && characters[16] == ":"
    }

    private final class resultBox<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Int: Value] = [:]

        func set(_ value: Value, at index: Int) {
            lock.lock()
            storage[index] = value
            lock.unlock()
        }

        func value(at index: Int) -> Value? {
            lock.lock()
            defer { lock.unlock() }
            return storage[index]
        }
    }

    private final class errorBox: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [String] = []

        func append(_ message: String) {
            lock.lock()
            messages.append(message)
            lock.unlock()
        }

        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return messages
        }
    }

    private static func mapConcurrently<T: Sendable, R: Sendable>(
        _ items: [T], workers: Int, _ transform: @escaping @Sendable (Int, T) throws -> R
    ) throws -> [R] {
        guard items.count > 1, workers > 1 else {
            return try items.enumerated().map { try transform($0.offset, $0.element) }
        }
        let slots = min(workers, items.count)
        let chunks: [[(Int, T)]] = (0..<slots).map { slot in
            items.enumerated().filter { $0.offset % slots == slot }.map { ($0.offset, $0.element) }
        }
        let results = resultBox<R>()
        let errors = errorBox()
        DispatchQueue.concurrentPerform(iterations: slots) { slot in
            for (index, item) in chunks[slot] {
                do {
                    results.set(try transform(index, item), at: index)
                } catch {
                    errors.append("第 \(index + 1) 项：\(error.localizedDescription)")
                }
            }
        }
        if let first = errors.all.first { throw failure.setup("生成失败：\(first)") }
        return try items.indices.map { index in
            guard let value = results.value(at: index) else { throw failure.setup("生成结果缺失：第 \(index + 1) 项") }
            return value
        }
    }

    private static func writeReport(_ report: report, to url: URL, output: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(report)
        try ensureWritable(url, output: output)
        try writeNewFile(url, data: data)
    }
}
