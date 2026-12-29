// version: 1.1
// author: wilbur
// decription: 主图属性读取、JPG 与 RW2 受控前缀读取及拍摄时间优先级解析

import Foundation
import ImageIO

enum metadataReader {
    private static let jpegInitialBytes = 64 << 10
    private static let jpegExtendedBytes = 256 << 10

    private struct exifStamp {
        let year: Int
        let month: Int
        let day: Int
        let hour: Int
        let minute: Int
        let second: Int
        let nanosecond: Int
        let offsetMinutes: Int?
    }

    private struct sourceMetadata {
        var pixelWidth = 0
        var pixelHeight = 0
        var orientation = 0
        var original: exifStamp?
        var digitized: exifStamp?
        var tiff: exifStamp?
    }

    private enum readPath: String {
        case jpegFast
        case rw2Fast
        case full
    }

    private struct readResult {
        var metadata = sourceMetadata()
        var path = readPath.full
        var bytesRead = 0
        var prefixBytes = 0
        var fallbackReason: String?
    }

    private enum jpegScanResult {
        case complete(width: Int, height: Int)
        case needsMore
        case invalid(String)
    }

    static func enrich(library: acceptedLibrary, requestId: UUID, importId: UUID? = nil,
                       onProgress: @escaping fileProgress) async throws -> [photoAsset] {
        let manifest = library.manifest
        guard let root = manifest.root else { return manifest.photos }
        try taskBoundary.check()
        var changes: [inputChange] = []
        var reasons: [String] = []
        do {
            try verifiedFile.verifyRoot(root)
        } catch let error as verifiedFileError {
            switch error {
            case .changed:
                throw libraryFailure(code: .changed, message: "输入已变化：\(error.reason)",
                                     inputChanges: [inputChange(libraryId: manifest.libraryId, manifestRevision: library.revision,
                                                                root: root, scope: .root)])
            case .resources, .unreadable:
                throw error.failure()
            }
        }

        let total = manifest.photos.count
        let totalFiles = manifest.photos.reduce(0) { $0 + $1.files.count }
        let importText = importId?.uuidString ?? "-"
        let traceStart = importTrace.now()
        var traceDone = 0
        var traceFiles = 0
        var traceBytes = 0
        var tracePrefixBytes = 0
        var traceFallbacks: [String: Int] = [:]
        var tracePaths: [String: Int] = [:]
        importTrace.log("metadataStart", [("import", importText), ("request", requestId.uuidString),
                                          ("photos", String(total)), ("files", String(totalFiles))])
        defer {
            importTrace.log("metadataEnd", [
                ("import", importText), ("request", requestId.uuidString),
                ("elapsedMs", importTrace.elapsedMs(importTrace.now() &- traceStart)),
                ("photosDone", String(traceDone)), ("photosTotal", String(total)),
                ("files", String(traceFiles)), ("bytes", String(traceBytes)),
                ("prefixBytes", String(tracePrefixBytes)),
                ("fallbacks", importTrace.summary(traceFallbacks)),
                ("paths", importTrace.summary(tracePaths))
            ])
        }

        var results: [photoAsset] = []
        results.reserveCapacity(total)
        var rootChanged = false
        var fileIndex = 0
        for photo in manifest.photos {
            try taskBoundary.check(changes: changes)
            if rootChanged { break }
            var files: [sourceFile] = []
            var metadata: [sourceMetadata] = []
            files.reserveCapacity(photo.files.count)
            for file in photo.files {
                if rootChanged { break }
                try taskBoundary.check(changes: changes)
                fileIndex += 1
                traceFiles += 1
                var read = readResult()
                do {
                    let handle = try verifiedFile.open(file, root: root)
                    do {
                        read = try readMetadata(of: handle, file: file)
                        try taskBoundary.check()
                        try handle.revalidate(root: root)
                        handle.close()
                    } catch {
                        handle.close()
                        throw error
                    }
                } catch is CancellationError {
                    try taskBoundary.check(changes: changes)
                    throw CancellationError()
                } catch let error as verifiedFileError {
                    switch error {
                    case .changed:
                        if error.targets(root) {
                            changes.append(inputChange(libraryId: manifest.libraryId, manifestRevision: library.revision,
                                                       root: root, scope: .root))
                            reasons.append(error.reason)
                            rootChanged = true
                        } else {
                            changes.append(inputChange(libraryId: manifest.libraryId, manifestRevision: library.revision, root: root,
                                                       scope: .source(photoId: photo.id, relativeName: file.relativeName,
                                                                      contentVersion: file.contentVersion)))
                            reasons.append("\(file.relativeName) \(error.reason)")
                        }
                        continue
                    case .resources, .unreadable:
                        throw error.failure(changes)
                    }
                }
                traceBytes += read.bytesRead
                tracePrefixBytes += read.prefixBytes
                tracePaths[read.path.rawValue, default: 0] += 1
                if let reason = read.fallbackReason {
                    traceFallbacks[reason, default: 0] += 1
                    importTrace.log("metadataFallback", [
                        ("import", importText), ("request", requestId.uuidString),
                        ("index", String(fileIndex)), ("kind", file.kind.rawValue), ("reason", reason),
                        ("bytes", String(read.bytesRead)), ("prefixBytes", String(read.prefixBytes))
                    ])
                }
                var enriched = file
                enriched.pixelWidth = read.metadata.pixelWidth
                enriched.pixelHeight = read.metadata.pixelHeight
                enriched.exifOrientation = read.metadata.orientation
                files.append(enriched)
                metadata.append(read.metadata)
            }
            if rootChanged { break }
            let captured = resolveTime(files: files, metadata: metadata, timeZone: manifest.timeZone)
            results.append(photoAsset(id: photo.id, libraryId: photo.libraryId, displayName: photo.displayName,
                                      files: files, captured: captured, sample: photo.sample))
            traceDone = results.count
            onProgress(results.count, total)
            importTrace.log("metadataProgress", [
                ("import", importText), ("request", requestId.uuidString),
                ("done", String(results.count)), ("total", String(total)),
                ("files", String(traceFiles)), ("bytes", String(traceBytes)),
                ("prefixBytes", String(tracePrefixBytes))
            ])
        }

        try taskBoundary.check(changes: changes)
        do {
            try verifiedFile.verifyRoot(root)
        } catch let error as verifiedFileError {
            switch error {
            case .changed:
                if !rootChanged {
                    changes.append(inputChange(libraryId: manifest.libraryId, manifestRevision: library.revision, root: root, scope: .root))
                    reasons.append(error.reason)
                    rootChanged = true
                }
            case .resources, .unreadable:
                throw error.failure(changes)
            }
        }
        if !changes.isEmpty {
            let detail = reasons.count > 1 ? "\(reasons[0]) 等 \(reasons.count) 处" : (reasons.first ?? "")
            throw libraryFailure(code: .changed, message: "输入已变化：\(detail)", inputChanges: changes)
        }
        if total == 0 { onProgress(0, 0) }
        return results
    }

