// version: 1.1
// author: wilbur
// decription: 移入废纸篓的预检、逐文件复核、系统废纸篓调用、放回原处与结果记录

import Darwin
import Foundation

final class trashOperationControl: @unchecked Sendable {
    private let lock = NSLock()
    private var stop = false

    func requestStop() {
        lock.lock()
        stop = true
        lock.unlock()
    }

    var stopRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stop
    }
}

struct trashTargetPhoto: Sendable {
    let photoId: String
    let displayName: String
    let files: [sourceFile]
}

struct trashExecutionRequest: Sendable {
    let operationId: UUID
    let manifestId: UUID
    let libraryId: String
    let root: rootIdentity
    let manifestRevision: UUID
    let dayKey: String
    let directoryPath: String
    let photos: [trashTargetPhoto]
    let control: trashOperationControl
}

struct trashExecutionOutcome: Sendable {
    let result: trashResult
    let movedRelativeNames: [String]
    let inputChanges: [inputChange]
}

struct trashRestoreTarget: Sendable {
    let photoId: String
    let displayName: String
    let relativeName: String
    let originalURL: URL
    let trashedURL: URL
}

struct trashRestoreRequest: Sendable {
    let operationId: UUID
    let libraryId: String
    let root: rootIdentity
    let manifestRevision: UUID
    let targets: [trashRestoreTarget]
    let control: trashOperationControl
}

struct trashRestoreOutcome: Sendable {
    let files: [trashRestoreFileResult]
    let restoredRelativeNames: [String]
}

private struct trashOrderedFile {
    let photo: trashTargetPhoto
    let file: sourceFile

    var key: String { "\(photo.photoId)|\(file.relativeName)" }
}

private struct trashPreflightStop {
    let message: String
    let photoId: String?
    let file: sourceFile?
    let status: trashFileStatus
    let inputChanges: [inputChange]
}

private struct trashMoveResult {
    let status: trashFileStatus
    let inputChange: inputChange?
    let movedName: String?
}

private enum trashPathState {
    case absent
    case present(same: Bool)
    case unknown(String)
}

