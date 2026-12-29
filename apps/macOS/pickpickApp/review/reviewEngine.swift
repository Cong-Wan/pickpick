// version: 1.1
// author: wilbur
// decription: 组内决策事务、撤回历史、重组沿用与预览定位校正

import Foundation

enum reviewEngine {
    private struct photoEdit {
        let id: String
        let disposition: disposition
        let like: Bool?
    }

    @discardableResult
    static func apply(_ decision: reviewDecision, group: reviewGroup, templateId: String?, book: inout reviewBook) -> Bool {
        let queue = book.pending(in: group)
        guard !queue.isEmpty else { return false }
        let previousTemplate = book.group(group.id).templatePhotoId
        var template = previousTemplate
        var autoKept: String?
        var edits: [photoEdit] = []

        if group.kind == .similar && queue.count >= 2 {
            let first = queue[0]
            let second = queue[1]
            switch decision {
            case .keepLeft:
                edits.append(photoEdit(id: second, disposition: .deleted, like: false))
            case .keepRight:
                edits.append(photoEdit(id: first, disposition: .deleted, like: false))
            case .keepBoth:
                if queue.count > 2 {
                    guard let chosen = templateId, chosen == first || chosen == second else { return false }
                    template = chosen
                }
                edits.append(photoEdit(id: first, disposition: .kept, like: nil))
                edits.append(photoEdit(id: second, disposition: .kept, like: nil))
            case .deleteBoth:
                edits.append(photoEdit(id: first, disposition: .deleted, like: false))
                edits.append(photoEdit(id: second, disposition: .deleted, like: false))
            case .delete, .likeAndKeep, .keep:
                return false
            }
            let handled = Set(edits.map(\.id))
            let remaining = queue.filter { !handled.contains($0) }
            if remaining.count == 1 {
                autoKept = remaining[0]
                template = remaining[0]
                edits.append(photoEdit(id: remaining[0], disposition: .kept, like: nil))
            } else if remaining.isEmpty {
                template = previousTemplate
            }
        } else {
            switch decision {
            case .delete:
                edits.append(photoEdit(id: queue[0], disposition: .deleted, like: false))
            case .likeAndKeep:
                edits.append(photoEdit(id: queue[0], disposition: .kept, like: true))
            case .keep:
                edits.append(photoEdit(id: queue[0], disposition: .kept, like: nil))
            case .keepLeft, .keepRight, .keepBoth, .deleteBoth:
                return false
            }
        }

        var updated: [String: photoReviewState] = [:]
        for item in edits {
            var state = book.photo(item.id)
            state.disposition = item.disposition
            if let like = item.like { state.liked = like }
            updated[item.id] = state
        }
        let changes = group.memberIds.compactMap { id -> reviewChange? in
            guard let state = updated[id], state != book.photo(id) else { return nil }
            return reviewChange(photoId: id, previous: book.photo(id))
        }
        guard !changes.isEmpty else { return false }
        for change in changes {
            if let state = updated[change.photoId] { book.photos[change.photoId] = state }
        }
        var state = book.group(group.id)
        state.templatePhotoId = template
        state.history.append(reviewStep(id: UUID(), changes: changes, previousTemplateId: previousTemplate, autoKept: autoKept))
        book.groups[group.id] = state
        return true
    }

    @discardableResult
    static func undo(group: reviewGroup, book: inout reviewBook) -> Bool {
        guard var state = book.groups[group.id], let step = state.history.popLast() else { return false }
        for change in step.changes {
            var current = book.photo(change.photoId)
            current.disposition = change.previous.disposition
            if current.likeRevision == change.previous.likeRevision {
                current.liked = change.previous.liked
            }
            book.photos[change.photoId] = current
        }
        state.templatePhotoId = step.previousTemplateId
        book.groups[group.id] = state
        return true
    }

    static func toggleLike(photoId: String, book: inout reviewBook) {
        var state = book.photo(photoId)
        state.liked.toggle()
        state.likeRevision += 1
        book.photos[photoId] = state
    }