    private static func readMetadata(of handle: verifiedFile, file: sourceFile) throws -> readResult {
        if file.kind == .jpeg {
            return try readJPEGMetadata(of: handle)
        }
        if file.kind == .raw, file.url.pathExtension.lowercased() == "rw2" {
            return try readRW2Metadata(of: handle)
        }
        return try fullRead(of: handle)
    }

    private static func readJPEGMetadata(of handle: verifiedFile) throws -> readResult {
        var result = readResult()
        let fileSize = handle.byteSize
        let firstLength = Int(min(fileSize, UInt64(jpegInitialBytes)))
        guard firstLength > 0 else {
            var full = try fullRead(of: handle)
            full.fallbackReason = "jpeg_empty"
            return full
        }
        try taskBoundary.check()
        var data = try handle.read(offset: 0, length: firstLength)
        try taskBoundary.check()
        result.bytesRead = data.count
        var scan = scanJPEG(data, fileSize: fileSize)
        if case .needsMore = scan {
            let extendedLength = Int(min(fileSize, UInt64(jpegExtendedBytes)))
            if extendedLength > data.count {
                try taskBoundary.check()
                let extra = try handle.read(offset: UInt64(data.count), length: extendedLength - data.count)
                try taskBoundary.check()
                result.bytesRead += extra.count
                data.append(extra)
                scan = scanJPEG(data, fileSize: fileSize)
            }
        }
        switch scan {
        case .complete(let width, let height):
            if let properties = try incrementalProperties(data) {
                result.prefixBytes = data.count
                if properties.pixelWidth > 0, properties.pixelHeight > 0,
                   properties.pixelWidth == width, properties.pixelHeight == height {
                    result.metadata = properties
                    result.path = .jpegFast
                    return result
                }
                result.fallbackReason = "jpeg_properties_mismatch"
            } else {
                result.prefixBytes = data.count
                result.fallbackReason = "jpeg_properties_missing"
            }
        case .needsMore:
            result.fallbackReason = "jpeg_prefix_limit"
        case .invalid(let reason):
            result.fallbackReason = reason
        }
        let full = try fullRead(of: handle)
        result.metadata = full.metadata
        result.path = .full
        result.bytesRead += full.bytesRead
        return result
    }