enum trashFileService {
    static func execute(_ request: trashExecutionRequest,
                        report: @escaping @Sendable (trashProgressState) async -> Void) async -> trashExecutionOutcome {
        let ordered = orderedFiles(request)
        let total = ordered.count
        await report(trashProgressState(title: "正在核对目标文件", detail: "共 \(total) 个文件",
                                        completedFiles: 0, totalFiles: total,
                                        fraction: total > 0 ? 0 : 1))

        if let stop = preflight(request) {
            let files = ordered.map { item -> trashFileResult in
                let status: trashFileStatus
                if let stopPhotoId = stop.photoId, let stopFile = stop.file,
                   item.photo.photoId == stopPhotoId, item.file.relativeName == stopFile.relativeName {
                    status = stop.status
                } else {
                    status = .unprocessed(reason: "预检未通过，未执行移动")
                }
                return fileResult(item, status: status)
            }
            let result = trashResult(operationId: request.operationId, manifestId: request.manifestId,
                                     libraryId: request.libraryId, dayKey: request.dayKey,
                                     directoryPath: request.directoryPath, files: files,
                                     preflightFailure: stop.message, stoppedForTermination: false,
                                     publish: .notNeeded,
                                     guidance: guidance(moved: false, failed: isEmptyFailure(stop.status),
                                                        unknown: true, terminated: false))
            return trashExecutionOutcome(result: result, movedRelativeNames: [],
                                         inputChanges: unique(stop.inputChanges))
        }

        var statuses: [String: trashFileStatus] = [:]
        var movedNames: [String] = []
        var changes: [inputChange] = []
        var unprocessedReason = "未处理"
        var completed = 0
        var stoppedForTermination = false

        loop: for photo in request.photos {
            if request.control.stopRequested {
                stoppedForTermination = true
                unprocessedReason = "应用退出前已停止后续处理"
                break loop
            }
            if let stop = recheck(photo: photo, request: request) {
                let affectedPhotoId = stop.photoId ?? photo.photoId
                let affectedFile = stop.file ?? photo.files.first
                if let affectedFile,
                   let key = ordered.first(where: {
                       $0.photo.photoId == affectedPhotoId && $0.file.relativeName == affectedFile.relativeName
                   })?.key {
                    statuses[key] = stop.status
                }
                changes.append(contentsOf: stop.inputChanges)
                unprocessedReason = isUnknown(stop.status) ? "前一项待核实，已停止后续操作" : "前一项失败，已停止后续操作"
                break loop
            }
            for file in photo.files {
                let item = trashOrderedFile(photo: photo, file: file)
                let moved = moveOne(item, request: request)
                statuses[item.key] = moved.status
                if let change = moved.inputChange { changes.append(change) }
                if let name = moved.movedName { movedNames.append(name) }
                completed += 1
                let detail = movedStatusText(moved.status, name: file.relativeName)
                await report(trashProgressState(title: "正在移入废纸篓", detail: detail,
                                                completedFiles: completed, totalFiles: total,
                                                fraction: total > 0 ? Double(completed) / Double(total) : 1))
                if !moved.status.isMoved {
                    unprocessedReason = isUnknown(moved.status) ? "前一项待核实，已停止后续操作" : "前一项失败，已停止后续操作"
                    break loop
                }
            }
            if request.control.stopRequested {
                stoppedForTermination = true
                unprocessedReason = "应用退出前已停止后续处理"
                break loop
            }
        }

        if stoppedForTermination, unprocessedReason == "未处理" {
            unprocessedReason = "应用退出前已停止后续处理"
        }
        let files = ordered.map { item -> trashFileResult in
            let status = statuses[item.key] ?? .unprocessed(reason: unprocessedReason)
            return fileResult(item, status: status)
        }
        let hasFailed = files.contains { if case .failed = $0.status { return true }; return false }
        let hasUnknown = files.contains { if case .needsVerification = $0.status { return true }; return false }
        let result = trashResult(operationId: request.operationId, manifestId: request.manifestId,
                                 libraryId: request.libraryId, dayKey: request.dayKey,
                                 directoryPath: request.directoryPath, files: files,
                                 preflightFailure: nil, stoppedForTermination: stoppedForTermination,
                                 publish: .notNeeded,
                                 guidance: guidance(moved: !movedNames.isEmpty, failed: hasFailed,
                                                    unknown: hasUnknown, terminated: stoppedForTermination))
        return trashExecutionOutcome(result: result, movedRelativeNames: movedNames,
                                     inputChanges: unique(changes))
    }

    private static func orderedFiles(_ request: trashExecutionRequest) -> [trashOrderedFile] {
        request.photos.flatMap { photo in
            photo.files.map { trashOrderedFile(photo: photo, file: $0) }
        }
    }

    static func restore(_ request: trashRestoreRequest,
                        report: @escaping @Sendable (trashProgressState) async -> Void) async -> trashRestoreOutcome {
        let total = request.targets.count
        await report(trashProgressState(title: "正在放回原处", detail: "共 \(total) 个文件",
                                        completedFiles: 0, totalFiles: total,
                                        fraction: total > 0 ? 0 : 1))
        var rootError: String?
        do {
            try verifiedFile.verifyRoot(request.root)
        } catch let error as verifiedFileError {
            rootError = "根目录无法核对（\(error.reason)）"
        } catch {
            rootError = "根目录无法核对（\(error.localizedDescription)）"
        }
        var results: [trashRestoreFileResult] = []
        var restoredNames: [String] = []
        var completed = 0
        for target in request.targets {
            let status: trashRestoreFileStatus
            if let rootError {
                status = .failed(message: "\(target.relativeName)：\(rootError)")
            } else if request.control.stopRequested {
                status = .skipped(reason: "应用退出前已停止后续处理")
            } else {
                status = restoreOne(target, request: request)
            }
            if status.isRestored { restoredNames.append(target.relativeName) }
            results.append(trashRestoreFileResult(photoId: target.photoId, displayName: target.displayName,
                                                  relativeName: target.relativeName, originalURL: target.originalURL,
                                                  status: status))
            completed += 1
            let detail = restoreStatusText(status, name: target.relativeName)
            await report(trashProgressState(title: "正在放回原处", detail: detail,
                                            completedFiles: completed, totalFiles: total,
                                            fraction: total > 0 ? Double(completed) / Double(total) : 1))
        }
        return trashRestoreOutcome(files: results, restoredRelativeNames: restoredNames)
    }

