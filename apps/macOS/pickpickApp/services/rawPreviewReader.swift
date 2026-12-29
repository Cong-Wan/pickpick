// version: 1.1
// author: wilbur
// decription: RW2 与 CR2 容器内嵌 JPEG 预览的只读定位与读取

import Foundation

enum rawContainerKind: String, Sendable { case rw2, cr2 }

struct rawPreviewSegment: Equatable, Sendable {
    let container: rawContainerKind
    let entryTag: UInt16
    let entryType: UInt16
    let offset: UInt64
    let length: UInt64
    let containerOrientation: Int
}

enum rawMetadataProbe: Sendable {
    case ready(prefix: Data, pixelWidth: Int, pixelHeight: Int, orientation: Int, bytesRead: Int)
    case fallback(reason: String, bytesRead: Int)
}

enum rawPreviewReader {
    private static let headerLength = 16
    private static let maxEntries = 4096
    private static let maxDirectories = 8
    private static let maxMetadataPrefix = 1 << 20
    private static let maxModelLength: UInt64 = 64

    static func locate(in handle: verifiedFile) throws -> rawPreviewSegment? {
        let fileSize = handle.byteSize
        guard fileSize >= 8 else { return nil }
        let header = try handle.read(offset: 0, length: headerLength)
        guard header.count == headerLength else { return nil }
        let head = [UInt8](header)
        let little: Bool
        if head[0] == 0x49, head[1] == 0x49 {
            little = true
        } else if head[0] == 0x4D, head[1] == 0x4D {
            little = false
        } else {
            return nil
        }
        let magic = u16(head, 2, little)
        let firstDirectory = UInt64(u32(head, 4, little))
        if magic == 0x0055 {
            return try rw2Segment(handle: handle, fileSize: fileSize, directory: firstDirectory, little: little)
        }
        if magic == 42 {
            guard head[8] == 0x43, head[9] == 0x52, head[10] == 0x02 else { return nil }
            return try cr2Segment(handle: handle, fileSize: fileSize, firstDirectory: firstDirectory, little: little)
        }
        return nil
    }

    static func read(_ segment: rawPreviewSegment, from handle: verifiedFile) throws -> Data? {
        guard segment.length > 0, segment.length <= UInt64(Int.max) else { return nil }
        let data = try handle.read(offset: segment.offset, length: Int(segment.length))
        guard UInt64(data.count) == segment.length else { return nil }
        guard data.count >= 4 else { return nil }
        let start = [UInt8](data.prefix(2))
        let end = [UInt8](data.suffix(2))
        guard start[0] == 0xFF, start[1] == 0xD8, end[0] == 0xFF, end[1] == 0xD9 else { return nil }
        return data
    }

    private static func rw2Segment(handle: verifiedFile, fileSize: UInt64, directory: UInt64,
                                   little: Bool) throws -> rawPreviewSegment? {
        guard let entries = try directoryEntries(handle: handle, fileSize: fileSize, directory: directory,
                                                 little: little, needNext: false) else { return nil }
        var found: (tag: UInt16, type: UInt16, offset: UInt64, length: UInt64)?
        var orientation = 0
        for entry in entries.entries {
            switch entry.tag {
            case 0x002E:
                guard entry.type == 7, entry.count > 4 else { continue }
                found = (entry.tag, entry.type, entry.value, entry.count)
            case 0x0112:
                if entry.type == 3, entry.count == 1, (1...8).contains(Int(entry.value)) {
                    orientation = Int(entry.value)
                }
            default:
                break
            }
        }
        guard let found else { return nil }
        guard isInside(found.offset, found.length, fileSize: fileSize) else { return nil }
        return rawPreviewSegment(container: .rw2, entryTag: found.tag, entryType: found.type,
                                 offset: found.offset, length: found.length, containerOrientation: orientation)
    }

