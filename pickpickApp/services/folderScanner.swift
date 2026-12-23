// version: 1.0
// author: wilbur
// decription: 目录扫描、配对、自然序与候选清单复核

import Foundation

enum folderScanner {
    private struct scannedSource {
        let url: URL
        let relativeName: String
        let kind: fileKind
        let version: fileVersion

        var file: sourceFile {
            sourceFile(url: url, relativeName: relativeName, kind: kind, version: version,
                       contentVersion: version.fingerprint, pixelWidth: 0, pixelHeight: 0, exifOrientation: 0)
        }
    }

    private final class scanState {
        var sources: [scannedSource] = []
        var warnings: [scanWarning] = []
        var read = 0
        var restart = false
        var failure: Error?
    }

    private static let kinds: [String: fileKind] = [
        "jpg": .jpeg, "jpeg": .jpeg,
        "png": .other, "webp": .other, "avif": .other, "heic": .other, "heif": .other,
        "cr2": .raw, "rw2": .raw
    ]
    private static let batchSize = 64
    private static let maxEnumeratorRestarts = 8

    static func scan(directory: URL, importId: UUID, onProgress: @escaping fileProgress) async throws -> libraryManifest {
        try taskBoundary.check()
        let root = try inspectRoot(directory)
        let rootURL = URL(fileURLWithPath: root.path, isDirectory: true)
        let state = scanState()
        var restarts = 0
        while true {
            try taskBoundary.check()
            state.sources.removeAll()
            state.warnings.removeAll()
            state.read = 0
            state.restart = false
            state.failure = nil
            try enumerate(rootURL, state: state, onProgress: onProgress)
            if state.restart {
                restarts += 1
                if restarts > maxEnumeratorRestarts {
                    throw libraryFailure(code: .unreadable, message: "目录枚举反复被中断：\(root.path)", inputChanges: [])
                }
                continue
            }
            if let failure = state.failure { throw failure }
            break
        }
        try taskBoundary.check()
        try verifyRoot(root)
        let libraryId = stableIdentity.id([root.path])
        var warnings = state.warnings
        let photos = try pair(state.sources, libraryId: libraryId, warnings: &warnings)
        try taskBoundary.check()
        try verifyRoot(root)
        return libraryManifest(libraryId: libraryId,
                               name: rootURL.lastPathComponent,
                               root: root,
                               sampleId: nil,
                               timeZone: .current,
                               photos: photos,
                               warnings: sorted(warnings))
    }

    static func verify(manifest: libraryManifest, revision: UUID?, operationId: UUID,
                       onProgress: @escaping fileProgress) async throws {
        guard let root = manifest.root else { return }
        var changes: [inputChange] = []
        var reasons: [String] = []
        var changed = false
        func record(_ scope: inputScope, _ reason: String) {
            changed = true
            if scope == .root {
                reasons.removeAll()
                changes.removeAll()
            }
            reasons.append(reason)
            guard let revision else { return }
            changes.append(inputChange(libraryId: manifest.libraryId, manifestRevision: revision, root: root, scope: scope))
        }
        let total = manifest.photos.reduce(0) { $0 + $1.files.count }
        var done = 0
        #if appFlowCheck
        let start = DispatchTime.now().uptimeNanoseconds
        defer {
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            let line = "swiftVerification request=\(operationId) revision=\(revision?.uuidString ?? "candidate") sources=\(done) total=\(total) ns=\(elapsed)\n"
            FileHandle.standardError.write(Data(line.utf8))
        }
        #endif

        try taskBoundary.check()
        do {
            try verifiedFile.verifyRoot(root)
        } catch let error as verifiedFileError {
            switch error {
            case .changed:
                record(.root, error.reason)
            case .resources, .unreadable:
                throw error.failure(changes)
            }
        }

        if !changed {
            for photo in manifest.photos {
                try taskBoundary.check(changes: changes)
                for file in photo.files {
                    try taskBoundary.check(changes: changes)
                    do {
                        let handle = try verifiedFile.open(file)
                        handle.close()
                    } catch let error as verifiedFileError {
                        switch error {
                        case .changed:
                            record(.source(photoId: photo.id, relativeName: file.relativeName, contentVersion: file.contentVersion),
                                   "\(file.relativeName) \(error.reason)")
                        case .resources, .unreadable:
                            throw error.failure(changes)
                        }
                    }
                    done += 1
                    onProgress(done, total)
                }
            }
            try taskBoundary.check(changes: changes)
            do {
                try verifiedFile.verifyRoot(root)
            } catch let error as verifiedFileError {
                switch error {
                case .changed:
                    record(.root, error.reason)
                case .resources, .unreadable:
                    throw error.failure(changes)
                }
            }
        }

        if changed {
            let prefix = revision == nil ? "候选复核未通过" : "输入已变化"
            let detail = reasons.count > 1 ? "\(reasons[0]) 等 \(reasons.count) 处" : (reasons.first ?? "")
            throw libraryFailure(code: .changed, message: "\(prefix)：\(detail)", inputChanges: changes)
        }
        if total == 0 { onProgress(0, 0) }
    }