    private static func restoreOne(_ target: trashRestoreTarget,
                                   request: trashRestoreRequest) -> trashRestoreFileStatus {
        let name = target.relativeName
        guard isDirectRootChild(name: name, url: target.originalURL, root: request.root) else {
            return .failed(message: "\(name)：原路径不属于当前根目录，未放回")
        }
        do {
            try verifiedFile.verifyRoot(request.root)
        } catch let error as verifiedFileError {
            return .failed(message: "\(name)：根目录无法核对（\(error.reason)）")
        } catch {
            return .failed(message: "\(name)：根目录无法核对（\(error.localizedDescription)）")
        }
        let original = target.originalURL.standardizedFileURL
        let trashed = target.trashedURL.standardizedFileURL
        guard original.path != trashed.path else {
            return .failed(message: "\(name)：原位置与废纸篓位置相同，未执行放回")
        }
        do {
            let info = try lstatInfo(trashed.path)
            let type = UInt32(info.st_mode) & UInt32(S_IFMT)
            guard type == UInt32(S_IFREG) else {
                return .failed(message: "\(name)：废纸篓中的目标不是普通文件，未放回")
            }
        } catch let error as verifiedFileError {
            return .failed(message: "\(name)：无法读取废纸篓中的文件（\(error.reason)）")
        } catch {
            return .failed(message: "\(name)：无法读取废纸篓中的文件（\(error.localizedDescription)）")
        }
        switch destinationState(original) {
        case .some(.absent):
            return performRestore(target, original: original, trashed: trashed)
        case .some(.blocked(let status)):
            return status
        case .none:
            return .failed(message: "\(name)：无法核对原位置")
        }
    }

    private enum destinationCheck {
        case absent
        case blocked(trashRestoreFileStatus)
    }

    private static func destinationState(_ url: URL) -> destinationCheck? {
        do {
            _ = try lstatInfo(url.path)
            return .blocked(.failed(message: "\(url.lastPathComponent)：原位置已存在同名文件，未覆盖"))
        } catch let error as verifiedFileError {
            if case .changed(let reason, _, _, _) = error, reason == .missing { return .absent }
            return .blocked(.failed(message: "\(url.lastPathComponent)：无法核对原位置（\(error.reason)）"))
        } catch {
            return nil
        }
    }

    private static func performRestore(_ target: trashRestoreTarget, original: URL,
                                       trashed: URL) -> trashRestoreFileStatus {
        let name = target.relativeName
        var coordinationError: NSError?
        var outcome: trashRestoreFileStatus?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(writingItemAt: original, options: .forMoving,
                               error: &coordinationError) { _ in
            if let check = destinationState(original), case .blocked(let status) = check {
                outcome = status
                return
            }
            do {
                try FileManager.default.moveItem(at: trashed, to: original)
                let info = try lstatInfo(original.path)
                let type = UInt32(info.st_mode) & UInt32(S_IFMT)
                guard type == UInt32(S_IFREG) else {
                    outcome = .failed(message: "\(name)：放回后目标不是普通文件，请核对")
                    return
                }
                outcome = .restored
            } catch {
                outcome = .failed(message: "\(name)：放回原处失败（\(error.localizedDescription)）")
            }
        }
        if let outcome { return outcome }
        if let coordinationError {
            return .failed(message: "\(name)：文件协调失败（\(coordinationError.localizedDescription)）")
        }
        return .failed(message: "\(name)：文件协调未完成")
    }

    private static func isDirectRootChild(name: String, url: URL, root: rootIdentity) -> Bool {
        guard !name.isEmpty, name != ".", name != "..",
              name == URL(fileURLWithPath: name).lastPathComponent,
              !name.contains("/"), url.lastPathComponent == name else { return false }
        let rootURL = URL(fileURLWithPath: root.path, isDirectory: true)
        let expected = rootURL.appendingPathComponent(name).standardizedFileURL.path
        return url.standardizedFileURL.path == expected
    }

    private static func restoreStatusText(_ status: trashRestoreFileStatus, name: String) -> String {
        switch status {
        case .restored: return "已放回 \(name)"
        case .skipped(let reason): return "\(name)：\(reason)"
        case .failed(let message): return message
        }
    }

    private static func fileResult(_ item: trashOrderedFile, status: trashFileStatus) -> trashFileResult {
        trashFileResult(photoId: item.photo.photoId, displayName: item.photo.displayName,
                        relativeName: item.file.relativeName, originalURL: item.file.url, status: status)
    }