    private static func readRW2Metadata(of handle: verifiedFile) throws -> readResult {
        var result = readResult()
        let probe = try rawPreviewReader.prepareMetadataPrefix(in: handle)
        switch probe {
        case .fallback(let reason, let bytes):
            result.bytesRead = bytes
            result.fallbackReason = reason
            let full = try fullRead(of: handle)
            result.metadata = full.metadata
            result.bytesRead += full.bytesRead
            result.path = .full
            return result
        case .ready(let prefix, let width, let height, let orientation, let bytes):
            result.bytesRead = bytes
            result.prefixBytes = prefix.count
            if let properties = try incrementalProperties(prefix) {
                if properties.orientation != orientation {
                    result.fallbackReason = "rw2_orientation_mismatch"
                } else if (properties.pixelWidth > 0 || properties.pixelHeight > 0)
                            && (properties.pixelWidth != width || properties.pixelHeight != height) {
                    result.fallbackReason = "rw2_dimensions_mismatch"
                } else {
                    var metadata = properties
                    metadata.pixelWidth = width
                    metadata.pixelHeight = height
                    metadata.orientation = orientation
                    result.metadata = metadata
                    result.path = .rw2Fast
                    return result
                }
            } else {
                result.fallbackReason = "rw2_properties_missing"
            }
        }
        let full = try fullRead(of: handle)
        result.metadata = full.metadata
        result.bytesRead += full.bytesRead
        result.path = .full
        return result
    }