    @discardableResult
    static func clearDeleteMark(photoId: String, book: inout reviewBook) -> Bool {
        var state = book.photo(photoId)
        guard state.disposition == .deleted else { return false }
        state.disposition = .pending
        book.photos[photoId] = state
        return true
    }

    static func showsAutoKeepNotice(_ step: reviewStep) -> Bool {
        step.autoKept != nil && step.changes.count == 3
    }

    static func reconcile(old: groupingSnapshot?, new: groupingSnapshot, book: inout reviewBook) {
        var previous: [String: reviewGroup] = [:]
        for group in old?.days.flatMap(\.groups) ?? [] {
            previous[group.groupId] = group
        }
        var groups: [String: groupReviewState] = [:]
        for group in new.days.flatMap(\.groups) {
            guard var state = book.groups[group.groupId] else { continue }
            let same = previous[group.groupId].map { $0.kind == group.kind && $0.memberIds == group.memberIds } ?? false
            if !same {
                state.templatePhotoId = nil
                state.history = []
            }
            groups[group.groupId] = state
        }
        book.groups = groups
    }

    static func previewIds(order: [String], favoritesOnly: Bool, book: reviewBook) -> [String] {
        guard favoritesOnly else { return order }
        return order.filter { book.photos[$0]?.liked == true }
    }

    static func position(order: [String], viewer: viewerState, book: reviewBook) -> Int? {
        let ids = previewIds(order: order, favoritesOnly: viewer.favoritesOnly, book: book)
        if let id = viewer.photoId, let index = ids.firstIndex(of: id) { return index }
        return viewer.index
    }

    static func correctViewer(order: [String], viewer: inout viewerState, book: reviewBook, previousIndex: Int?) {
        let ids = previewIds(order: order, favoritesOnly: viewer.favoritesOnly, book: book)
        if let id = viewer.photoId, let index = ids.firstIndex(of: id) {
            viewer.photoId = id
            viewer.index = index
            return
        }
        guard !ids.isEmpty else {
            viewer.photoId = nil
            viewer.index = nil
            return
        }
        let index = previousIndex.map { min(max($0, 0), ids.count - 1) } ?? 0
        viewer.photoId = ids[index]
        viewer.index = index
    }

    static func syncViewer(order: [String], viewer: inout viewerState, book: reviewBook) {
        let previous = viewer.index
        correctViewer(order: order, viewer: &viewer, book: book, previousIndex: previous)
    }

    static func setFavoritesOnly(_ favoritesOnly: Bool, order: [String], viewer: inout viewerState, book: reviewBook) {
        viewer.favoritesOnly = favoritesOnly
        let ids = previewIds(order: order, favoritesOnly: favoritesOnly, book: book)
        if let id = viewer.photoId, let index = ids.firstIndex(of: id) {
            viewer.index = index
            return
        }
        viewer.photoId = ids.first
        viewer.index = ids.isEmpty ? nil : 0
    }

    static func toggleLike(photoId: String, order: [String], viewer: inout viewerState, book: inout reviewBook) {
        let previous = position(order: order, viewer: viewer, book: book)
        toggleLike(photoId: photoId, book: &book)
        correctViewer(order: order, viewer: &viewer, book: book, previousIndex: previous)
    }

    @discardableResult
    static func apply(_ decision: reviewDecision, group: reviewGroup, templateId: String?,
                      order: [String], viewer: inout viewerState, book: inout reviewBook) -> Bool {
        let previous = position(order: order, viewer: viewer, book: book)
        guard apply(decision, group: group, templateId: templateId, book: &book) else { return false }
        correctViewer(order: order, viewer: &viewer, book: book, previousIndex: previous)
        return true
    }

    @discardableResult
    static func undo(group: reviewGroup, order: [String], viewer: inout viewerState, book: inout reviewBook) -> Bool {
        let previous = position(order: order, viewer: viewer, book: book)
        guard undo(group: group, book: &book) else { return false }
        correctViewer(order: order, viewer: &viewer, book: book, previousIndex: previous)
        return true
    }
}
