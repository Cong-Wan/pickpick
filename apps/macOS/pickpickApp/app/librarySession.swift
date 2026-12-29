// version: 1.1
// author: wilbur
// decription: 图库会话、候选导入、来源定位、分析请求与检查入口的状态类型

import Foundation

struct appLaunchOptions: Equatable, Sendable {
    var dateOnly: Bool
    var trashEnabled = true

    static func current(_ arguments: [String] = CommandLine.arguments,
                        environment: [String: String] = ProcessInfo.processInfo.environment) -> appLaunchOptions {
        #if similarityIntegration && !appFlowCheck
        let dateOnly = !arguments.contains("--similarityIntegration") || arguments.contains("--dateOnly")
        #else
        let dateOnly = arguments.contains("--dateOnly")
        #endif
        let disabled = arguments.contains("--disableTrash") || environment["PICKPICK_DISABLE_TRASH"] == "1"
        return appLaunchOptions(dateOnly: dateOnly, trashEnabled: !disabled)
    }
}

struct sessionLocator: Sendable {
    var route: appRoute
    var dayKey: String?
    var groupId: String?
    var viewer: viewerState
}

enum candidatePhase: Sendable {
    case loading, choosing, scanning, ready, verifying
}

struct candidateSession: Sendable {
    let importId: UUID
    let origin: sessionLocator
    var phase: candidatePhase
    var manifest: libraryManifest?
    var confirmedMode: libraryMode?

    var isBusy: Bool {
        switch phase {
        case .loading, .choosing, .scanning, .verifying: return true
        case .ready: return false
        }
    }
}

struct progressGate: Sendable {
    private var lastRank = -1
    private var lastSequence: UInt64 = 0

    static func rank(_ stage: groupingProgress.stageKind) -> Int {
        switch stage {
        case .metadata: return 0
        case .verification: return 1
        case .analysis: return 2
        case .validation: return 3
        }
    }

    mutating func admit(_ progress: groupingProgress) -> Bool {
        let rank = Self.rank(progress.stage)
        if rank < lastRank { return false }
        if rank == lastRank, progress.sequence <= lastSequence { return false }
        lastRank = rank
        lastSequence = progress.sequence
        return true
    }
}

enum analysisOutcome: Sendable {
    case published(groupingSnapshot)
    case cancelled
    case failed(libraryFailure)
}

@MainActor
final class librarySession {
    private(set) var library: acceptedLibrary
    var restoreMode: libraryMode = .preview

    private(set) var requestId: UUID?
    private(set) var expectedSource: groupingSource?
    private var cancel: (@Sendable () -> Void)?
    private(set) var gate = progressGate()
    private var sequence: UInt64 = 0

    init(library: acceptedLibrary) {
        self.library = library
    }

    var isAnalyzing: Bool { requestId != nil }

    func replaceLibrary(_ next: acceptedLibrary) {
        library = next
    }

    func begin(source: groupingSource, requestId: UUID = UUID()) -> UUID {
        self.requestId = requestId
        expectedSource = source
        gate = progressGate()
        sequence = 0
        cancel = nil
        return requestId
    }

    func attach(cancel: @escaping @Sendable () -> Void) {
        self.cancel = cancel
    }

    func isActive(_ id: UUID) -> Bool { requestId == id }

    func admit(_ progress: groupingProgress) -> Bool { gate.admit(progress) }

    func nextSequence() -> UInt64 {
        sequence += 1
        return sequence
    }

    func endRequest() {
        requestId = nil
        expectedSource = nil
        cancel = nil
    }

    func cancelRequest() -> UUID? {
        let id = requestId
        let cancel = self.cancel
        endRequest()
        cancel?()
        return id
    }
}

#if appFlowCheck
enum appFlowCheckStage: Sendable, Equatable {
    case metadata, verification, beforeProvider, afterProvider, beforePublish
}

struct appFlowCheckHooks: Sendable {
    var onCandidateProgress: (@MainActor @Sendable (UUID, Int, Int?) -> Void)?
    var beforeImageDelivery: (@Sendable (displayRequest) async -> Void)?
    var beforeFailureDelivery: (@Sendable (UUID, libraryFailure) async -> Void)?
    var onStage: (@Sendable (appFlowCheckStage, UUID) async -> Void)?
    var onProgress: (@Sendable (groupingProgress) -> Void)?
    var deriveRequest: (@Sendable (groupingRequest) async throws -> groupingRequest)?
    var deriveResult: (@Sendable (groupingRequest, groupingSnapshot) async throws
                       -> (groupingRequest, groupingSnapshot))?
}
#endif
