// version: 1.0
// author: wilbur
// decription: 主画布原图请求的排队、显影、交付来源与失败状态

import Foundation
import Observation

enum displaySlotState: Equatable, Sendable {
    case idle
    case loading
    case queued(String)
    case rendering(String)
    case loaded(displaySourceInfo)
    case failed(String)

    var text: String {
        switch self {
        case .idle:
            return "等待载入原图"
        case .loading:
            return "正在载入原图"
        case .queued(let text), .rendering(let text), .failed(let text):
            return text
        case .loaded(let info):
            return info.summaryText
        }
    }

    var isSettled: Bool {
        switch self {
        case .loaded, .failed:
            return true
        default:
            return false
        }
    }

    var phaseRank: Int {
        switch self {
        case .idle: return 0
        case .loading: return 1
        case .queued: return 2
        case .rendering: return 3
        case .loaded, .failed: return 4
        }
    }
}

@MainActor
@Observable
final class displayStatusCenter {
    static let shared = displayStatusCenter()

    private(set) var states: [displaySlotKey: displaySlotState] = [:]
    private var generations: [displaySlotKey: Int] = [:]
    private var activityTokens: [displaySlotKey: UUID] = [:]
    private var activityRanks: [displaySlotKey: Int] = [:]

    private init() {}

    func state(for slot: displaySlotKey) -> displaySlotState {
        states[slot] ?? .idle
    }

    func begin(slot: displaySlotKey, generation: Int) {
        generations[slot] = generation
        activityTokens[slot] = nil
        activityRanks[slot] = 0
        states[slot] = .loading
    }

    func setLoaded(slot: displaySlotKey, generation: Int, info: displaySourceInfo) {
        guard generations[slot] == generation else { return }
        activityTokens[slot] = nil
        activityRanks[slot] = 0
        states[slot] = .loaded(info)
    }

    func setFailed(slot: displaySlotKey, generation: Int, message: String) {
        guard generations[slot] == generation else { return }
        activityTokens[slot] = nil
        activityRanks[slot] = 0
        states[slot] = .failed(message)
    }

    func clear(slot: displaySlotKey, generation: Int) {
        guard generations[slot] == generation else { return }
        activityTokens[slot] = nil
        activityRanks[slot] = 0
        states[slot] = .idle
    }

    func receiveActivity(slot: displaySlotKey, token: UUID, state: displaySlotState) {
        guard state.phaseRank == 2 || state.phaseRank == 3 else { return }
        if let current = states[slot], current.isSettled { return }
        if activityTokens[slot] != token {
            activityTokens[slot] = token
            activityRanks[slot] = 0
        }
        guard state.phaseRank > (activityRanks[slot] ?? 0) else { return }
        activityRanks[slot] = state.phaseRank
        states[slot] = state
    }

    nonisolated static func publish(slot: displaySlotKey, token: UUID, state: displaySlotState) {
        Task { @MainActor in
            displayStatusCenter.shared.receiveActivity(slot: slot, token: token, state: state)
        }
    }
}
