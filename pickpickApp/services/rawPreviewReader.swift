// version: 1.0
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

enum rawPreviewReader {
    private static let headerLength = 16
    private static let maxEntries = 4096
    private static let maxDirectories = 8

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

    private struct directoryEntry {
        let tag: UInt16
        let type: UInt16
        let count: UInt64
        let value: UInt64
    }

    private struct directoryContent {
        let entries: [directoryEntry]
        let nextDirectory: UInt64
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