    private static func inspectRoot(_ directory: URL) throws -> rootIdentity {
        do {
            return try verifiedFile.inspectRoot(directory)
        } catch let error as verifiedFileError {
            if case .changed(let reason, _, _, _) = error, reason == .type {
                throw libraryFailure(code: .invalid, message: "所选位置不是文件夹：\(directory.path)", inputChanges: [])
            }
            throw error.failure()
        }
    }

    private static func verifyRoot(_ root: rootIdentity) throws {
        do {
            try verifiedFile.verifyRoot(root)
        } catch let error as verifiedFileError {
            throw error.failure()
        }
    }

    private static func enumerate(_ root: URL, state: scanState, onProgress: fileProgress) throws {
        let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [],
            options: [.skipsSubdirectoryDescendants, .skipsPackageDescendants, .skipsHiddenFiles],
            errorHandler: { url, error in
                let code = posixCode(error)
                if code == EINTR {
                    state.restart = true
                    return false
                }
                let failure = verifiedFileError.classified(stage: "枚举", path: url.path, code: code)
                switch failure {
                case .changed:
                    if url.path == root.path {
                        state.failure = failure.failure()
                        return false
                    }
                    state.warnings.append(scanWarning(name: url.lastPathComponent, reason: failure.reason))
                    return true
                case .resources, .unreadable:
                    state.failure = failure.failure()
                    return false
                }
            })
        guard let enumerator else {
            do {
                _ = try verifiedFile.inspectRoot(root)
            } catch let error as verifiedFileError {
                throw error.failure()
            }
            throw libraryFailure(code: .unreadable, message: "无法建立目录枚举器：\(root.path)", inputChanges: [])
        }
        while true {
            try taskBoundary.check()
            guard let object = enumerator.nextObject() else { break }
            try taskBoundary.check()
            if state.restart || state.failure != nil { break }
            guard let url = object as? URL else { continue }
            state.read += 1
            guard let kind = kinds[url.pathExtension.lowercased()] else {
                onProgress(state.read, nil)
                continue
            }
            let name = url.lastPathComponent
            do {
                let version = try verifiedFile.inspect(url, relativeName: name)
                state.sources.append(scannedSource(url: url, relativeName: name, kind: kind, version: version))
            } catch let error as verifiedFileError {
                switch error {
                case .changed:
                    state.warnings.append(scanWarning(name: name, reason: error.reason))
                case .resources, .unreadable:
                    throw error.failure()
                }
            }
            onProgress(state.read, nil)
        }
    }

    private static func pair(_ sources: [scannedSource], libraryId: String,
                             warnings: inout [scanWarning]) throws -> [photoAsset] {
        var groups: [String: [scannedSource]] = [:]
        var scanned = 0
        for source in sources {
            scanned += 1
            if scanned % batchSize == 0 { try taskBoundary.check() }
            groups[source.url.deletingPathExtension().lastPathComponent, default: []].append(source)
        }
        var photos: [photoAsset] = []
        photos.reserveCapacity(groups.count)
        var processed = 0
        for (stem, files) in groups {
            processed += 1
            if processed % batchSize == 0 { try taskBoundary.check() }
            let jpegs = files.filter { $0.kind == .jpeg }
            let raws = files.filter { $0.kind == .raw }
            let others = files.filter { $0.kind == .other }
            if jpegs.count == 1, raws.count == 1 {
                photos.append(makePhoto([jpegs[0], raws[0]], displayName: jpegs[0].relativeName, libraryId: libraryId))
                for other in others {
                    photos.append(makePhoto([other], displayName: other.relativeName, libraryId: libraryId))
                }
                continue
            }
            if jpegs.count > 1 || raws.count > 1 {
                let names = files.map(\.relativeName)
                    .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
                    .joined(separator: "、")
                warnings.append(scanWarning(name: stem,
                                            reason: "同一文件名有 \(jpegs.count) 张 JPG/JPEG 和 \(raws.count) 张 RAW，无法配对，各自独立成片（\(names)）"))
            }
            for file in files {
                photos.append(makePhoto([file], displayName: file.relativeName, libraryId: libraryId))
            }
        }
        return photos.sorted { left, right in
            let order = naturalOrder(left.displayName, right.displayName)
            if order != .orderedSame { return order == .orderedAscending }
            return left.id.utf8.lexicographicallyPrecedes(right.id.utf8)
        }
    }

    private static func makePhoto(_ files: [scannedSource], displayName: String, libraryId: String) -> photoAsset {
        let sorted = files.sorted { $0.url.path.utf8.lexicographicallyPrecedes($1.url.path.utf8) }
        let id = stableIdentity.photo(libraryId: libraryId, names: sorted.map(\.relativeName))
        return photoAsset(id: id, libraryId: libraryId, displayName: displayName,
                          files: sorted.map(\.file), captured: .missing, sample: nil)
    }

    private static func sorted(_ warnings: [scanWarning]) -> [scanWarning] {
        warnings.sorted { left, right in
            if left.name != right.name { return left.name.utf8.lexicographicallyPrecedes(right.name.utf8) }
            return left.reason.utf8.lexicographicallyPrecedes(right.reason.utf8)
        }
    }

    private static func posixCode(_ error: Error) -> Int32 {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain { return Int32(truncatingIfNeeded: nsError.code) }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return Int32(truncatingIfNeeded: underlying.code)
        }
        return 0
    }

    private static func naturalOrder(_ left: String, _ right: String) -> ComparisonResult {
        let first = Array(left.utf8)
        let second = Array(right.utf8)
        var i = 0
        var j = 0
        while i < first.count, j < second.count {
            if isDigit(first[i]), isDigit(second[j]) {
                var iEnd = i
                while iEnd < first.count, isDigit(first[iEnd]) { iEnd += 1 }
                var jEnd = j
                while jEnd < second.count, isDigit(second[jEnd]) { jEnd += 1 }
                var iStart = i
                while iStart < iEnd - 1, first[iStart] == 0x30 { iStart += 1 }
                var jStart = j
                while jStart < jEnd - 1, second[jStart] == 0x30 { jStart += 1 }
                let iLength = iEnd - iStart
                let jLength = jEnd - jStart
                if iLength != jLength { return iLength < jLength ? .orderedAscending : .orderedDescending }
                for offset in 0..<iLength where first[iStart + offset] != second[jStart + offset] {
                    return first[iStart + offset] < second[jStart + offset] ? .orderedAscending : .orderedDescending
                }
                i = iEnd
                j = jEnd
            } else {
                let a = folded(first[i])
                let b = folded(second[j])
                if a != b { return a < b ? .orderedAscending : .orderedDescending }
                i += 1
                j += 1
            }
        }
        if i < first.count { return .orderedDescending }
        if j < second.count { return .orderedAscending }
        return .orderedSame
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        byte >= 0x30 && byte <= 0x39
    }

    private static func folded(_ byte: UInt8) -> UInt8 {
        byte >= 0x41 && byte <= 0x5A ? byte + 0x20 : byte
    }
}