    private static func preflight(_ request: trashExecutionRequest) -> trashPreflightStop? {
        let root = request.root
        do {
            try verifiedFile.verifyRoot(root)
        } catch let error as verifiedFileError {
            return rootFailure(error, request: request)
        } catch {
            return trashPreflightStop(message: "根目录无法核对：\(error.localizedDescription)", photoId: nil,
                                      file: nil, status: .failed(message: "根目录无法核对"),
                                      inputChanges: [])
        }
        let rootURL = URL(fileURLWithPath: root.path, isDirectory: true)
        do {
            let values = try rootURL.resourceValues(forKeys: [.volumeIsReadOnlyKey])
            if values.volumeIsReadOnly == true {
                return trashPreflightStop(message: "\(root.path)：所在卷为只读，无法移入废纸篓", photoId: nil,
                                          file: nil, status: .failed(message: "所在卷为只读"), inputChanges: [])
            }
        } catch {
            return trashPreflightStop(message: "\(root.path)：无法读取卷信息（\(error.localizedDescription)）",
                                      photoId: nil, file: nil,
                                      status: .failed(message: "无法读取卷信息"), inputChanges: [])
        }
        if access(root.path, R_OK | W_OK | X_OK) != 0 {
            let code = errno
            return trashPreflightStop(message: "\(root.path)：目录没有读取、写入与移动权限（\(errnoText(code))）",
                                      photoId: nil, file: nil,
                                      status: .failed(message: "目录权限不足"), inputChanges: [])
        }

        var seenPaths = Set<String>()
        var seenIdentities = Set<String>()
        for photo in request.photos {
            for file in photo.files {
                let name = file.relativeName
                guard isDirectChild(file, root: root) else {
                    return trashPreflightStop(message: "\(name)：目标路径不属于当前根目录的直接子项", photoId: photo.photoId,
                                              file: file, status: .needsVerification(message: "\(name)：目标路径不属于当前根目录"),
                                              inputChanges: [])
                }
                let path = file.url.standardizedFileURL.path
                guard seenPaths.insert(path).inserted else {
                    return trashPreflightStop(message: "\(name)：待删除清单中存在重复文件路径", photoId: photo.photoId,
                                              file: file, status: .failed(message: "\(name)：重复文件路径"),
                                              inputChanges: [])
                }
                do {
                    let handle = try verifiedFile.open(file, root: root)
                    do {
                        try handle.revalidate(root: root)
                    } catch {
                        handle.close()
                        throw error
                    }
                    handle.close()
                    let info = try lstatInfo(file.url.path)
                    if info.st_nlink > 1 {
                        return trashPreflightStop(message: "\(name)：文件存在硬链接歧义（链接数 \(info.st_nlink)）",
                                                  photoId: photo.photoId, file: file,
                                                  status: .failed(message: "\(name)：存在硬链接歧义"), inputChanges: [])
                    }
                    guard statMatches(info, file.version) else {
                        let error = verifiedFileError.changed(reason: .version, stage: "预检", path: file.url.path, code: 0)
                        return fileFailure(error, file: file, photoId: photo.photoId, request: request)
                    }
                    let identity = "\(UInt64(bitPattern: Int64(info.st_dev))):\(info.st_ino)"
                    guard seenIdentities.insert(identity).inserted else {
                        return trashPreflightStop(message: "\(name)：与其他目标文件具有相同文件身份", photoId: photo.photoId,
                                                  file: file, status: .failed(message: "\(name)：重复文件身份"),
                                                  inputChanges: [])
                    }
                    if access(file.url.path, R_OK | W_OK) != 0 {
                        let code = errno
                        return trashPreflightStop(message: "\(name)：文件没有读取或写入权限（\(errnoText(code))）",
                                                  photoId: photo.photoId, file: file,
                                                  status: .failed(message: "\(name)：文件权限不足"), inputChanges: [])
                    }
                } catch let error as verifiedFileError {
                    return fileFailure(error, file: file, photoId: photo.photoId, request: request)
                } catch {
                    return trashPreflightStop(message: "\(name)：预检失败（\(error.localizedDescription)）",
                                              photoId: photo.photoId, file: file,
                                              status: .failed(message: "\(name)：预检失败"), inputChanges: [])
                }
            }
        }
        do {
            try verifiedFile.verifyRoot(root)
        } catch let error as verifiedFileError {
            return rootFailure(error, request: request)
        } catch {
            return trashPreflightStop(message: "根目录无法核对：\(error.localizedDescription)", photoId: nil,
                                      file: nil, status: .failed(message: "根目录无法核对"), inputChanges: [])
        }
        return nil
    }

