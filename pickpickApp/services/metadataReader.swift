// version: 1.0
// author: wilbur
// decription: 主图属性读取与拍摄时间优先级解析

import Foundation
import ImageIO

enum metadataReader {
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

    static func enrich(library: acceptedLibrary, requestId: UUID, onProgress: @escaping fileProgress) async throws -> [photoAsset] {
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
        var results: [photoAsset] = []
        results.reserveCapacity(total)
        var rootChanged = false
        for photo in manifest.photos {
            try taskBoundary.check(changes: changes)
            if rootChanged { break }
            var files: [sourceFile] = []
            var metadata: [sourceMetadata] = []
            files.reserveCapacity(photo.files.count)
            for file in photo.files {
                if rootChanged { break }
                try taskBoundary.check(changes: changes)
                var read = sourceMetadata()
                do {
                    let handle = try verifiedFile.open(file, root: root)
                    read = properties(of: handle)
                    try handle.revalidate(root: root)
                    handle.close()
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
                var enriched = file
                enriched.pixelWidth = read.pixelWidth
                enriched.pixelHeight = read.pixelHeight
                enriched.exifOrientation = read.orientation
                files.append(enriched)
                metadata.append(read)
            }
            if rootChanged { break }
            let captured = resolveTime(files: files, metadata: metadata, timeZone: manifest.timeZone)
            results.append(photoAsset(id: photo.id, libraryId: photo.libraryId, displayName: photo.displayName,
                                      files: files, captured: captured, sample: photo.sample))
            onProgress(results.count, total)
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

    private static func properties(of handle: verifiedFile) -> sourceMetadata {
        var result = sourceMetadata()
        guard let source = handle.imageSource() else { return result }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return result }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard index >= 0, index < count else { return result }
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let copied = CGImageSourceCopyPropertiesAtIndex(source, index, options as CFDictionary),
              let properties = copied as? [CFString: Any] else { return result }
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