    private static func cr2Segment(handle: verifiedFile, fileSize: UInt64, firstDirectory: UInt64,
                                   little: Bool) throws -> rawPreviewSegment? {
        var visited = Set<UInt64>()
        var cursor = firstDirectory
        var best: rawPreviewSegment?
        var depth = 0
        while cursor != 0, depth < maxDirectories {
            guard cursor >= 8, !visited.contains(cursor) else { break }
            visited.insert(cursor)
            depth += 1
            guard let entries = try directoryEntries(handle: handle, fileSize: fileSize, directory: cursor,
                                                     little: little, needNext: true) else { break }
            var compression = 0
            var interchangeOffset: UInt64?
            var interchangeLength: UInt64?
            var interchangeType: UInt16 = 4
            var stripOffset: UInt64?
            var stripLength: UInt64?
            var stripType: UInt16 = 4
            var orientation = 0
            for entry in entries.entries {
                switch entry.tag {
                case 0x0103:
                    if entry.type == 3, entry.count == 1 { compression = Int(entry.value) }
                case 0x0111:
                    if entry.count == 1, entry.type == 3 || entry.type == 4 {
                        stripOffset = entry.value
                        stripType = entry.type
                    }
                case 0x0117:
                    if entry.count == 1, entry.type == 3 || entry.type == 4 { stripLength = entry.value }
                case 0x0112:
                    if entry.type == 3, entry.count == 1, (1...8).contains(Int(entry.value)) {
                        orientation = Int(entry.value)
                    }
                case 0x0201:
                    if entry.type == 4, entry.count == 1 {
                        interchangeOffset = entry.value
                        interchangeType = entry.type
                    }
                case 0x0202:
                    if entry.type == 4, entry.count == 1 { interchangeLength = entry.value }
                default:
                    break
                }
            }
            var candidates: [rawPreviewSegment] = []
            if let offset = interchangeOffset, let length = interchangeLength,
               isInside(offset, length, fileSize: fileSize) {
                candidates.append(rawPreviewSegment(container: .cr2, entryTag: 0x0201, entryType: interchangeType,
                                                    offset: offset, length: length, containerOrientation: orientation))
            }
            if compression == 6 || compression == 7, let offset = stripOffset, let length = stripLength,
               isInside(offset, length, fileSize: fileSize) {
                candidates.append(rawPreviewSegment(container: .cr2, entryTag: 0x0111, entryType: stripType,
                                                    offset: offset, length: length, containerOrientation: orientation))
            }
            for candidate in candidates where candidate.length > (best?.length ?? 0) {
                best = candidate
            }
            cursor = entries.nextDirectory
        }
        return best
    }