    private static func fullRead(of handle: verifiedFile) throws -> readResult {
        var result = readResult()
        try taskBoundary.check()
        let data = try handle.readAll()
        try taskBoundary.check()
        result.bytesRead = data.count
        result.path = .full
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
            try taskBoundary.check()
            return result
        }
        result.metadata = properties(from: source) ?? sourceMetadata()
        try taskBoundary.check()
        return result
    }

    private static func scanJPEG(_ data: Data, fileSize: UInt64) -> jpegScanResult {
        let bytes = [UInt8](data)
        let count = bytes.count
        guard count >= 2, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return .invalid("jpeg_signature") }
        var index = 2
        var width = 0
        var height = 0
        var hasSOF = false
        var exifSegments = 0
        while index < count {
            guard bytes[index] == 0xFF else { return .invalid("jpeg_marker") }
            while index < count, bytes[index] == 0xFF { index += 1 }
            if index >= count { return boundary(fileSize: fileSize, prefixCount: count) }
            let marker = bytes[index]
            index += 1
            if marker == 0x00 || marker == 0xD8 { return .invalid("jpeg_marker") }
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { continue }
            if marker == 0xD9 { return .invalid("jpeg_no_sof") }
            guard index + 2 <= count else { return boundary(fileSize: fileSize, prefixCount: count) }
            let length = (Int(bytes[index]) << 8) | Int(bytes[index + 1])
            guard length >= 2 else { return .invalid("jpeg_length") }
            let segmentEnd = index + length
            guard segmentEnd <= count else { return boundary(fileSize: fileSize, prefixCount: count) }
            let payloadStart = index + 2
            if marker == 0xE1, segmentEnd - payloadStart >= 6,
               bytes[payloadStart] == 0x45, bytes[payloadStart + 1] == 0x78,
               bytes[payloadStart + 2] == 0x69, bytes[payloadStart + 3] == 0x66,
               bytes[payloadStart + 4] == 0x00, bytes[payloadStart + 5] == 0x00 {
                exifSegments += 1
                if exifSegments > 1 { return .invalid("jpeg_duplicate_exif") }
                if let reason = validateExif(bytes[(payloadStart + 6)..<segmentEnd]) {
                    return .invalid(reason)
                }
            }
            if isSOF(marker) {
                if hasSOF { return .invalid("jpeg_duplicate_sof") }
                guard segmentEnd - payloadStart >= 6 else { return .invalid("jpeg_sof") }
                let imageHeight = (Int(bytes[payloadStart + 1]) << 8) | Int(bytes[payloadStart + 2])
                let imageWidth = (Int(bytes[payloadStart + 3]) << 8) | Int(bytes[payloadStart + 4])
                guard imageWidth > 0, imageHeight > 0 else { return .invalid("jpeg_dimensions") }
                width = imageWidth
                height = imageHeight
                hasSOF = true
            }
            if marker == 0xDA {
                guard hasSOF else { return .invalid("jpeg_no_sof") }
                return .complete(width: width, height: height)
            }
            index = segmentEnd
        }
        return boundary(fileSize: fileSize, prefixCount: count)
    }

    private static func boundary(fileSize: UInt64, prefixCount: Int) -> jpegScanResult {
        UInt64(prefixCount) < fileSize ? .needsMore : .invalid("jpeg_truncated")
    }

    private static func isSOF(_ marker: UInt8) -> Bool {
        switch marker {
        case 0xC0...0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF: return true
        default: return false
        }
    }

    private static func validateExif(_ payload: ArraySlice<UInt8>) -> String? {
        guard payload.count >= 8 else { return "jpeg_exif_incomplete" }
        let tiff = [UInt8](payload)
        let little: Bool
        if tiff[0] == 0x49, tiff[1] == 0x49 {
            little = true
        } else if tiff[0] == 0x4D, tiff[1] == 0x4D {
            little = false
        } else {
            return "jpeg_exif_header"
        }
        guard littleU16(tiff, 2, little) == 42 else { return "jpeg_exif_header" }
        let first = UInt64(littleU32(tiff, 4, little))
        var pending: [UInt64] = [first]
        var visited = Set<UInt64>()
        var directories = 0
        while !pending.isEmpty {
            let offset = pending.removeFirst()
            guard offset != 0 else { continue }
            guard directories < 8 else { return "jpeg_exif_directory" }
            directories += 1
            guard offset >= 8, offset <= UInt64(tiff.count), tiff.count - Int(offset) >= 2 else {
                return "jpeg_exif_incomplete"
            }
            let directory = Int(offset)
            let entryCount = Int(littleU16(tiff, directory, little))
            guard entryCount <= 4096 else { return "jpeg_exif_directory" }
            let directoryBytes = 2 + entryCount * 12 + 4
            guard tiff.count - directory >= directoryBytes else { return "jpeg_exif_incomplete" }
            guard visited.insert(offset).inserted else { return "jpeg_exif_directory" }
            var tags = Set<UInt16>()
            for index in 0..<entryCount {
                let base = directory + 2 + index * 12
                let tag = littleU16(tiff, base, little)
                let type = littleU16(tiff, base + 2, little)
                let valueCount = UInt64(littleU32(tiff, base + 4, little))
                let value = littleU32(tiff, base + 8, little)
                guard tags.insert(tag).inserted else { return "jpeg_exif_duplicate_tag" }
                guard let typeSize = exifTypeSize(type) else { return "jpeg_exif_type" }
                let (total, overflow) = valueCount.multipliedReportingOverflow(by: UInt64(typeSize))
                guard !overflow else { return "jpeg_exif_incomplete" }
                if total > 4 {
                    let dataOffset = UInt64(value)
                    guard dataOffset <= UInt64(tiff.count), total <= UInt64(tiff.count) - dataOffset else {
                        return "jpeg_exif_incomplete"
                    }
                }
                if (tag == 0x8769 || tag == 0x8825 || tag == 0xA005), type == 4, valueCount == 1, value != 0 {
                    pending.append(UInt64(value))
                }
            }
            let nextBase = directory + 2 + entryCount * 12
            let next = UInt64(littleU32(tiff, nextBase, little))
            if next != 0 { pending.append(next) }
        }
        return nil
    }

    private static func exifTypeSize(_ type: UInt16) -> Int? {
        switch type {
        case 1, 2, 6, 7: return 1
        case 3, 8: return 2
        case 4, 9, 11: return 4
        case 5, 10, 12: return 8
        default: return nil
        }
    }

    private static func littleU16(_ bytes: [UInt8], _ index: Int, _ little: Bool) -> UInt16 {
        let first = UInt16(bytes[index])
        let second = UInt16(bytes[index + 1])
        return little ? first | (second << 8) : (first << 8) | second
    }

    private static func littleU32(_ bytes: [UInt8], _ index: Int, _ little: Bool) -> UInt32 {
        let a = UInt32(bytes[index])
        let b = UInt32(bytes[index + 1])
        let c = UInt32(bytes[index + 2])
        let d = UInt32(bytes[index + 3])
        return little ? a | (b << 8) | (c << 16) | (d << 24) : (a << 24) | (b << 16) | (c << 8) | d
    }

    private static func incrementalProperties(_ data: Data) throws -> sourceMetadata? {
        try taskBoundary.check()
        let source = CGImageSourceCreateIncremental(nil)
        CGImageSourceUpdateData(source, data as CFData, false)
        try taskBoundary.check()
        let value = properties(from: source)
        try taskBoundary.check()
        return value
    }

    private static func properties(from source: CGImageSource) -> sourceMetadata? {
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard index >= 0, index < count else { return nil }
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let copied = CGImageSourceCopyPropertiesAtIndex(source, index, options as CFDictionary),
              let properties = copied as? [CFString: Any] else { return nil }
        return metadata(from: properties)
    }

    private static func metadata(from properties: [CFString: Any]) -> sourceMetadata {
        var result = sourceMetadata()
        result.pixelWidth = positiveInt(properties[kCGImagePropertyPixelWidth])
        result.pixelHeight = positiveInt(properties[kCGImagePropertyPixelHeight])
        result.orientation = orientationValue(properties[kCGImagePropertyOrientation])
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        result.original = stamp(exif[kCGImagePropertyExifDateTimeOriginal],
                                exif[kCGImagePropertyExifSubsecTimeOriginal],
                                exif[kCGImagePropertyExifOffsetTimeOriginal])
        result.digitized = stamp(exif[kCGImagePropertyExifDateTimeDigitized],
                                 exif[kCGImagePropertyExifSubsecTimeDigitized],
                                 exif[kCGImagePropertyExifOffsetTimeDigitized])
        result.tiff = stamp(tiff[kCGImagePropertyTIFFDateTime],
                            exif[kCGImagePropertyExifSubsecTime],
                            exif[kCGImagePropertyExifOffsetTime])
        return result
    }

    private static func resolveTime(files: [sourceFile], metadata: [sourceMetadata], timeZone: TimeZone) -> captureTime {
        let entries = Array(zip(files, metadata))
        let raws = entries.filter { $0.0.kind == .raw }
        let jpegs = entries.filter { $0.0.kind == .jpeg }
        let others = entries.filter { $0.0.kind == .other }
        if let value = raws.compactMap({ $0.1.original }).first { return make(value, .rawCapture) }
        if let value = jpegs.compactMap({ $0.1.original }).first { return make(value, .jpegCapture) }
        if let value = others.compactMap({ $0.1.original }).first { return make(value, .otherMetadata) }
        for group in [raws, jpegs, others] {
            if let value = group.compactMap({ $0.1.digitized }).first { return make(value, .otherMetadata) }
        }
        for group in [raws, jpegs, others] {
            if let value = group.compactMap({ $0.1.tiff }).first { return make(value, .otherMetadata) }
        }
        for group in [jpegs, raws, others] {
            if let modified = group.compactMap({ $0.0.version.modified }).first {
                return fileModified(modified, timeZone: timeZone)
            }
        }
        return .missing
    }

    private static func make(_ stamp: exifStamp, _ source: timeSource) -> captureTime {
        captureTime(source: source, year: stamp.year, month: stamp.month, day: stamp.day,
                    hour: stamp.hour, minute: stamp.minute, second: stamp.second,
                    nanosecond: stamp.nanosecond, utcOffsetMinutes: stamp.offsetMinutes)
    }

    private static func fileModified(_ instant: fileInstant, timeZone: TimeZone) -> captureTime {
        let date = Date(timeIntervalSince1970: TimeInterval(instant.seconds))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return captureTime(source: .fileModified,
                           year: parts.year ?? 0, month: parts.month ?? 0, day: parts.day ?? 0,
                           hour: parts.hour ?? 0, minute: parts.minute ?? 0, second: parts.second ?? 0,
                           nanosecond: instant.nanoseconds,
                           utcOffsetMinutes: timeZone.secondsFromGMT(for: date) / 60)
    }

    private static func stamp(_ date: Any?, _ subsecond: Any?, _ offset: Any?) -> exifStamp? {
        guard let text = date as? String, let parsed = parseExifDate(text) else { return nil }
        return exifStamp(year: parsed.year, month: parsed.month, day: parsed.day,
                         hour: parsed.hour, minute: parsed.minute, second: parsed.second,
                         nanosecond: nanoseconds(subsecond as? String),
                         offsetMinutes: offsetMinutes(offset as? String))
    }

    private static func parseExifDate(_ text: String) -> (year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int)? {
        var bytes = Array(text.utf8)
        while let last = bytes.last, last == 0x20 || last == 0x00 { bytes.removeLast() }
        guard bytes.count == 19 else { return nil }
        let separators: [Int: UInt8] = [4: 0x3A, 7: 0x3A, 10: 0x20, 13: 0x3A, 16: 0x3A]
        var digits: [Int] = []
        digits.reserveCapacity(14)
        for index in 0..<19 {
            let byte = bytes[index]
            if let expected = separators[index] {
                guard byte == expected else { return nil }
            } else {
                guard byte >= 0x30, byte <= 0x39 else { return nil }
                digits.append(Int(byte - 0x30))
            }
        }
        let year = digits[0] * 1000 + digits[1] * 100 + digits[2] * 10 + digits[3]
        let month = digits[4] * 10 + digits[5]
        let day = digits[6] * 10 + digits[7]
        let hour = digits[8] * 10 + digits[9]
        let minute = digits[10] * 10 + digits[11]
        let second = digits[12] * 10 + digits[13]
        guard isValid(year: year, month: month, day: day, hour: hour, minute: minute, second: second) else { return nil }
        return (year, month, day, hour, minute, second)
    }

    private static func isValid(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) -> Bool {
        guard year >= 1, (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second) else { return false }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        guard let date = calendar.date(from: components) else { return false }
        let round = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return round.year == year && round.month == month && round.day == day
            && round.hour == hour && round.minute == minute && round.second == second
    }

    private static func nanoseconds(_ text: String?) -> Int {
        guard let text, !text.isEmpty else { return 0 }
        var value = 0
        var digits = 0
        for byte in text.utf8 {
            guard byte >= 0x30, byte <= 0x39 else { return 0 }
            if digits < 9 {
                value = value * 10 + Int(byte - 0x30)
                digits += 1
            }
        }
        var scale = 1
        for _ in digits..<9 { scale *= 10 }
        return value * scale
    }

    private static func offsetMinutes(_ text: String?) -> Int? {
        guard let text else { return nil }
        let bytes = Array(text.utf8)
        guard bytes.count == 6, bytes[0] == 0x2B || bytes[0] == 0x2D, bytes[3] == 0x3A else { return nil }
        func pair(_ first: Int) -> Int? {
            guard bytes[first] >= 0x30, bytes[first] <= 0x39, bytes[first + 1] >= 0x30, bytes[first + 1] <= 0x39 else { return nil }
            return Int(bytes[first] - 0x30) * 10 + Int(bytes[first + 1] - 0x30)
        }
        guard let hour = pair(1), let minute = pair(4), hour <= 23, minute <= 59 else { return nil }
        let total = hour * 60 + minute
        return bytes[0] == 0x2D ? -total : total
    }

    private static func positiveInt(_ value: Any?) -> Int {
        let parsed: Int
        if let number = value as? NSNumber {
            parsed = number.intValue
        } else if let text = value as? String, let number = Int(text) {
            parsed = number
        } else {
            return 0
        }
        return parsed > 0 ? parsed : 0
    }

    private static func orientationValue(_ value: Any?) -> Int {
        let parsed = positiveInt(value)
        return (1...8).contains(parsed) ? parsed : 0
    }
}
