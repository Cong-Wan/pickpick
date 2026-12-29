// version: 1.0
// author: wilbur
// decription: 照片决策、组内撤回记录与进度

import Foundation

enum disposition: String, Sendable { case pending, kept, deleted }
enum reviewDecision: Sendable, Equatable {
    case delete, likeAndKeep, keep, keepLeft, keepRight, keepBoth, deleteBoth
}

struct photoReviewState: Equatable, Sendable {
    var disposition: disposition = .pending
    var liked = false
    var likeRevision: UInt64 = 0
    var rotation = 0
}

struct reviewChange: Equatable, Sendable {
    let photoId: String
    let previous: photoReviewState
}

struct reviewStep: Identifiable, Equatable, Sendable {
    let id: UUID
    let changes: [reviewChange]
    let previousTemplateId: String?
    let autoKept: String?
}

struct groupReviewState: Equatable, Sendable {
    var templatePhotoId: String?
    var rotation = 0
    var history: [reviewStep] = []
}

struct reviewCounts: Equatable, Sendable {
    var total = 0
    var kept = 0
    var liked = 0
    var deleted = 0
    var processed: Int { kept + deleted }
    var pending: Int { total - processed }
    var fraction: Double { total > 0 ? Double(processed) / Double(total) : 0 }
}

struct reviewBook: Equatable, Sendable {
    var photos: [String: photoReviewState] = [:]
    var groups: [String: groupReviewState] = [:]

    func photo(_ id: String) -> photoReviewState { photos[id] ?? photoReviewState() }
    func group(_ id: String) -> groupReviewState { groups[id] ?? groupReviewState() }

    func pending(in group: reviewGroup) -> [String] {
        group.memberIds.filter { photos[$0]?.disposition ?? .pending == .pending }
    }

    func coverIds(for group: reviewGroup) -> [String] {
        let first = groups[group.id]?.templatePhotoId
        let rest = group.memberIds.lazy.filter { $0 != first }
        if let first { return [first] + rest.prefix(2) }
        return Array(rest.prefix(3))
    }

    func counts(for ids: [String]) -> reviewCounts {
        ids.reduce(into: reviewCounts()) { result, id in
            result.total += 1
            guard let value = photos[id] else { return }
            if value.liked { result.liked += 1 }
            switch value.disposition {
            case .kept: result.kept += 1
            case .deleted: result.deleted += 1
            case .pending: break
            }
        }
    }
}