    static func prepareMetadataPrefix(in handle: verifiedFile) throws -> rawMetadataProbe {
        let fileSize = handle.byteSize
        var bytesRead = 0
        guard fileSize >= 8 else { return .fallback(reason: "rw2_truncated", bytesRead: bytesRead) }
        try taskBoundary.check()
        let header = try handle.read(offset: 0, length: headerLength)
        bytesRead += header.count
        try taskBoundary.check()
        guard header.count == headerLength else { return .fallback(reason: "rw2_header", bytesRead: bytesRead) }
        let head = [UInt8](header)
        let little: Bool
        if head[0] == 0x49, head[1] == 0x49 {
            little = true
        } else if head[0] == 0x4D, head[1] == 0x4D {
            little = false
        } else {
            return .fallback(reason: "rw2_header", bytesRead: bytesRead)
        }
        guard u16(head, 2, little) == 0x0055 else { return .fallback(reason: "rw2_magic", bytesRead: bytesRead) }
        let firstDirectory = UInt64(u32(head, 4, little))
        guard let raw = try rawDirectoryEntries(handle: handle, fileSize: fileSize, directory: firstDirectory,
                                                little: little, needNext: true) else {
            return .fallback(reason: "rw2_directory", bytesRead: bytesRead)
        }
        bytesRead += raw.bytesRead
        guard raw.nextDirectory == 0 else { return .fallback(reason: "rw2_directory_chain", bytesRead: bytesRead) }
        guard !raw.entries.isEmpty else { return .fallback(reason: "rw2_directory", bytesRead: bytesRead) }
        var seen = Set<UInt16>()
        var byTag: [UInt16: rawDirectoryEntry] = [:]
        byTag.reserveCapacity(raw.entries.count)
        for entry in raw.entries {
            guard seen.insert(entry.tag).inserted else {
                return .fallback(reason: "rw2_duplicate_tag", bytesRead: bytesRead)
            }
            byTag[entry.tag] = entry
        }
        func requireScalar(_ tag: UInt16, type: UInt16, count: UInt64) -> UInt64? {
            guard let entry = byTag[tag], entry.type == type, entry.count == count else { return nil }
            return entry.scalarValue
        }
        func readASCII(_ tag: UInt16) throws -> String? {
            guard let entry = byTag[tag], entry.type == 2, entry.count > 4, entry.count <= maxModelLength else {
                return nil
            }
            let offset = UInt64(entry.rawValue)
            let count = Int(entry.count)
            guard offset <= fileSize, UInt64(count) <= fileSize - offset else { return nil }
            try taskBoundary.check()
            let data = try handle.read(offset: offset, length: count)
            bytesRead += data.count
            try taskBoundary.check()
            guard data.count == count else { return nil }
            let bytes = [UInt8](data)
            let value = bytes.prefix { $0 != 0 }
            guard !value.isEmpty, value.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else { return nil }
            return String(decoding: value, as: UTF8.self)
        }
        guard let make = try readASCII(0x010F), let model = try readASCII(0x0110) else {
            return .fallback(reason: "rw2_model", bytesRead: bytesRead)
        }
        guard make == "Panasonic", model == "DC-S5M2" else {
            return .fallback(reason: "rw2_model_mismatch", bytesRead: bytesRead)
        }
        guard let preview = byTag[0x002E], preview.type == 7, preview.count > 4 else {
            return .fallback(reason: "rw2_preview", bytesRead: bytesRead)
        }
        let previewOffset = UInt64(preview.rawValue)
        let previewLength = preview.count
        guard isInside(previewOffset, previewLength, fileSize: fileSize) else {
            return .fallback(reason: "rw2_preview_bounds", bytesRead: bytesRead)
        }
        let previewEnd = previewOffset + previewLength
        guard previewEnd <= UInt64(maxMetadataPrefix), previewEnd <= UInt64(Int.max) else {
            return .fallback(reason: "rw2_preview_limit", bytesRead: bytesRead)
        }
        guard let orientationValue = requireScalar(0x0112, type: 3, count: 1),
              (1...8).contains(Int(orientationValue)) else {
            return .fallback(reason: "rw2_orientation", bytesRead: bytesRead)
        }
        guard let sensorWidth = requireScalar(0x0002, type: 3, count: 1), sensorWidth > 0,
              let sensorHeight = requireScalar(0x0003, type: 3, count: 1), sensorHeight > 0,
              let top = requireScalar(0x0004, type: 3, count: 1),
              let left = requireScalar(0x0005, type: 3, count: 1),
              let bottom = requireScalar(0x0006, type: 3, count: 1),
              let right = requireScalar(0x0007, type: 3, count: 1) else {
            return .fallback(reason: "rw2_active_area", bytesRead: bytesRead)
        }
        guard left < right, top < bottom, right <= sensorWidth, bottom <= sensorHeight,
              right - left <= UInt64(Int.max), bottom - top <= UInt64(Int.max) else {
            return .fallback(reason: "rw2_active_area", bytesRead: bytesRead)
        }
        guard let exifPointer = byTag[0x8769], exifPointer.type == 4, exifPointer.count == 1 else {
            return .fallback(reason: "rw2_directory", bytesRead: bytesRead)
        }
        let exifOffset = UInt64(exifPointer.rawValue)
        guard exifOffset >= 8, exifOffset <= previewEnd, previewEnd - exifOffset >= 2 else {
            return .fallback(reason: "rw2_directory", bytesRead: bytesRead)
        }
        let prefixLength = Int(previewEnd)
        try taskBoundary.check()
        let prefix = try handle.read(offset: 0, length: prefixLength)
        bytesRead += prefix.count
        try taskBoundary.check()
        guard UInt64(prefix.count) == previewEnd else {
            return .fallback(reason: "rw2_prefix_short", bytesRead: bytesRead)
        }
        let start = Int(previewOffset)
        let last = Int(previewEnd) - 1
        let markers = prefix.withUnsafeBytes { raw -> Bool in
            guard raw.count == prefixLength, start + 1 < last else { return false }
            return raw.load(fromByteOffset: start, as: UInt8.self) == 0xFF
                && raw.load(fromByteOffset: start + 1, as: UInt8.self) == 0xD8
                && raw.load(fromByteOffset: last - 1, as: UInt8.self) == 0xFF
                && raw.load(fromByteOffset: last, as: UInt8.self) == 0xD9
        }
        guard markers else { return .fallback(reason: "rw2_preview_markers", bytesRead: bytesRead) }
        return .ready(prefix: prefix, pixelWidth: Int(right - left), pixelHeight: Int(bottom - top),
                      orientation: Int(orientationValue), bytesRead: bytesRead)
    }

    private struct directoryEntry {
        let tag: UInt16
        let type: UInt16
        let count: UInt64
        let value: UInt64
    }

    private struct rawDirectoryEntry {
        let tag: UInt16
        let type: UInt16
        let count: UInt64
        let rawValue: UInt32
        let scalarValue: UInt64?
    }

    private struct rawDirectoryContent {
        let entries: [rawDirectoryEntry]
        let nextDirectory: UInt64
        let bytesRead: Int
    }

