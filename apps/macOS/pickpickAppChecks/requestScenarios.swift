// version: 1.0
// author: wilbur
// decription: 逐项核对 Swift 清单与原生请求，保留同次分析使用的输入及日内顺序

import Foundation

enum requestScenarios {
    private static func matches(_ time: captureTime, _ value: similarityBridgeCaptureTime) -> Bool {
        let source: similarityBridgeTimeSource
        switch time.source {
        case .rawCapture: source = .rawCapture
        case .jpegCapture: source = .jpegCapture
        case .fileModified: source = .fileModified
        case .otherMetadata: source = .otherMetadata
        case .missing: source = .missing
        }
        return value.source == source && value.year == time.year && value.month == time.month && value.day == time.day
            && value.hour == time.hour && value.minute == time.minute && value.second == time.second
            && value.nanosecond == time.nanosecond && value.hasUtcOffset == (time.utcOffsetMinutes != nil)
            && value.utcOffsetMinutes == (time.utcOffsetMinutes ?? 0)
    }

    private static func matches(_ file: sourceFile, _ value: similarityBridgeSourceFile) -> Bool {
        let version = file.version
        return value.path.utf8.elementsEqual(file.url.path.utf8) && value.relativeName.utf8.elementsEqual(file.relativeName.utf8)
            && value.raw == (file.kind == .raw) && value.device == version.device && value.inode == version.inode
            && value.fileType == version.fileType && value.contentVersion == file.contentVersion && value.byteSize == version.byteSize
            && value.pixelWidth == file.pixelWidth && value.pixelHeight == file.pixelHeight && value.exifOrientation == file.exifOrientation
            && value.hasModified == (version.modified != nil) && value.modifiedSeconds == (version.modified?.seconds ?? 0)
            && value.modifiedNanoseconds == (version.modified?.nanoseconds ?? 0) && value.hasChanged == (version.changed != nil)
            && value.changedSeconds == (version.changed?.seconds ?? 0) && value.changedNanoseconds == (version.changed?.nanoseconds ?? 0)
    }

    static func inspect(_ request: groupingRequest, _ value: similarityBridgeRequest, output: URL?) throws {
        guard let root = request.rootIdentity, value.requestId == request.requestId, value.libraryId == request.libraryId,
              value.manifestRevision == request.manifestRevision, value.rootIdentity.path.utf8.elementsEqual(root.path.utf8),
              value.rootIdentity.device == root.device, value.rootIdentity.inode == root.inode,
              value.configIdentifier == .coreDefault, value.photos.count == request.photos.count else {
            throw libraryFailure(code: .invalid, message: "原生请求标识、根目录或照片总数不符", inputChanges: [])
        }
        var photos: [[String: Any]] = []
        for (photo, item) in zip(request.photos, value.photos) {
            guard item.photoId == photo.id && item.libraryId == photo.libraryId && item.files.count == photo.files.count,
                  matches(photo.captured, item.captured) else {
                throw libraryFailure(code: .invalid, message: "照片标识、配对或拍摄时间不符 \(photo.displayName)", inputChanges: [])
            }
            let expected = photo.files.sorted { $0.url.path.utf8.lexicographicallyPrecedes($1.url.path.utf8) }
            var files: [[String: Any]] = []
            for (file, source) in zip(expected, item.files) {
                guard matches(file, source) else {
                    throw libraryFailure(code: .invalid, message: "原生请求源文件字段不符 \(file.relativeName)", inputChanges: [])
                }
                guard output != nil else { continue }
                files.append(["path": source.path, "relativeName": source.relativeName, "kind": file.kind.rawValue,
                              "byteSize": source.byteSize, "contentVersion": String(source.contentVersion), "device": source.device,
                              "inode": String(source.inode), "fileType": source.fileType, "pixelWidth": source.pixelWidth,
                              "pixelHeight": source.pixelHeight, "exifOrientation": source.exifOrientation,
                              "modified": source.hasModified ? [source.modifiedSeconds, Int64(source.modifiedNanoseconds)] : [],
                              "changed": source.hasChanged ? [source.changedSeconds, Int64(source.changedNanoseconds)] : []])
            }
            guard output != nil else { continue }
            let time = photo.captured
            photos.append(["photoId": item.photoId, "files": files, "timeSource": time.source.rawValue, "dayKey": time.dayKey,
                           "clock": time.clock, "nanosecond": time.nanosecond, "utcOffsetMinutes": time.utcOffsetMinutes as Any])
        }
        guard let output else { return }
        let order: [[String: Any]] = try photoDayPartition.batches(request.photos).map { ["dayKey": $0.dayKey, "ids": $0.photos.map(\.id)] }
        let payload: [String: Any] = ["requestId": value.requestId.uuidString, "libraryId": value.libraryId,
                                      "manifestRevision": value.manifestRevision.uuidString, "root": root.path,
                                      "device": root.device, "inode": String(root.inode), "photos": photos, "order": order]
        do {
            try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
                .write(to: output, options: .withoutOverwriting)
        } catch {
            throw libraryFailure(code: .unreadable, message: "无法保存请求清单 \(error.localizedDescription)", inputChanges: [])
        }
    }

    static func verify(_ library: acceptedLibrary, photos: [photoAsset]) throws {
        guard let root = library.manifest.root else { throw checkError.step("请求缺少真实目录") }
        let request = groupingRequest(requestId: UUID(), libraryId: library.manifest.libraryId,
                                      manifestRevision: library.revision, rootIdentity: root, photos: photos)
        let native = try similarityGroupingProvider.requestForCheck(request, root: root)
        try inspect(request, native, output: nil)
    }
}