    private static func recheck(photo: trashTargetPhoto, request: trashExecutionRequest) -> trashPreflightStop? {
        do {
            try verifiedFile.verifyRoot(request.root)
        } catch let error as verifiedFileError {
            return rootFailure(error, request: request)
        } catch {
            return trashPreflightStop(message: "根目录无法核对：\(error.localizedDescription)", photoId: nil,
                                      file: nil, status: .failed(message: "根目录无法核对"), inputChanges: [])
        }
        for file in photo.files {
            do {
                let handle = try verifiedFile.open(file, root: request.root)
                do {
                    try handle.revalidate(root: request.root)
                } catch {
                    handle.close()
                    throw error
                }
                handle.close()
                let info = try lstatInfo(file.url.path)
                if info.st_nlink > 1 {
                    return trashPreflightStop(message: "\(file.relativeName)：文件存在硬链接歧义",
                                              photoId: photo.photoId, file: file,
                                              status: .needsVerification(message: "\(file.relativeName)：存在硬链接歧义，未执行移动"),
                                              inputChanges: [])
                }
                guard statMatches(info, file.version) else {
                    let error = verifiedFileError.changed(reason: .version, stage: "配对复核", path: file.url.path, code: 0)
                    return fileFailure(error, file: file, photoId: photo.photoId, request: request)
                }
            } catch let error as verifiedFileError {
                return fileFailure(error, file: file, photoId: photo.photoId, request: request)
            } catch {
                return trashPreflightStop(message: "\(file.relativeName)：复核失败（\(error.localizedDescription)）",
                                          photoId: photo.photoId, file: file,
                                          status: .failed(message: "\(file.relativeName)：复核失败"), inputChanges: [])
            }
        }
        return nil
    }

    private static func moveOne(_ item: trashOrderedFile, request: trashExecutionRequest) -> trashMoveResult {
        var coordinationError: NSError?
        var outcome: trashMoveResult?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(writingItemAt: item.file.url, options: .forMoving,
                               error: &coordinationError) { _ in
            outcome = coordinatedMove(item, request: request)
        }
        if let outcome { return outcome }
        if let coordinationError {
            return trashMoveResult(status: .failed(message: "\(item.file.relativeName)：文件协调失败（\(coordinationError.localizedDescription)）"),
                                   inputChange: nil, movedName: nil)
        }
        return trashMoveResult(status: .failed(message: "\(item.file.relativeName)：文件协调未完成"),
                               inputChange: nil, movedName: nil)
    }

