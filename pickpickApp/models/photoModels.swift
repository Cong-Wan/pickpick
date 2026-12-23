// version: 1.0
// author: wilbur
// decription: 图库清单、文件版本、拍摄时间与稳定标识

import CryptoKit
import Foundation

enum stableIdentity {
    private static func digest(_ fields: [String]) -> SHA256.Digest {
        var hash = SHA256()
        for field in fields {
            let bytes = Data(field.utf8)
            withUnsafeBytes(of: UInt64(bytes.count).bigEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: bytes)
        }
        return hash.finalize()
    }

    static func id(_ fields: [String]) -> String {
        digest(fields).map { String(format: "%02x", $0) }.joined()
    }

    static func version(_ fields: [String]) -> UInt64 {
        digest(fields).prefix(8).reduce(0) { ($0 << 8) | UInt64($1) }
    }

    static func photo(libraryId: String, names: [String]) -> String {
        id([libraryId] + names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) })
    }
}

struct rootIdentity: Hashable, Sendable {
    let path: String
    let device: UInt64
    let inode: UInt64
}

struct fileInstant: Hashable, Sendable {
    let seconds: Int64
    let nanoseconds: Int
}

struct fileVersion: Hashable, Sendable {
    let device: UInt64
    let inode: UInt64
    let fileType: UInt32
    let byteSize: UInt64
    let modified: fileInstant?
    let changed: fileInstant?

    var fingerprint: UInt64 {
        let fields = [String(device), String(inode), String(fileType), String(byteSize)]
        let times = [modified, changed].map { instant in
            instant.map { "\($0.seconds).\($0.nanoseconds)" } ?? "-"
        }
        return stableIdentity.version(fields + times)
    }
}

enum fileKind: String, Sendable { case jpeg, other, raw }

struct sourceFile: Hashable, Sendable {
    let url: URL
    let relativeName: String
    let kind: fileKind
    let version: fileVersion
    let contentVersion: UInt64
    var pixelWidth: Int
    var pixelHeight: Int
    var exifOrientation: Int
}

enum timeSource: String, Sendable {
    case rawCapture, jpegCapture, otherMetadata, fileModified, missing
}

struct captureTime: Hashable, Sendable {
    let source: timeSource
    let year: Int
    let month: Int
    let day: Int
    let hour: Int
    let minute: Int
    let second: Int
    let nanosecond: Int
    let utcOffsetMinutes: Int?

    static let missing = captureTime(source: .missing, year: 0, month: 0, day: 0, hour: 0,
                                     minute: 0, second: 0, nanosecond: 0, utcOffsetMinutes: nil)

    var dayKey: String {
        source == .missing ? "" : String(format: "%04d-%02d-%02d", year, month, day)
    }

    var clock: String {
        source == .missing ? "" : String(format: "%02d:%02d:%02d", hour, minute, second)
    }

    var secondsWithinDay: Int {
        (hour * 60 + minute - (utcOffsetMinutes ?? 0)) * 60 + second
    }
}

struct sampleFrame: Hashable, Sendable {
    let scene: String
    let frame: Int
    let url: URL
}

struct photoAsset: Identifiable, Hashable, Sendable {
    let id: String
    let libraryId: String
    let displayName: String
    var files: [sourceFile]
    var captured: captureTime
    let sample: sampleFrame?

    var isPaired: Bool { files.count == 2 }
}

struct scanWarning: Equatable, Sendable {
    let name: String
    let reason: String
}

struct libraryManifest: Equatable, Sendable {
    let libraryId: String
    let name: String
    let root: rootIdentity?
    let sampleId: String?
    let timeZone: TimeZone
    let photos: [photoAsset]
    let warnings: [scanWarning]

    var directory: URL? { root.map { URL(fileURLWithPath: $0.path, isDirectory: true) } }
    var isSample: Bool { sampleId != nil }
}

struct acceptedLibrary: Equatable, Sendable {
    let manifest: libraryManifest
    let revision: UUID
}

enum inputScope: Hashable, Sendable {
    case root
    case source(photoId: String, relativeName: String, contentVersion: UInt64)
}

struct inputChange: Hashable, Sendable {
    let libraryId: String
    let manifestRevision: UUID
    let root: rootIdentity
    let scope: inputScope
}

struct libraryFailure: LocalizedError, Sendable {
    enum reason: Int, Sendable { case invalid = 2, changed, resources, calculation, unreadable }
    let code: reason
    let message: String
    let inputChanges: [inputChange]
    var errorDescription: String? { message }
}

typealias fileProgress = @Sendable (_ done: Int, _ total: Int?) -> Void
