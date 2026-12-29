// version: 1.1
// author: wilbur
// decription: 当日待删除清单、废纸篓操作状态、放回原处与逐文件结果模型

import Foundation

struct trashDialogContext: Equatable, Sendable {
    let manifestId: UUID
    let operationId: UUID
}

struct trashCandidate: Equatable, Sendable, Identifiable {
    let photoId: String
    let groupId: String
    let groupTitle: String
    let photo: photoAsset
    let files: [sourceFile]
    let expectedState: photoReviewState
    let isConflict: Bool
    let isResidual: Bool

    var id: String { photoId }
    var displayName: String { photo.displayName }
    var fileCount: Int { files.count }
    var isPaired: Bool { files.count > 1 }
}

struct trashGroupEntry: Identifiable, Equatable, Sendable {
    let id: String
    let kind: groupKind
    let title: String
    let completed: Bool
    let photoIds: [String]
}

struct trashManifest: Identifiable, Equatable, Sendable {
    let id: UUID
    let operationId: UUID
    let libraryId: String
    let root: rootIdentity
    let manifestRevision: UUID
    let dayKey: String
    let directoryPath: String
    let directoryName: String
    let groups: [trashGroupEntry]
    let candidates: [trashCandidate]
    let conflicts: [trashCandidate]
    let candidateOrder: [String]
    let selectableIds: Set<String>

    var allCandidates: [trashCandidate] { candidates + conflicts }

    func candidate(_ photoId: String) -> trashCandidate? {
        candidates.first { $0.photoId == photoId } ?? conflicts.first { $0.photoId == photoId }
    }

    func candidate(inGroup groupId: String, photoId: String) -> trashCandidate? {
        candidates.first { $0.groupId == groupId && $0.photoId == photoId }
    }

    func selectedFileCount(_ selected: Set<String>) -> Int {
        selected.reduce(0) { count, id in count + (candidate(id)?.fileCount ?? 0) }
    }

    func selectedCandidates(_ selected: Set<String>) -> [trashCandidate] {
        candidateOrder.compactMap { id in
            guard selected.contains(id) else { return nil }
            return candidates.first { $0.photoId == id }
        }
    }
}

enum trashPhase: Equatable, Sendable {
    case manifest
    case confirm
    case executing
    case finalizing
    case restoring
    case result
}

struct trashProgressState: Equatable, Sendable {
    var title: String
    var detail: String
    var completedFiles: Int
    var totalFiles: Int
    var fraction: Double?
}

struct trashOperationState: Equatable, Sendable {
    let manifest: trashManifest
    var selectedIds: Set<String> = []
    var phase: trashPhase = .manifest
    var result: trashResult?
    var progress: trashProgressState?
    var restoreProgress: trashProgressState?
    var restoreResult: trashRestoreResult?
    var terminationRequested = false
    var startedOperation = false
    var preDeleteLibrary: acceptedLibrary?
    var preDeleteSnapshot: groupingSnapshot?
    var preDeleteReviews: reviewBook?
    var preDeletePhotosById: [String: photoAsset] = [:]
    var preDeleteResidualPhotoIds: Set<String> = []
    var preDeleteGroupingNote: String?
    var preDeleteSelectedDayKey: String?
    var preDeleteSelectedGroupId: String?

    var blocksImageRequests: Bool {
        phase == .executing || phase == .finalizing || phase == .restoring
    }
}

enum trashFileStatus: Equatable, Sendable {
    case moved(resultURL: URL?, targetAvailable: Bool)
    case unprocessed(reason: String)
    case failed(message: String)
    case needsVerification(message: String)

    var isMoved: Bool {
        if case .moved = self { return true }
        return false
    }
}

struct trashFileResult: Equatable, Sendable, Identifiable {
    let photoId: String
    let displayName: String
    let relativeName: String
    let originalURL: URL
    let status: trashFileStatus

    var id: String { relativeName }
}

enum trashPublishStatus: Equatable, Sendable {
    case notNeeded
    case deferredForTermination
    case published(newRevision: UUID, remainingPhotos: Int, reusedGrouping: Bool,
                   requiresReview: Bool, residualCount: Int, emptyLibrary: Bool)
    case failed(message: String)
}

struct trashResult: Equatable, Sendable {
    let operationId: UUID
    let manifestId: UUID
    let libraryId: String
    let dayKey: String
    let directoryPath: String
    let files: [trashFileResult]
    let preflightFailure: String?
    let stoppedForTermination: Bool
    var publish: trashPublishStatus
    let guidance: [String]

    var movedFiles: [trashFileResult] { files.filter { $0.status.isMoved } }
    var unprocessedFiles: [trashFileResult] {
        files.filter { if case .unprocessed = $0.status { return true }; return false }
    }
    var failedFiles: [trashFileResult] {
        files.filter { if case .failed = $0.status { return true }; return false }
    }
    var verificationFiles: [trashFileResult] {
        files.filter { if case .needsVerification = $0.status { return true }; return false }
    }
    var requiresReview: Bool {
        if !verificationFiles.isEmpty || preflightFailure != nil { return true }
        if case .published(_, _, _, let requiresReview, _, _) = publish { return requiresReview }
        if case .failed = publish { return true }
        return false
    }
    var residualCount: Int {
        if case .published(_, _, _, _, let residualCount, _) = publish { return residualCount }
        return 0
    }
    var emptyLibrary: Bool {
        if case .published(_, _, _, _, _, let emptyLibrary) = publish { return emptyLibrary }
        return false
    }
}

enum trashRestoreFileStatus: Equatable, Sendable {
    case restored
    case skipped(reason: String)
    case failed(message: String)

    var isRestored: Bool {
        if case .restored = self { return true }
        return false
    }
}

struct trashRestoreFileResult: Equatable, Sendable, Identifiable {
    let photoId: String
    let displayName: String
    let relativeName: String
    let originalURL: URL
    let status: trashRestoreFileStatus

    var id: String { relativeName }
}

struct trashRestoreResult: Equatable, Sendable {
    let files: [trashRestoreFileResult]
    let libraryUpdated: Bool
    let message: String

    var restoredFiles: [trashRestoreFileResult] {
        files.filter { $0.status.isRestored }
    }
    var skippedFiles: [trashRestoreFileResult] {
        files.filter { if case .skipped = $0.status { return true }; return false }
    }
    var failedFiles: [trashRestoreFileResult] {
        files.filter { if case .failed = $0.status { return true }; return false }
    }
    var pendingFiles: [trashRestoreFileResult] {
        files.filter { if case .skipped = $0.status { return false }; return !$0.status.isRestored }
    }
    var allRestored: Bool {
        !files.isEmpty && files.allSatisfy { $0.status.isRestored }
    }
}