    private struct directoryContent {
        let entries: [directoryEntry]
        let nextDirectory: UInt64
    }

    private static func rawDirectoryEntries(handle: verifiedFile, fileSize: UInt64, directory: UInt64,
                                           little: Bool, needNext: Bool) throws -> rawDirectoryContent? {
        guard directory >= 8, directory <= fileSize, fileSize - directory >= 2 else { return nil }
        try taskBoundary.check()
        let countData = try handle.read(offset: directory, length: 2)
        try taskBoundary.check()
        guard countData.count == 2 else { return nil }
        let count = Int(u16([UInt8](countData), 0, little))
        guard count > 0, count <= maxEntries else { return nil }
        let bodyLength = count * 12
        let tailLength = needNext ? 4 : 0
        let total = UInt64(bodyLength + tailLength)
        guard fileSize - directory >= 2 + total else { return nil }
        try taskBoundary.check()
        let body = try handle.read(offset: directory + 2, length: bodyLength + tailLength)
        try taskBoundary.check()
        guard body.count == bodyLength + tailLength else { return nil }
        let bytes = [UInt8](body)
        var entries: [rawDirectoryEntry] = []
        entries.reserveCapacity(count)
        for index in 0..<count {
            let base = index * 12
            let type = u16(bytes, base + 2, little)
            entries.append(rawDirectoryEntry(tag: u16(bytes, base, little), type: type,
                                             count: UInt64(u32(bytes, base + 4, little)),
                                             rawValue: u32(bytes, base + 8, little),
                                             scalarValue: scalar(type: type, bytes: bytes, base: base + 8, little: little)))
        }
        let next = needNext ? UInt64(u32(bytes, bodyLength, little)) : 0
        return rawDirectoryContent(entries: entries, nextDirectory: next,
                                   bytesRead: 2 + bodyLength + tailLength)
    }

    private static func directoryEntries(handle: verifiedFile, fileSize: UInt64, directory: UInt64,
                                         little: Bool, needNext: Bool) throws -> directoryContent? {
        guard directory >= 8, directory <= fileSize, fileSize - directory >= 2 else { return nil }
        let countData = try handle.read(offset: directory, length: 2)
        guard countData.count == 2 else { return nil }
        let count = Int(u16([UInt8](countData), 0, little))
        guard count > 0, count <= maxEntries else { return nil }
        let bodyLength = count * 12
        let tailLength = needNext ? 4 : 0
        let total = UInt64(bodyLength + tailLength)
        guard fileSize - directory >= 2 + total else { return nil }
        let body = try handle.read(offset: directory + 2, length: bodyLength + tailLength)
        guard body.count == bodyLength + tailLength else { return nil }
        let bytes = [UInt8](body)
        var entries: [directoryEntry] = []
        entries.reserveCapacity(count)
        for index in 0..<count {
            let base = index * 12
            let type = u16(bytes, base + 2, little)
            guard let value = scalar(type: type, bytes: bytes, base: base + 8, little: little) else { continue }
            entries.append(directoryEntry(tag: u16(bytes, base, little), type: type,
                                          count: UInt64(u32(bytes, base + 4, little)), value: value))
        }
        let next = needNext ? UInt64(u32(bytes, bodyLength, little)) : 0
        return directoryContent(entries: entries, nextDirectory: next)
    }

    private static func scalar(type: UInt16, bytes: [UInt8], base: Int, little: Bool) -> UInt64? {
        switch type {
        case 3: return UInt64(u16(bytes, base, little))
        case 4: return UInt64(u32(bytes, base, little))
        case 7: return UInt64(u32(bytes, base, little))
        default: return nil
        }
    }

    private static func isInside(_ offset: UInt64, _ length: UInt64, fileSize: UInt64) -> Bool {
        offset <= fileSize && length > 0 && length <= fileSize - offset
    }

    private static func u16(_ bytes: [UInt8], _ index: Int, _ little: Bool) -> UInt16 {
        let first = UInt16(bytes[index])
        let second = UInt16(bytes[index + 1])
        return little ? first | (second << 8) : (first << 8) | second
    }

    private static func u32(_ bytes: [UInt8], _ index: Int, _ little: Bool) -> UInt32 {
        let a = UInt32(bytes[index])
        let b = UInt32(bytes[index + 1])
        let c = UInt32(bytes[index + 2])
        let d = UInt32(bytes[index + 3])
        return little ? a | (b << 8) | (c << 16) | (d << 24) : (a << 24) | (b << 16) | (c << 8) | d
    }
}
