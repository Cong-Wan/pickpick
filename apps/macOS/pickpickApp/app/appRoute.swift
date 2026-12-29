// version: 1.3
// author: wilbur
// decription: 窗口路由、界面可读状态和统一操作入口（含待删除逐张取消标记）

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
    case trashManifest(trashDialogContext)
    case trashConfirm(trashDialogContext)
    case trashExecuting(trashDialogContext)
    case trashResult(trashDialogContext)
}

struct workProgressRow: Equatable, Sendable {
    let title: String
    let detail: String
    let fraction: Double?
}

struct workProgress: Equatable, Sendable {
    let title: String
    let detail: String
    let fraction: Double?
    let rows: [workProgressRow]
    let startedAtNanoseconds: UInt64?

    init(title: String, detail: String, fraction: Double?, rows: [workProgressRow] = [],
         startedAtNanoseconds: UInt64? = nil) {
        self.title = title
        self.detail = detail
        self.fraction = fraction
        self.rows = rows
        self.startedAtNanoseconds = startedAtNanoseconds
    }
}

struct appState {
    var route: appRoute = .home
    var dialog: appDialog?
    var library: acceptedLibrary?
    var candidate: libraryManifest?
    var snapshot: groupingSnapshot?
    var analysisSnapshot: groupingSnapshot?
    var trash: trashOperationState?
    var trashEnabled = true
    var residualPhotoIds: Set<String> = []
    var filteredGroupingNote: String?
    var photosById: [String: photoAsset] = [:]
    var selectedDayKey: String?
    var selectedGroupId: String?
    var libraryFocusGroupId: String?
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
    case consumeLibraryFocus
    case openTrashManifest, toggleTrashPhoto(String), toggleTrashGroup(String)
    case trashRequestConfirm, trashBackToManifest, trashConfirmSubmit
    case trashClearDeleteMark(String), trashClearSelectedMarks, trashClearConflictMark(String)
    case trashReturnToPreview(String?), trashDismissResult
    case trashRestoreFiles
    case windowClosed, windowReopened
}

@MainActor protocol appController: AnyObject, Observable {
    var state: appState { get }
    var albums: [sampleAlbum] { get }
    var resourceRoot: URL { get }
    var isTrashExecuting: Bool { get }
    func send(_ action: appAction)
    func requestTermination(_ reply: @escaping @MainActor @Sendable (Bool) -> Void)
    func importDrop(_ load: @escaping @MainActor () async throws -> URL)
    func image(for request: displayRequest) async throws -> displayImage
}