    private static func coordinatedMove(_ item: trashOrderedFile, request: trashExecutionRequest) -> trashMoveResult {
        let file = item.file
        let name = file.relativeName
        do {
            let handle = try verifiedFile.open(file, root: request.root)
            do {
                try handle.revalidate(root: request.root)
            } catch {
                handle.close()
                throw error
            }
            handle.close()
            let info = try lstatInfo(file.url.path)
            if info.st_nlink > 1 {
                return trashMoveResult(status: .needsVerification(message: "\(name)：文件存在硬链接歧义，未执行移动"),
                                       inputChange: nil, movedName: nil)
            }
            guard statMatches(info, file.version) else {
                let error = verifiedFileError.changed(reason: .version, stage: "移动前复核", path: file.url.path, code: 0)
                return moveFailure(error, item: item, request: request)
            }
            var resulting: NSURL?
            do {
                try FileManager.default.trashItem(at: file.url, resultingItemURL: &resulting)
            } catch {
                switch pathState(file.url, expected: file.version) {
                case .present(let same):
                    if same {
                        return trashMoveResult(status: .failed(message: "\(name)：移入废纸篓失败（\(error.localizedDescription)）"),
                                               inputChange: nil, movedName: nil)
                    }
                    return trashMoveResult(status: .needsVerification(message: "\(name)：移入失败且原路径文件已变化（\(error.localizedDescription)），请核对"),
                                           inputChange: fileChange(item, request: request), movedName: nil)
                case .absent:
                    return trashMoveResult(status: .needsVerification(message: "\(name)：系统返回错误（\(error.localizedDescription)），但原路径已不存在，请核对废纸篓"),
                                           inputChange: fileChange(item, request: request), movedName: nil)
                case .unknown(let reason):
                    return trashMoveResult(status: .needsVerification(message: "\(name)：移入失败（\(error.localizedDescription)），且无法确认原路径状态（\(reason)），请核对"),
                                           inputChange: fileChange(item, request: request), movedName: nil)
                }
            }
            let resultURL = resulting as URL?
            let targetAvailable: Bool = {
                guard let resultURL else { return false }
                var targetInfo = stat()
                return resultURL.path.withCString { lstat($0, &targetInfo) } == 0
            }()
            switch pathState(file.url, expected: file.version) {
            case .absent:
                return trashMoveResult(status: .moved(resultURL: resultURL, targetAvailable: targetAvailable),
                                       inputChange: nil, movedName: name)
            case .present(let same):
                let change = same ? nil : fileChange(item, request: request)
                return trashMoveResult(status: .needsVerification(message: "\(name)：系统报告已移入，但原路径仍存在，请核对"),
                                       inputChange: change, movedName: nil)
            case .unknown(let reason):
                return trashMoveResult(status: .needsVerification(message: "\(name)：系统报告已移入，但无法确认原路径状态（\(reason)），请核对"),
                                       inputChange: nil, movedName: nil)
            }
        } catch let error as verifiedFileError {
            return moveFailure(error, item: item, request: request)
        } catch {
            return trashMoveResult(status: .failed(message: "\(name)：移动前复核失败（\(error.localizedDescription)）"),
                                   inputChange: nil, movedName: nil)
        }
    }

    private static func pathState(_ url: URL, expected: fileVersion) -> trashPathState {
        do {
            let info = try lstatInfo(url.path)
            if !statMatches(info, expected) {
                return .present(same: false)
            }
            return .present(same: true)
        } catch let error as verifiedFileError {
            switch error {
            case .changed(let reason, _, _, _):
                if reason == .missing { return .absent }
                return .unknown(reason.text)
            case .resources, .unreadable:
                return .unknown(error.reason)
            }
        } catch {
            return .unknown(error.localizedDescription)
        }
    }

    private static func moveFailure(_ error: verifiedFileError, item: trashOrderedFile,
                                    request: trashExecutionRequest) -> trashMoveResult {
        let name = item.file.relativeName
        switch error {
        case .changed:
            return trashMoveResult(status: .needsVerification(message: "\(name)：\(error.reason)，未执行移动"),
                                   inputChange: change(for: error, file: item.file,
                                                       photoId: item.photo.photoId, request: request),
                                   movedName: nil)
        case .resources, .unreadable:
            return trashMoveResult(status: .failed(message: error.message), inputChange: nil, movedName: nil)
        }
    }

    private static func fileFailure(_ error: verifiedFileError, file: sourceFile, photoId: String,
                                    request: trashExecutionRequest) -> trashPreflightStop {
        switch error {
        case .changed:
            return trashPreflightStop(message: error.message, photoId: photoId, file: file,
                                      status: .needsVerification(message: "\(file.relativeName)：\(error.reason)，未执行移动"),
                                      inputChanges: change(for: error, file: file, photoId: photoId,
                                                           request: request).map { [$0] } ?? [])
        case .resources, .unreadable:
            return trashPreflightStop(message: error.message, photoId: photoId, file: file,
                                      status: .failed(message: error.message), inputChanges: [])
        }
    }

    private static func rootFailure(_ error: verifiedFileError,
                                    request: trashExecutionRequest) -> trashPreflightStop {
        switch error {
        case .changed:
            let change = inputChange(libraryId: request.libraryId, manifestRevision: request.manifestRevision,
                                     root: request.root, scope: .root)
            return trashPreflightStop(message: "根目录已变化：\(error.reason)", photoId: nil, file: nil,
                                      status: .needsVerification(message: "根目录已变化，未执行移动"),
                                      inputChanges: [change])
        case .resources, .unreadable:
            return trashPreflightStop(message: error.message, photoId: nil, file: nil,
                                      status: .failed(message: error.message), inputChanges: [])
        }
    }

