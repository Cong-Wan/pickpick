// version: 1.0
// author: wilbur
// decription: 窗口路由、界面可读状态和统一操作入口

import Foundation
import Observation

enum appRoute: Sendable { case home, preview, groups, review, buffer, analysis, failure }
enum libraryMode: Sendable { case preview, pick }
enum modeContext: Equatable, Sendable {
    case candidate(UUID)
    case current(libraryId: String, revision: UUID, dialogId: UUID)
}

enum appDialog: Equatable, Sendable {
    case mode(modeContext)
    case shortcuts
    case template(left: String, right: String)
}

struct workProgress: Equatable, Sendable {
    let title: String
    let detail: String
    let fraction: Double?
}

struct appState {
    var route: appRoute = .home
    var dialog: appDialog?
    var library: acceptedLibrary?
    var candidate: libraryManifest?
    var snapshot: groupingSnapshot?
    var photosById: [String: photoAsset] = [:]
    var selectedDayKey: String?
    var selectedGroupId: String?
    var reviews = reviewBook()
    var viewer = viewerState()
    var progress: workProgress?
    var failure: libraryFailure?
    var notice: String?
    var invalidInputs: Set<inputScope> = []

    var manifest: libraryManifest? { library?.manifest }
    var day: dayGrouping? { snapshot?.days.first { $0.dayKey == selectedDayKey } }
    var group: reviewGroup? { day?.groups.first { $0.id == selectedGroupId } }
    var pendingIds: [String] { group.map { reviews.pending(in: $0) } ?? [] }
    var isComparing: Bool { route == .review && group?.kind == .similar && pendingIds.count > 1 }
    var canUndo: Bool {
        guard let selectedGroupId else { return false }
        return reviews.groups[selectedGroupId]?.history.isEmpty == false
    }

    var previewIds: [String] {
        let photos = manifest?.photos ?? []
        return photos.compactMap { photo in
            !viewer.favoritesOnly || reviews.photos[photo.id]?.liked == true ? photo.id : nil
        }
    }

    var previewPhoto: photoAsset? { viewer.photoId.flatMap { photosById[$0] } }
}

enum appAction: Equatable, Sendable {
    case openFolder, openDirectory(URL), openSample(String), resumeLibrary
    case chooseMode(modeContext, libraryMode), switchMode(libraryMode)
    case cancel, dismissDialog, dismissNotice, help, back, retry, reimport
    case selectPhoto(String), movePhoto(Int), toggleLike, toggleFavorites
    case setSource(displaySource), rotate(Int), zoom(Double), fit, pan(CGSize)
    case selectDay(String), openGroup(String), decide(reviewDecision), chooseTemplate(String), undo
    case windowClosed, windowReopened
}

@MainActor protocol appController: AnyObject, Observable {
    var state: appState { get }
    var albums: [sampleAlbum] { get }
    var resourceRoot: URL { get }
    func send(_ action: appAction)
    func importDrop(_ load: @escaping @MainActor () async throws -> URL)
    func image(for request: displayRequest) async throws -> displayImage
}