    private static func change(for error: verifiedFileError, file: sourceFile, photoId: String,
                               request: trashExecutionRequest) -> inputChange? {
        guard case .changed = error else { return nil }
        let scope: inputScope = error.targets(request.root)
            ? .root
            : .source(photoId: photoId, relativeName: file.relativeName, contentVersion: file.contentVersion)
        return inputChange(libraryId: request.libraryId, manifestRevision: request.manifestRevision,
                           root: request.root, scope: scope)
    }

    private static func fileChange(_ item: trashOrderedFile, request: trashExecutionRequest) -> inputChange {
        inputChange(libraryId: request.libraryId, manifestRevision: request.manifestRevision, root: request.root,
                    scope: .source(photoId: item.photo.photoId, relativeName: item.file.relativeName,
                                   contentVersion: item.file.contentVersion))
    }

    private static func isDirectChild(_ file: sourceFile, root: rootIdentity) -> Bool {
        let name = file.relativeName
        guard !name.isEmpty, name != ".", name != "..",
              name == URL(fileURLWithPath: name).lastPathComponent,
              !name.contains("/"), file.url.lastPathComponent == name else { return false }
        let rootURL = URL(fileURLWithPath: root.path, isDirectory: true)
        let expected = rootURL.appendingPathComponent(name).standardizedFileURL.path
        return file.url.standardizedFileURL.path == expected
    }

    private static func lstatInfo(_ path: String) throws -> stat {
        var info = stat()
        while true {
            let result = path.withCString { lstat($0, &info) }
            if result == 0 { return info }
            let code = errno
            if code == EINTR { continue }
            throw verifiedFileError.classified(stage: "预检", path: path, code: code)
        }
    }

    private static func statMatches(_ info: stat, _ version: fileVersion) -> Bool {
        let type = UInt32(info.st_mode) & UInt32(S_IFMT)
        guard type == UInt32(S_IFREG), type == version.fileType else { return false }
        guard UInt64(bitPattern: Int64(info.st_dev)) == version.device,
              info.st_ino == version.inode,
              UInt64(bitPattern: Int64(info.st_size)) == version.byteSize else { return false }
        return instant(info.st_mtimespec, matches: version.modified)
            && instant(info.st_ctimespec, matches: version.changed)
    }

    private static func instant(_ value: timespec, matches expected: fileInstant?) -> Bool {
        guard let expected else { return false }
        return Int64(value.tv_sec) == expected.seconds && Int(value.tv_nsec) == expected.nanoseconds
    }

    private static func errnoText(_ code: Int32) -> String {
        code == 0 ? "errno 0" : "errno \(code) \(String(cString: strerror(code)))"
    }

    private static func unique(_ changes: [inputChange]) -> [inputChange] {
        var seen = Set<inputChange>()
        var result: [inputChange] = []
        for change in changes where seen.insert(change).inserted {
            result.append(change)
        }
        return result
    }

    private static func isUnknown(_ status: trashFileStatus) -> Bool {
        if case .needsVerification = status { return true }
        return false
    }

    private static func isEmptyFailure(_ status: trashFileStatus) -> Bool {
        if case .failed = status { return true }
        return false
    }

    private static func movedStatusText(_ status: trashFileStatus, name: String) -> String {
        switch status {
        case .moved: return "已移入 \(name)"
        case .unprocessed(let reason): return "\(name)：\(reason)"
        case .failed(let message): return "\(name)：\(message)"
        case .needsVerification(let message): return "\(name)：\(message)"
        }
    }

    private static func guidance(moved: Bool, failed: Bool, unknown: Bool,
                                 terminated: Bool) -> [String] {
        var items = [
            "已移入废纸篓的文件可在结果页点击“放回原处”移回原位置，也可在系统废纸篓中恢复；应用内撤回只处理未提交的删除标记。",
            "本次操作不会自动重试或永久删除文件。"
        ]
        if moved {
            items.append("图库将以重新扫描后的文件身份更新；已移入的文件不能在系统内撤回未提交标记，但可在结果页放回原处。")
        }
        if failed {
            items.append("请查看失败说明；修复权限或卷状态后重新打开清单核对，再决定是否再次移入。")
        }
        if unknown {
            items.append("请到原始文件夹与系统废纸篓逐项核对，不要依据旧清单重试。")
        }
        if terminated {
            items.append("应用在完成当前配对后停止后续处理并退出；下次打开将重新扫描磁盘，不自动续做。")
        }
        return items
    }
}
