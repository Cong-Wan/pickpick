// version: 1.4
// author: wilbur
// decription: 单窗口状态入口：候选导入、会话切换、分析请求、预览定位、选片操作与待删除复原

import AppKit
import Foundation
import Observation
import os

@MainActor
@Observable
final class appStore: appController {
    let resourceRoot: URL
    let albums: [sampleAlbum] = sampleLibraryLoader.albums
    var state = appState()

    private let options: appLaunchOptions
    private let coordinator = resourceCoordinator.shared
    private let images = photoImageService.shared

    private var session: librarySession?
    private var candidate: candidateSession?
    private var candidateTask: Task<Void, Never>?
    private var panel: NSOpenPanel?
    private var closed: closedWindow?
    private var currentImportId: UUID?
    private var candidateVerifyStartedAt: UInt64?
    private var analysisTrace: analysisTraceState?

    private struct analysisTraceState {
        let importId: UUID?
        let requestId: UUID
        let source: groupingSource
        let startedAt: UInt64
        var metadataStart: UInt64?
        var metadataEnd: UInt64?
        var preVerifyStart: UInt64?
        var preVerifyEnd: UInt64?
        var providerStart: UInt64?
        var firstProgress: UInt64?
        var firstSequence: UInt64?
        var firstFeature: UInt64?
        var firstPair: UInt64?
        var providerReturn: UInt64?
        var validationStart: UInt64?
        var validationEnd: UInt64?
        var progressEvents = 0
    }

    private var trashTask: Task<Void, Never>?
    private var trashControl: trashOperationControl?
    private var trashRescanTask: Task<libraryManifest, Error>?
    private var terminationReply: (@MainActor @Sendable (Bool) -> Void)?
    private var activeImageRequests = 0

    var isTrashExecuting: Bool {
        guard let phase = state.trash?.phase else { return false }
        return phase == .executing || phase == .finalizing || phase == .restoring
    }

    #if appFlowCheck
    var checkHooks = appFlowCheckHooks()
    #endif

    private struct closedWindow {
        let locator: sessionLocator
        let candidateOrigin: sessionLocator?
        let currentDialog: Bool
        let analyzing: Bool
        let preserveTrash: Bool
    }

    init(resourceRoot: URL, options: appLaunchOptions = .current()) {
        self.resourceRoot = resourceRoot
        self.options = options
        self.state.trashEnabled = options.trashEnabled
    }

    func send(_ action: appAction) {
        if isTrashExecuting {
            switch action {
            case .windowClosed, .windowReopened, .dismissNotice: break
            default: return
            }
        } else if isBusy {
            switch action {
            case .cancel, .dismissNotice, .windowClosed, .windowReopened: break
            default: return
            }
        } else if let dialog = state.dialog {
            switch dialog {
            case .trashManifest:
                switch action {
                case .toggleTrashPhoto, .toggleTrashGroup, .trashRequestConfirm, .trashClearDeleteMark,
                     .trashClearSelectedMarks, .trashClearConflictMark, .trashReturnToPreview,
                     .dismissDialog, .cancel, .dismissNotice, .windowClosed, .windowReopened:
                    break
                default: return
                }
            case .trashConfirm:
                switch action {
                case .trashBackToManifest, .trashConfirmSubmit, .dismissDialog, .cancel, .dismissNotice,
                     .windowClosed, .windowReopened:
                    break
                default: return
                }
            case .trashResult:
                switch action {
                case .trashDismissResult, .trashReturnToPreview, .trashRestoreFiles, .dismissDialog, .cancel,
                     .dismissNotice, .windowClosed, .windowReopened:
                    break
                default: return
                }
            case .trashExecuting:
                return
            default:
                switch action {
                case .chooseMode, .chooseTemplate, .dismissDialog, .cancel, .dismissNotice,
                     .windowClosed, .windowReopened:
                    break
                default: return
                }
            }
        }
        switch action {
        case .openFolder: openFolder(directory: nil)
        case .openDirectory(let url): openDirectory(url)
        case .openSample(let id): openSample(id)
        case .resumeLibrary: resumeLibrary()
        case .chooseMode(let context, let mode): chooseMode(context, mode)
        case .switchMode(let mode): switchMode(mode)
        case .cancel: cancel()
        case .dismissDialog: dismissDialog()
        case .dismissNotice: state.notice = nil
        case .help: help()
        case .back: back()
        case .retry: retry()
        case .reimport: reimport()
        case .selectPhoto(let id): selectPhoto(id)
        case .movePhoto(let step): movePhoto(step)
        case .toggleLike: toggleLike()
        case .toggleFavorites: toggleFavorites()
        case .setSource(let source): setSource(source)
        case .rotate(let degrees): rotate(degrees)
        case .zoom(let delta): zoom(delta)
        case .fit: fit()
        case .pan(let offset): pan(offset)
        case .selectDay(let key): selectDay(key)
        case .openGroup(let id): openGroup(id)
        case .consumeLibraryFocus: state.libraryFocusGroupId = nil
        case .decide(let decision): decide(decision)
        case .chooseTemplate(let id): chooseTemplate(id)
        case .undo: undo()
        case .openTrashManifest: openTrashManifest()
        case .toggleTrashPhoto(let id): toggleTrashPhoto(id)
        case .toggleTrashGroup(let id): toggleTrashGroup(id)
        case .trashRequestConfirm: requestTrashConfirm()
        case .trashBackToManifest: backToTrashManifest()
        case .trashConfirmSubmit: submitTrashConfirm()
        case .trashClearDeleteMark(let id): clearTrashDeleteMark(id)
        case .trashClearSelectedMarks: clearSelectedTrashMarks()
        case .trashClearConflictMark(let id): clearTrashConflictMark(id)
        case .trashReturnToPreview(let id): returnToPreviewFromTrash(id)
        case .trashDismissResult: dismissTrashResult()
        case .trashRestoreFiles: restoreTrashFiles()
        case .windowClosed: windowClosed()
        case .windowReopened: windowReopened()
        }
    }

    func image(for request: displayRequest) async throws -> displayImage {
        guard let session else {
            throw imageServiceError.invalidRequest("当前没有已接受的图库")
        }
        let library = session.library
        guard request.revision == library.revision else {
            throw imageServiceError.invalidRequest("请求的清单版本与已接受图库不一致")
        }
        guard let photo = state.photosById[request.photoId],
              photo.libraryId == library.manifest.libraryId else {
            throw imageServiceError.invalidRequest("请求的照片不属于当前图库")
        }
        while state.trash?.blocksImageRequests == true {
            try await Task.sleep(for: .milliseconds(30))
        }
        try Task.checkCancellation()
        guard state.library?.revision == request.revision,
              self.session?.library.revision == request.revision,
              state.photosById[request.photoId] != nil else {
            throw CancellationError()
        }
        activeImageRequests += 1
        defer { activeImageRequests -= 1 }
        let image: displayImage
        do {
            image = try await images.image(for: request, photo: photo, library: library)
        } catch let failure as libraryFailure {
            registerInputChanges(failure.inputChanges)
            throw failure
        }
        #if appFlowCheck
        await checkHooks.beforeImageDelivery?(request)
        #endif
        try Task.checkCancellation()
        let requestedName = selectedName(photo, source: request.source)
        guard state.library?.revision == request.revision, self.session?.library.revision == request.revision else {
            throw imageServiceError.invalidated(photoId: request.photoId, relativeName: requestedName)
        }
        if state.invalidInputs.contains(.root) {
            throw imageServiceError.invalidated(photoId: request.photoId, relativeName: requestedName)
        }
        if let file = deliveredFile(photo, source: image.source),
           isInvalidated(file: file, photoId: photo.id, revision: request.revision) {
            throw imageServiceError.invalidated(photoId: request.photoId, relativeName: file.relativeName)
        }
        return image
    }

    private func selectedFile(_ photo: photoAsset, source: displaySource) -> sourceFile? {
        let wanted: fileKind = source == .raw ? .raw : .jpeg
        return photo.files.first { $0.kind == wanted } ?? photo.files.first
    }

    private func selectedName(_ photo: photoAsset, source: displaySource) -> String {
        selectedFile(photo, source: source)?.relativeName ?? photo.sample?.url.lastPathComponent ?? ""
    }

    private func deliveredFile(_ photo: photoAsset, source: sourceKind) -> sourceFile? {
        switch source {
        case .jpeg: return photo.files.first { $0.kind != .raw }
        case .rawPreview, .rawDecode: return photo.files.first { $0.kind == .raw }
        }
    }

    private func isInvalidated(file: sourceFile, photoId: String, revision: UUID) -> Bool {
        if state.invalidInputs.contains(.source(photoId: photoId, relativeName: file.relativeName,
                                                contentVersion: file.contentVersion)) {
            return true
        }
        return images.isInvalid(revision: revision, photoId: photoId, relativeName: file.relativeName,
                                contentVersion: file.contentVersion)
    }

    private var isBusy: Bool {
        if let candidate, candidate.isBusy { return true }
        return session?.isAnalyzing == true
    }

    private func canStartCandidate(reimport: Bool = false) -> Bool {
        guard !isBusy, state.dialog == nil else { return false }
        switch state.route {
        case .home, .preview, .groups, .review: return true
        case .failure: return reimport
        case .buffer, .analysis: return false
        }
    }

    private var previewOrder: [String] { state.manifest?.photos.map(\.id) ?? [] }

    private func currentLocator() -> sessionLocator {
        sessionLocator(route: state.route, dayKey: state.selectedDayKey,
                       groupId: state.selectedGroupId, viewer: state.viewer)
    }

    private func beginCandidate(phase: candidatePhase) -> UUID {
        let importId = UUID()
        candidate = candidateSession(importId: importId, origin: currentLocator(), phase: phase,
                                     manifest: nil, confirmedMode: nil)
        return importId
    }

    private func openFolder(directory: URL?, reimport: Bool = false) {
        guard canStartCandidate(reimport: reimport) else { return }
        let importId = beginCandidate(phase: .choosing)
        guard let directory else {
            presentFolderPanel(importId: importId, directory: nil)
            return
        }
        candidateTask = Task { [weak self] in
            let location = await Self.availableDirectory(directory)
            guard let self, !Task.isCancelled, candidate?.importId == importId else { return }
            candidateTask = nil
            presentFolderPanel(importId: importId, directory: location)
        }
    }

    private nonisolated static func availableDirectory(_ directory: URL) async -> URL {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return directory
        }
        return directory.deletingLastPathComponent()
    }

    private func presentFolderPanel(importId: UUID, directory: URL?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.message = "选择照片文件夹"
        panel.prompt = "选择"
        if let directory { panel.directoryURL = directory }
        self.panel = panel
        panel.begin { [weak self, weak panel] response in
            Task { @MainActor [weak self] in
                self?.panelFinished(importId: importId, response: response, url: panel?.url)
            }
        }
    }

    private func panelFinished(importId: UUID, response: NSApplication.ModalResponse, url: URL?) {
        guard candidate?.importId == importId, candidate?.phase == .choosing else { return }
        panel = nil
        guard response == .OK, let url else {
            cancelCandidate(notice: nil)
            return
        }
        startScan(importId: importId, directory: url)
    }

    private func openDirectory(_ url: URL) {
        guard canStartCandidate() else { return }
        let importId = beginCandidate(phase: .scanning)
        startScan(importId: importId, directory: url)
    }

    func importDrop(_ load: @escaping @MainActor () async throws -> URL) {
        guard canStartCandidate() else { return }
        let importId = beginCandidate(phase: .loading)
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let url = try await load()
                guard candidate?.importId == importId, candidate?.phase == .loading else { return }
                startScan(importId: importId, directory: url)
            } catch is CancellationError {
                return
            } catch {
                finishCandidate(importId: importId, notice: describe(error))
            }
        }
        candidateTask = task
    }

    private func openSample(_ id: String) {
        guard canStartCandidate() else { return }
        if let session, session.library.manifest.sampleId == id {
            state.route = .home
            state.dialog = .mode(.current(libraryId: session.library.manifest.libraryId,
                                          revision: session.library.revision, dialogId: UUID()))
            return
        }
        let importId = beginCandidate(phase: .loading)
        let root = resourceRoot
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let manifest = try await coordinator.withLease(requestId: importId, kind: .scan, key: nil, bytes: 0) {
                    try await sampleLibraryLoader.load(id: id, resourceRoot: root)
                }
                guard candidate?.importId == importId, candidate?.phase == .loading else { return }
                presentCandidate(importId: importId, manifest: manifest)
            } catch is CancellationError {
                return
            } catch {
                finishCandidate(importId: importId, notice: describe(error))
            }
        }
        candidateTask = task
    }

    private func startScan(importId: UUID, directory: URL) {
        guard candidate?.importId == importId else { return }
        candidate?.phase = .scanning
        state.progress = workProgress(title: "正在读取文件夹", detail: "已读取 0 项", fraction: nil)
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let onProgress = fileProgressHandler { [weak self] done, total in
                    self?.scanProgress(importId: importId, done: done, total: total)
                }
                let manifest = try await coordinator.withLease(requestId: importId, kind: .scan, key: nil, bytes: 0) {
                    try await folderScanner.scan(directory: directory, importId: importId, onProgress: onProgress)
                }
                guard candidate?.importId == importId, candidate?.phase == .scanning else { return }
                state.progress = nil
                guard !manifest.photos.isEmpty else {
                    finishCandidate(importId: importId, notice: "该文件夹中没有可用的照片")
                    return
                }
                presentCandidate(importId: importId, manifest: manifest)
            } catch is CancellationError {
                return
            } catch {
                finishCandidate(importId: importId, notice: describe(error))
            }
        }
        candidateTask = task
    }

    private func presentCandidate(importId: UUID, manifest: libraryManifest) {
        guard candidate?.importId == importId else { return }
        candidate?.phase = .ready
        candidate?.manifest = manifest
        state.candidate = manifest
        state.dialog = .mode(.candidate(importId))
    }

    private func scanProgress(importId: UUID, done: Int, total: Int?) {
        guard candidate?.importId == importId, candidate?.phase == .scanning else { return }
        let detail = total.map { "已读取 \(done) / \($0) 项" } ?? "已读取 \(done) 项"
        state.progress = workProgress(title: "正在读取文件夹", detail: detail, fraction: nil)
        #if appFlowCheck
        checkHooks.onCandidateProgress?(importId, done, total)
        #endif
    }

    private func verifyProgress(importId: UUID, done: Int, total: Int?) {
        guard candidate?.importId == importId, candidate?.phase == .verifying else { return }
        let count = total ?? 0
        let fraction = count > 0 ? min(1, max(0, Double(done) / Double(count))) : nil
        state.progress = workProgress(title: "正在复核图库文件",
                                      detail: "已复核 \(done) / \(count) 个源文件", fraction: fraction,
                                      startedAtNanoseconds: candidateVerifyStartedAt)
        #if appFlowCheck
        checkHooks.onCandidateProgress?(importId, done, total)
        #endif
    }

    private func invalidateCandidate() {
        guard let candidate else { return }
        self.candidate = nil
        state.candidate = nil
        if case .mode(.candidate) = state.dialog { state.dialog = nil }
        candidateTask?.cancel()
        candidateTask = nil
        coordinator.cancelWaits(forRequest: candidate.importId)
        panel?.cancel(nil)
        panel = nil
        state.progress = nil
    }

    private func finishCandidate(importId: UUID, notice: String?) {
        guard let candidate, candidate.importId == importId else { return }
        let origin = candidate.origin
        invalidateCandidate()
        restore(origin)
        if let notice { state.notice = notice }
    }

    private func cancelCandidate(notice: String?) {
        guard let candidate else { return }
        finishCandidate(importId: candidate.importId, notice: notice)
    }

    private func chooseMode(_ context: modeContext, _ mode: libraryMode) {
        switch context {
        case .candidate(let importId):
            guard let candidate, candidate.importId == importId, candidate.phase == .ready,
                  state.dialog == .mode(.candidate(importId)), let manifest = candidate.manifest,
                  !manifest.photos.isEmpty else { return }
            if manifest.isSample {
                accept(manifest: manifest, mode: mode, importId: importId)
            } else {
                startCandidateVerification(importId: importId, manifest: manifest, mode: mode)
            }
        case .current(let libraryId, let revision, let dialogId):
            guard let session, session.library.manifest.libraryId == libraryId,
                  session.library.revision == revision,
                  state.dialog == .mode(.current(libraryId: libraryId, revision: revision,
                                                 dialogId: dialogId)) else { return }
            state.dialog = nil
            resume(mode: mode)
        }
    }

    private func startCandidateVerification(importId: UUID, manifest: libraryManifest, mode: libraryMode) {
        guard candidate?.importId == importId, candidate?.phase == .ready else { return }
        candidate?.phase = .verifying
        candidate?.confirmedMode = mode
        let startedAt = importTrace.now()
        candidateVerifyStartedAt = startedAt
        let totalFiles = manifest.photos.reduce(0) { $0 + $1.files.count }
        state.progress = workProgress(title: "正在复核图库文件", detail: "已复核 0 个源文件", fraction: 0,
                                      startedAtNanoseconds: startedAt)
        importTrace.log("candidateVerifyStart", [("import", importId.uuidString),
                                                 ("photos", String(manifest.photos.count)),
                                                 ("files", String(totalFiles))])
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let onProgress = fileProgressHandler { [weak self] done, total in
                    self?.verifyProgress(importId: importId, done: done, total: total)
                }
                let leaseRequested = importTrace.now()
                try await coordinator.withLease(requestId: importId, kind: .verification, key: nil, bytes: 0) {
                    let leaseAcquired = importTrace.now()
                    importTrace.log("candidateVerifyLease", [("import", importId.uuidString),
                                                             ("waitMs", importTrace.elapsedMs(leaseAcquired &- leaseRequested))])
                    try await folderScanner.verify(manifest: manifest, revision: nil, operationId: importId,
                                                   onProgress: onProgress)
                }
                let finished = importTrace.now()
                candidateVerifyStartedAt = nil
                importTrace.log("candidateVerifyDone", [("import", importId.uuidString),
                                                        ("elapsedMs", importTrace.elapsedMs(finished &- startedAt)),
                                                        ("files", String(totalFiles))])
                guard candidate?.importId == importId, candidate?.phase == .verifying,
                      candidate?.confirmedMode == mode, !manifest.photos.isEmpty else { return }
                accept(manifest: manifest, mode: mode, importId: importId)
            } catch is CancellationError {
                candidateVerifyStartedAt = nil
                importTrace.log("candidateVerifyCancelled", [("import", importId.uuidString),
                                                             ("elapsedMs", importTrace.elapsedMs(importTrace.now() &- startedAt))])
                return
            } catch {
                candidateVerifyStartedAt = nil
                importTrace.log("candidateVerifyFailed", [("import", importId.uuidString),
                                                          ("elapsedMs", importTrace.elapsedMs(importTrace.now() &- startedAt)),
                                                          ("code", String((error as? libraryFailure)?.code.rawValue ?? -1))])
                finishCandidate(importId: importId, notice: describe(error))
            }
        }
        candidateTask = task
    }

    private func accept(manifest: libraryManifest, mode: libraryMode, importId: UUID) {
        endSession()
        currentImportId = importId
        let library = acceptedLibrary(manifest: manifest, revision: UUID())
        let session = librarySession(library: library)
        self.session = session
        self.candidate = nil
        candidateTask = nil
        panel = nil
        state.library = library
        state.candidate = nil
        state.dialog = nil
        state.progress = nil
        state.snapshot = nil
        state.analysisSnapshot = nil
        state.trash = nil
        state.residualPhotoIds = []
        state.filteredGroupingNote = nil
        trashTask?.cancel()
        trashTask = nil
        trashRescanTask?.cancel()
        trashRescanTask = nil
        trashControl = nil
        terminationReply = nil
        state.photosById = Dictionary(manifest.photos.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        state.selectedDayKey = nil
        state.selectedGroupId = nil
        state.reviews = reviewBook()
        state.invalidInputs = []
        state.failure = nil
        state.viewer = viewerState(photoId: manifest.photos.first?.id,
                                   index: manifest.photos.isEmpty ? nil : 0)
        session.restoreMode = .preview
        switch mode {
        case .preview:
            enter(.preview)
        case .pick:
            startAnalysis()
        }
    }

    private func endSession() {
        guard let session else { return }
        if let id = session.cancelRequest() {
            finishCancelledTrace(id)
            coordinator.cancelWaits(forRequest: id)
        }
        images.retire(revision: session.library.revision)
        self.session = nil
        currentImportId = nil
        state.library = nil
    }

    private func expectedSource(for manifest: libraryManifest) -> groupingSource {
        if manifest.isSample { return .sample }
        return options.dateOnly ? .dateOnly : .similarity
    }

    private func provider(for source: groupingSource) -> any groupingProvider {
        switch source {
        case .dateOnly: return dateOnlyGroupingProvider()
        case .sample: return sampleGroupingProvider()
        case .similarity: return similarityGroupingProvider()
        }
    }

    private func startAnalysis() {
        guard let session, !session.isAnalyzing else { return }
        let source = expectedSource(for: session.library.manifest)
        let requestId = session.begin(source: source)
        state.route = .analysis
        state.failure = nil
        state.progress = initialAnalysisProgress(session.library.manifest)
        let task = Task { [weak self] in
            guard let self else { return }
            _ = await runAnalysis(requestId: requestId, source: source)
        }
        session.attach(cancel: { task.cancel() })
    }

    private func initialAnalysisProgress(_ manifest: libraryManifest) -> workProgress {
        let total = manifest.photos.count
        return workProgress(title: "正在读取拍摄时间", detail: "已读取 0 / \(total) 张",
                            fraction: total > 0 ? 0 : nil, startedAtNanoseconds: importTrace.now())
    }

    private func analysisLog(_ event: String, _ fields: [(String, String)]) {
        guard let trace = analysisTrace else { return }
        var all: [(String, String)] = [("import", trace.importId?.uuidString ?? "-"),
                                       ("request", trace.requestId.uuidString)]
        all.append(contentsOf: fields)
        importTrace.log(event, all)
    }

    private func traceFields(_ trace: analysisTraceState) -> [(String, String)] {
        [("import", trace.importId?.uuidString ?? "-"), ("request", trace.requestId.uuidString)]
    }

    private func finishCancelledTrace(_ requestId: UUID) {
        guard let trace = analysisTrace, trace.requestId == requestId else { return }
        analysisTrace = nil
        importTrace.log("analysisCancelled", traceFields(trace) + [
            ("elapsedMs", importTrace.elapsedMs(importTrace.now() &- trace.startedAt)),
            ("progressEvents", String(trace.progressEvents))
        ])
    }

    private func cancelledWithoutReset(_ requestId: UUID) -> analysisOutcome {
        finishCancelledTrace(requestId)
        return .cancelled
    }

    private func recordAnalysisProgress(_ progress: groupingProgress, at now: UInt64) {
        guard var trace = analysisTrace, trace.requestId == progress.requestId else { return }
        if trace.firstProgress == nil {
            trace.firstProgress = now
            trace.firstSequence = progress.sequence
            analysisTrace = trace
            let wait = trace.providerStart.map { importTrace.elapsedMs(now &- $0) } ?? "-"
            analysisLog("coreEnter", [("sequence", String(progress.sequence)),
                                      ("elapsedMs", importTrace.elapsedMs(now &- trace.startedAt)),
                                      ("waitMs", wait),
                                      ("daysTotal", String(progress.daysTotal)),
                                      ("photosTotal", String(progress.photosTotal)),
                                      ("pairsTotal", String(progress.pairsTotal))])
            trace = analysisTrace ?? trace
        }
        if progress.photosDone > 0, trace.firstFeature == nil {
            trace.firstFeature = now
            analysisTrace = trace
            let fromCore = trace.firstProgress.map { importTrace.elapsedMs(now &- $0) } ?? "-"
            analysisLog("firstFeature", [("elapsedMs", importTrace.elapsedMs(now &- trace.startedAt)),
                                         ("fromCoreMs", fromCore),
                                         ("photosDone", String(progress.photosDone)),
                                         ("photosTotal", String(progress.photosTotal)),
                                         ("sequence", String(progress.sequence))])
            trace = analysisTrace ?? trace
        }
        if progress.pairsDone > 0, trace.firstPair == nil {
            trace.firstPair = now
            analysisTrace = trace
            let fromCore = trace.firstProgress.map { importTrace.elapsedMs(now &- $0) } ?? "-"
            analysisLog("firstPair", [("elapsedMs", importTrace.elapsedMs(now &- trace.startedAt)),
                                      ("fromCoreMs", fromCore),
                                      ("pairsDone", String(progress.pairsDone)),
                                      ("pairsTotal", String(progress.pairsTotal)),
                                      ("sequence", String(progress.sequence))])
            trace = analysisTrace ?? trace
        }
        trace.progressEvents += 1
        analysisTrace = trace
    }

    @discardableResult
    private func runAnalysis(requestId: UUID, source: groupingSource) async -> analysisOutcome {
        guard let session, session.isActive(requestId) else { return .cancelled }
        let library = session.library
        let manifest = library.manifest
        let provider = provider(for: source)
        let totalFiles = manifest.photos.reduce(0) { $0 + $1.files.count }
        let traceStart = importTrace.now()
        analysisTrace = analysisTraceState(importId: currentImportId, requestId: requestId, source: source,
                                           startedAt: traceStart)
        importTrace.log("analysisStart", [("import", currentImportId?.uuidString ?? "-"),
                                          ("request", requestId.uuidString),
                                          ("source", source.rawValue),
                                          ("photos", String(manifest.photos.count)),
                                          ("files", String(totalFiles))])
        do {
            var photos = manifest.photos
            let metadataStart = importTrace.now()
            analysisTrace?.metadataStart = metadataStart
            analysisLog("metadataStart", [("photos", String(photos.count)),
                                          ("files", manifest.isSample ? "0" : String(totalFiles))])
            if manifest.isSample {
                reportProgress(requestId: requestId, stage: .metadata, done: photos.count, total: photos.count)
            } else {
                let onProgress = fileProgressHandler { [weak self] done, total in
                    self?.reportProgress(requestId: requestId, stage: .metadata, done: done, total: total)
                }
                let leaseRequested = importTrace.now()
                let importId = currentImportId
                let importText = importId?.uuidString ?? "-"
                photos = try await coordinator.withLease(requestId: requestId, kind: .metadata, key: nil, bytes: 0) {
                    let leaseAcquired = importTrace.now()
                    importTrace.log("metadataLease", [("import", importText), ("request", requestId.uuidString),
                                                      ("waitMs", importTrace.elapsedMs(leaseAcquired &- leaseRequested))])
                    return try await metadataReader.enrich(library: library, requestId: requestId,
                                                           importId: importId, onProgress: onProgress)
                }
            }
            let metadataEnd = importTrace.now()
            analysisTrace?.metadataEnd = metadataEnd
            analysisLog("metadataDone", [("elapsedMs", importTrace.elapsedMs(metadataEnd &- metadataStart)),
                                         ("photos", String(photos.count)),
                                         ("files", manifest.isSample ? "0" : String(totalFiles))])
            #if appFlowCheck
            await checkHooks.onStage?(.metadata, requestId)
            #endif
            guard session.isActive(requestId) else { return cancelledWithoutReset(requestId) }

            if manifest.root != nil {
                let verifyStart = importTrace.now()
                analysisTrace?.preVerifyStart = verifyStart
                state.progress = workProgress(title: "正在复核图库文件",
                                              detail: "已复核 0 / \(totalFiles) 个源文件", fraction: 0,
                                              startedAtNanoseconds: verifyStart)
                analysisLog("preVerifyStart", [("files", String(totalFiles))])
                try await verifyAccepted(library: library, requestId: requestId, stage: .verification)
                let verifyEnd = importTrace.now()
                analysisTrace?.preVerifyEnd = verifyEnd
                analysisLog("preVerifyDone", [("elapsedMs", importTrace.elapsedMs(verifyEnd &- verifyStart))])
            }
            #if appFlowCheck
            await checkHooks.onStage?(.verification, requestId)
            #endif
            guard session.isActive(requestId) else { return cancelledWithoutReset(requestId) }

            var request = groupingRequest(requestId: requestId, libraryId: manifest.libraryId,
                                          manifestRevision: library.revision, rootIdentity: manifest.root,
                                          photos: photos)
            #if appFlowCheck
            if let derive = checkHooks.deriveRequest { request = try await derive(request) }
            defer { similarityBridge.discardCheckRequest(requestId) }
            await checkHooks.onStage?(.beforeProvider, requestId)
            #endif
            try groupingValidator.validate(request: request, library: library, expectedSource: source)
            let providerStart = importTrace.now()
            analysisTrace?.providerStart = providerStart
            state.progress = workProgress(title: "正在准备相似度分析",
                                          detail: "正在准备分析参数与资源", fraction: nil,
                                          startedAtNanoseconds: providerStart)
            analysisLog("providerSubmit", [("provider", source.rawValue),
                                           ("photos", String(request.photos.count))])
            let onProgress = groupingProgressHandler { [weak self] progress in
                self?.acceptProgress(progress)
            }
            let snapshot = try await provider.analyze(request: request, onProgress: onProgress)
            let providerReturn = importTrace.now()
            analysisTrace?.providerReturn = providerReturn
            analysisLog("providerReturn", [("elapsedMs", importTrace.elapsedMs(providerReturn &- providerStart))])
            #if appFlowCheck
            await checkHooks.onStage?(.afterProvider, requestId)
            #endif
            guard session.isActive(requestId) else { return cancelledWithoutReset(requestId) }

            if manifest.root != nil {
                let validationStart = importTrace.now()
                analysisTrace?.validationStart = validationStart
                state.progress = workProgress(title: "正在校验分组结果",
                                              detail: "已复核 0 / \(totalFiles) 个源文件", fraction: 0,
                                              startedAtNanoseconds: validationStart)
                analysisLog("validationStart", [("files", String(totalFiles))])
                try await verifyAccepted(library: library, requestId: requestId, stage: .validation)
                let validationEnd = importTrace.now()
                analysisTrace?.validationEnd = validationEnd
                analysisLog("validationDone", [("elapsedMs", importTrace.elapsedMs(validationEnd &- validationStart))])
            }
            var published = snapshot
            var finalRequest = request
            #if appFlowCheck
            if let derive = checkHooks.deriveResult { (finalRequest, published) = try await derive(request, snapshot) }
            await checkHooks.onStage?(.beforePublish, requestId)
            #endif
            try groupingValidator.validate(snapshot: published, request: finalRequest, library: library,
                                           expectedSource: source)
            return try commit(snapshot: published, request: finalRequest, requestId: requestId)
        } catch is CancellationError {
            return cancelAnalysis(requestId: requestId)
        } catch let failure as libraryFailure {
            #if appFlowCheck
            await checkHooks.beforeFailureDelivery?(requestId, failure)
            #endif
            return handleFailure(failure, requestId: requestId)
        } catch {
            return handleFailure(libraryFailure(code: .unreadable, message: describe(error), inputChanges: []),
                                 requestId: requestId)
        }
    }

    private func verifyAccepted(library: acceptedLibrary, requestId: UUID,
                                stage: groupingProgress.stageKind) async throws {
        let manifest = library.manifest
        let onProgress = fileProgressHandler { [weak self] done, total in
            self?.reportProgress(requestId: requestId, stage: stage, done: done, total: total)
        }
        let leaseRequested = importTrace.now()
        let event = stage == .verification ? "preVerifyLease" : "validationLease"
        let importText = analysisTrace?.importId?.uuidString ?? "-"
        try await coordinator.withLease(requestId: requestId, kind: .verification, key: nil, bytes: 0) {
            let leaseAcquired = importTrace.now()
            importTrace.log(event, [("import", importText), ("request", requestId.uuidString),
                                    ("waitMs", importTrace.elapsedMs(leaseAcquired &- leaseRequested))])
            try await folderScanner.verify(manifest: manifest, revision: library.revision, operationId: requestId,
                                           onProgress: onProgress)
        }
    }

    private func reportProgress(requestId: UUID, stage: groupingProgress.stageKind, done: Int, total: Int?) {
        guard let session, session.isActive(requestId) else { return }
        let progress = groupingProgress(requestId: requestId,
                                        libraryId: session.library.manifest.libraryId,
                                        manifestRevision: session.library.revision,
                                        stage: stage, sequence: session.nextSequence(),
                                        daysTotal: 0, daysDone: 0,
                                        photosTotal: UInt64(max(total ?? 0, 0)),
                                        photosDone: UInt64(max(done, 0)),
                                        pairsTotal: 0, pairsDone: 0)
        acceptProgress(progress)
    }

    private func acceptProgress(_ progress: groupingProgress) {
        guard let session, session.isActive(progress.requestId),
              progress.libraryId == session.library.manifest.libraryId,
              progress.manifestRevision == session.library.revision,
              session.admit(progress) else { return }
        let now = importTrace.now()
        if progress.stage == .analysis {
            recordAnalysisProgress(progress, at: now)
        }
        state.progress = work(for: progress)
        #if appFlowCheck
        checkHooks.onProgress?(progress)
        #endif
    }

    private func work(for progress: groupingProgress) -> workProgress {
        func fraction(_ done: UInt64, _ total: UInt64) -> Double? {
            guard total > 0 else { return nil }
            return min(1, max(0, Double(done) / Double(total)))
        }
        func countText(_ value: UInt64) -> String {
            let text = String(value)
            guard text.count > 3 else { return text }
            var result = ""
            let characters = Array(text)
            for (index, character) in characters.enumerated() {
                if index > 0, (characters.count - index) % 3 == 0 { result.append(",") }
                result.append(character)
            }
            return result
        }
        switch progress.stage {
        case .metadata:
            return workProgress(title: "正在读取拍摄时间",
                                detail: "已读取 \(progress.photosDone) / \(progress.photosTotal) 张",
                                fraction: fraction(progress.photosDone, progress.photosTotal),
                                startedAtNanoseconds: analysisTrace?.metadataStart)
        case .verification:
            return workProgress(title: "正在复核图库文件",
                                detail: "已复核 \(progress.photosDone) / \(progress.photosTotal) 个源文件",
                                fraction: fraction(progress.photosDone, progress.photosTotal),
                                startedAtNanoseconds: analysisTrace?.preVerifyStart)
        case .analysis:
            let photoDetail = "\(countText(progress.photosDone)) / \(countText(progress.photosTotal))"
            var rows = [workProgressRow(title: "提取特征", detail: photoDetail,
                                        fraction: fraction(progress.photosDone, progress.photosTotal))]
            var parts = ["提取特征 \(photoDetail)"]
            if progress.comparedPairsTotal > 0 || progress.comparedPairsDone > 0 || progress.skippedPairs > 0 {
                let comparedDetail: String
                let comparedFraction: Double?
                if progress.comparedPairsTotal > 0 {
                    comparedDetail = "\(countText(progress.comparedPairsDone)) / \(countText(progress.comparedPairsTotal))"
                    comparedFraction = fraction(progress.comparedPairsDone, progress.comparedPairsTotal)
                } else {
                    comparedDetail = "已比较 \(countText(progress.comparedPairsDone)) 对"
                    comparedFraction = nil
                }
                rows.append(workProgressRow(title: "候选精比较", detail: comparedDetail,
                                            fraction: comparedFraction))
                parts.append("候选精比较 \(comparedDetail)")
                if progress.skippedPairs > 0 {
                    rows.append(workProgressRow(title: "跳过照片对", detail: countText(progress.skippedPairs), fraction: nil))
                    parts.append("跳过 \(countText(progress.skippedPairs))")
                }
            } else if progress.pairsDone > 0, progress.pairsTotal > 0 {
                let pairDetail = "\(countText(progress.pairsDone)) / \(countText(progress.pairsTotal))"
                rows.append(workProgressRow(title: "比较照片对", detail: pairDetail,
                                            fraction: fraction(progress.pairsDone, progress.pairsTotal)))
                parts.append("比较照片对 \(pairDetail)")
            }
            let dayDetail = "\(countText(progress.daysDone)) / \(countText(progress.daysTotal)) 天"
            rows.append(workProgressRow(title: "已完成分组", detail: dayDetail, fraction: nil))
            parts.append("已完成分组 \(dayDetail)")
            return workProgress(title: "正在分析相似照片", detail: parts.joined(separator: " · "),
                                fraction: nil, rows: rows, startedAtNanoseconds: analysisTrace?.providerStart)
        case .validation:
            return workProgress(title: "正在校验分组结果",
                                detail: "已复核 \(progress.photosDone) / \(progress.photosTotal) 个源文件",
                                fraction: fraction(progress.photosDone, progress.photosTotal),
                                startedAtNanoseconds: analysisTrace?.validationStart)
        }
    }

    private func commit(snapshot: groupingSnapshot, request: groupingRequest,
                        requestId: UUID) throws -> analysisOutcome {
        guard let session, session.isActive(requestId),
              state.library?.revision == session.library.revision else {
            return cancelledWithoutReset(requestId)
        }
        let library = session.library
        let manifest = library.manifest
        guard request.rootIdentity == manifest.root else {
            throw libraryFailure(code: .invalid, message: "请求根目录身份与已接受清单不一致", inputChanges: [])
        }
        guard state.invalidInputs.isEmpty else {
            throw libraryFailure(code: .changed, message: "输入已变化，请重新导入", inputChanges: [])
        }
        var book = state.reviews
        reviewEngine.reconcile(old: state.snapshot, new: snapshot, book: &book)
        state.reviews = book
        state.snapshot = snapshot
        state.analysisSnapshot = snapshot
        state.residualPhotoIds = []
        state.filteredGroupingNote = nil
        #if similarityIntegration && !appFlowCheck
        print("request=\(requestId) provider=\(snapshot.source.rawValue) photos=\(request.photos.count)")
        #endif
        state.photosById = Dictionary(request.photos.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        session.endRequest()
        state.progress = nil
        state.failure = nil
        if case .analysis = state.route { enter(.groups) }
        if case .failure = state.route { enter(.groups) }
        resolveSelection()
        let publishedAt = importTrace.now()
        if let trace = analysisTrace, trace.requestId == requestId {
            func span(_ start: UInt64?, _ end: UInt64?) -> String {
                guard let start, let end else { return "-" }
                return importTrace.elapsedMs(end &- start)
            }
            importTrace.log("publish", traceFields(trace) + [
                ("elapsedMs", importTrace.elapsedMs(publishedAt &- trace.startedAt)),
                ("metadataMs", span(trace.metadataStart, trace.metadataEnd)),
                ("preVerifyMs", span(trace.preVerifyStart, trace.preVerifyEnd)),
                ("providerMs", span(trace.providerStart, trace.providerReturn)),
                ("validationMs", span(trace.validationStart, trace.validationEnd)),
                ("firstFeatureMs", trace.firstFeature.map { importTrace.elapsedMs($0 &- trace.startedAt) } ?? "-"),
                ("firstPairMs", trace.firstPair.map { importTrace.elapsedMs($0 &- trace.startedAt) } ?? "-"),
                ("photos", String(request.photos.count)),
                ("days", String(snapshot.days.count)),
                ("progressEvents", String(trace.progressEvents))
            ])
        }
        analysisTrace = nil
        return .published(snapshot)
    }

    /// 已确认的输入变化先于取消交付：同一 revision 已取消请求的通知仍须登记
    private func handleFailure(_ failure: libraryFailure, requestId: UUID) -> analysisOutcome {
        if let trace = analysisTrace, trace.requestId == requestId {
            importTrace.log("analysisFailure", traceFields(trace) + [
                ("code", String(failure.code.rawValue)),
                ("elapsedMs", importTrace.elapsedMs(importTrace.now() &- trace.startedAt)),
                ("changes", String(failure.inputChanges.count)),
                ("progressEvents", String(trace.progressEvents))
            ])
            analysisTrace = nil
        }
        registerInputChanges(failure.inputChanges)
        guard let session, session.isActive(requestId) else { return .cancelled }
        session.endRequest()
        state.progress = nil
        state.failure = failure
        state.route = .failure
        return .failed(failure)
    }

    @discardableResult
    private func cancelAnalysis(requestId: UUID) -> analysisOutcome {
        finishCancelledTrace(requestId)
        guard let session, session.isActive(requestId) else { return .cancelled }
        _ = session.cancelRequest()
        coordinator.cancelWaits(forRequest: requestId)
        state.progress = nil
        state.route = .home
        state.dialog = .mode(.current(libraryId: session.library.manifest.libraryId,
                                      revision: session.library.revision, dialogId: UUID()))
        return .cancelled
    }

    private func registerInputChanges(_ changes: [inputChange]) {
        guard let session, !changes.isEmpty else { return }
        let library = session.library
        let manifest = library.manifest
        var accepted: [inputChange] = []
        for change in changes {
            guard change.libraryId == manifest.libraryId, change.manifestRevision == library.revision,
                  change.root == manifest.root else { continue }
            switch change.scope {
            case .root:
                accepted.append(change)
            case .source(let photoId, let relativeName, let contentVersion):
                let known = manifest.photos.contains { photo in
                    photo.id == photoId && photo.files.contains { file in
                        file.relativeName == relativeName && file.contentVersion == contentVersion
                    }
                }
                guard known else { continue }
                accepted.append(change)
            }
        }
        guard !accepted.isEmpty else { return }
        for change in accepted { state.invalidInputs.insert(change.scope) }
        images.invalidate(accepted)
    }

    private var validSnapshot: groupingSnapshot? {
        guard let session, let snapshot = state.snapshot,
              snapshot.libraryId == session.library.manifest.libraryId,
              snapshot.manifestRevision == session.library.revision else { return nil }
        return snapshot
    }

    private func enter(_ route: appRoute) {
        state.route = route
        switch route {
        case .preview: session?.restoreMode = .preview
        case .groups, .review, .buffer: session?.restoreMode = .pick
        case .home, .analysis, .failure: break
        }
    }

    private func resolvedRoute(for route: appRoute) -> appRoute {
        guard session != nil else { return .home }
        switch route {
        case .home: return .home
        case .analysis, .failure:
            if validSnapshot != nil, session?.restoreMode == .pick { return .groups }
            return .preview
        case .preview, .groups, .review, .buffer:
            return route
        }
    }

    private func resolveSelection() {
        guard session != nil else { return }
        guard let snapshot = validSnapshot else {
            state.selectedDayKey = nil
            state.selectedGroupId = nil
            switch state.route {
            case .groups, .review, .buffer: enter(.preview)
            default: break
            }
            syncViewer()
            return
        }
        if !snapshot.days.contains(where: { $0.dayKey == state.selectedDayKey }) {
            state.selectedDayKey = snapshot.days.first?.dayKey
        }
        if let groupId = state.selectedGroupId,
           state.day?.groups.contains(where: { $0.groupId == groupId }) != true {
            state.selectedGroupId = nil
        }
        switch state.route {
        case .review, .buffer:
            guard let group = state.group else {
                enter(.groups)
                break
            }
            enter(state.reviews.pending(in: group).isEmpty ? .buffer : .review)
        default:
            break
        }
        syncViewer()
    }

    private func syncViewer() {
        var viewer = state.viewer
        reviewEngine.syncViewer(order: previewOrder, viewer: &viewer, book: state.reviews)
        state.viewer = viewer
    }

    private func resetZoom() {
        state.viewer.zoom = 1
        state.viewer.pan = .zero
    }

    private func restore(_ locator: sessionLocator) {
        guard session != nil else {
            state.route = .home
            state.selectedDayKey = nil
            state.selectedGroupId = nil
            return
        }
        state.viewer = locator.viewer
        state.selectedDayKey = locator.dayKey
        state.selectedGroupId = locator.groupId
        state.route = locator.route
        resolveSelection()
    }

    private func resume(mode: libraryMode) {
        guard session != nil else { return }
        switch mode {
        case .preview:
            enter(.preview)
            resolveSelection()
            resetZoom()
        case .pick:
            if validSnapshot != nil {
                enter(.groups)
                resolveSelection()
            } else {
                startAnalysis()
            }
        }
    }

    private func resumeLibrary() {
        guard session != nil, !isBusy, state.dialog == nil else { return }
        if case .home = state.route {} else { return }
        enter(resolvedRoute(for: .analysis))
        resolveSelection()
    }

    private func switchMode(_ mode: libraryMode) {
        guard session != nil else { return }
        switch state.route {
        case .preview, .groups, .review, .buffer: break
        case .home, .analysis, .failure: return
        }
        resume(mode: mode)
    }

    private func back() {
        switch state.route {
        case .review, .buffer:
            let groupId = state.selectedGroupId
            enter(.groups)
            resolveSelection()
            if let groupId, state.selectedGroupId == groupId {
                state.libraryFocusGroupId = groupId
            }
        case .groups, .preview:
            enter(.home)
        case .failure:
            enter(resolvedRoute(for: .failure))
            resolveSelection()
        case .home, .analysis:
            break
        }
    }

    private func retry() {
        guard session != nil, !isBusy else { return }
        if case .failure = state.route {} else { return }
        startAnalysis()
    }

    private func reimport() {
        guard session != nil, !isBusy, state.dialog == nil else { return }
        if case .failure = state.route {} else { return }
        let directory = session?.library.manifest.root.map { URL(fileURLWithPath: $0.path, isDirectory: true) }
        openFolder(directory: directory, reimport: true)
    }

    private func help() {
        guard state.dialog == nil else { return }
        if case .buffer = state.route { return }
        state.dialog = .shortcuts
    }

    private func dismissDialog() {
        switch state.dialog {
        case .mode(.candidate):
            cancelCandidate(notice: nil)
        case .trashManifest, .trashConfirm:
            guard !isTrashExecuting else { return }
            state.dialog = nil
            state.trash = nil
        case .trashResult:
            dismissTrashResult()
        case .trashExecuting:
            return
        case .mode(.current), .shortcuts, .template, nil:
            state.dialog = nil
        }
    }

    private func cancel() {
        if candidate != nil {
            cancelCandidate(notice: nil)
            return
        }
        if let session, let requestId = session.requestId {
            cancelAnalysis(requestId: requestId)
            return
        }
        if state.dialog != nil { dismissDialog() }
    }

    private func selectPhoto(_ id: String) {
        if case .preview = state.route {} else { return }
        let ids = state.previewIds
        guard let index = ids.firstIndex(of: id) else { return }
        state.viewer.photoId = id
        state.viewer.index = index
        resetZoom()
    }

    private func movePhoto(_ step: Int) {
        if case .preview = state.route {} else { return }
        let ids = state.previewIds
        guard let current = state.viewer.photoId, let index = ids.firstIndex(of: current) else { return }
        let target = index + step
        guard ids.indices.contains(target) else { return }
        state.viewer.photoId = ids[target]
        state.viewer.index = target
        resetZoom()
    }

    private func toggleLike() {
        if case .preview = state.route {} else { return }
        guard let id = state.viewer.photoId, state.photosById[id] != nil else { return }
        var viewer = state.viewer
        var book = state.reviews
        reviewEngine.toggleLike(photoId: id, order: previewOrder, viewer: &viewer, book: &book)
        state.viewer = viewer
        state.reviews = book
    }

    private func toggleFavorites() {
        if case .preview = state.route {} else { return }
        var viewer = state.viewer
        reviewEngine.setFavoritesOnly(!viewer.favoritesOnly, order: previewOrder, viewer: &viewer,
                                      book: state.reviews)
        state.viewer = viewer
    }

    private func setSource(_ source: displaySource) {
        switch state.route {
        case .preview, .review: break
        case .home, .groups, .buffer, .analysis, .failure: return
        }
        state.viewer.source = source
    }

    private func rotate(_ degrees: Int) {
        switch state.route {
        case .preview, .review: break
        case .home, .groups, .buffer, .analysis, .failure: return
        }
        if case .preview = state.route {
            guard let id = state.viewer.photoId, state.photosById[id] != nil else { return }
            var photo = state.reviews.photo(id)
            photo.rotation = normalizedRotation(photo.rotation + degrees)
            state.reviews.photos[id] = photo
        } else if state.isComparing, let group = state.group {
            var groupState = state.reviews.group(group.groupId)
            groupState.rotation = normalizedRotation(groupState.rotation + degrees)
            state.reviews.groups[group.groupId] = groupState
        } else if let id = state.pendingIds.first {
            var photo = state.reviews.photo(id)
            photo.rotation = normalizedRotation(photo.rotation + degrees)
            state.reviews.photos[id] = photo
        } else {
            return
        }
        resetZoom()
    }

    private func normalizedRotation(_ degrees: Int) -> Int {
        let value = degrees % 360
        return value < 0 ? value + 360 : value
    }

    private func zoom(_ delta: Double) {
        switch state.route {
        case .preview, .review: break
        case .home, .groups, .buffer, .analysis, .failure: return
        }
        let next = min(5, max(1, state.viewer.zoom + delta))
        guard next != state.viewer.zoom else { return }
        state.viewer.zoom = next
        if next <= 1 { state.viewer.pan = .zero }
    }

    private func fit() {
        switch state.route {
        case .preview, .review: break
        case .home, .groups, .buffer, .analysis, .failure: return
        }
        resetZoom()
    }

    private func pan(_ offset: CGSize) {
        switch state.route {
        case .preview, .review: break
        case .home, .groups, .buffer, .analysis, .failure: return
        }
        state.viewer.pan = offset
    }

    private func selectDay(_ key: String) {
        if case .groups = state.route {} else { return }
        guard validSnapshot?.days.contains(where: { $0.dayKey == key }) == true else { return }
        state.selectedDayKey = key
        state.selectedGroupId = nil
        state.libraryFocusGroupId = nil
    }

    private func openGroup(_ groupId: String) {
        switch state.route {
        case .groups, .review, .buffer: break
        case .home, .preview, .analysis, .failure: return
        }
        guard let snapshot = validSnapshot,
              let day = snapshot.days.first(where: { $0.groups.contains { $0.groupId == groupId } }),
              let group = day.groups.first(where: { $0.groupId == groupId }) else { return }
        state.selectedDayKey = day.dayKey
        state.selectedGroupId = groupId
        state.libraryFocusGroupId = nil
        enter(state.reviews.pending(in: group).isEmpty ? .buffer : .review)
        resetZoom()
    }

    private func decide(_ decision: reviewDecision) {
        if case .review = state.route {} else { return }
        guard let group = state.group else { return }
        let queue = state.reviews.pending(in: group)
        guard !queue.isEmpty else { return }
        if group.kind == .similar, queue.count > 2, decision == .keepBoth {
            state.dialog = .template(left: queue[0], right: queue[1])
            return
        }
        applyDecision(decision, templateId: nil, group: group)
    }

    private func chooseTemplate(_ id: String) {
        guard case .template(let left, let right) = state.dialog, id == left || id == right else { return }
        if case .review = state.route {} else { return }
        guard let group = state.group, Array(state.pendingIds.prefix(2)) == [left, right] else { return }
        state.dialog = nil
        applyDecision(.keepBoth, templateId: id, group: group)
    }

    private func applyDecision(_ decision: reviewDecision, templateId: String?, group: reviewGroup) {
        var viewer = state.viewer
        var book = state.reviews
        guard reviewEngine.apply(decision, group: group, templateId: templateId, order: previewOrder,
                                 viewer: &viewer, book: &book) else { return }
        state.viewer = viewer
        state.reviews = book
        if book.pending(in: group).isEmpty { enter(.buffer) }
        resetZoom()
    }

    private func undo() {
        switch state.route {
        case .review, .buffer: break
        case .home, .preview, .groups, .analysis, .failure: return
        }
        guard let group = state.group else { return }
        var viewer = state.viewer
        var book = state.reviews
        guard reviewEngine.undo(group: group, order: previewOrder, viewer: &viewer, book: &book) else { return }
        state.viewer = viewer
        state.reviews = book
        if case .buffer = state.route, !book.pending(in: group).isEmpty {
            enter(.review)
        }
        resetZoom()
    }

    // MARK: - 当日待删除清单与移入废纸篓

    private func openTrashManifest() {
        guard state.dialog == nil, !isBusy, let session, let dayKey = state.selectedDayKey,
              let library = state.library, session.library.revision == library.revision else { return }
        if library.manifest.isSample {
            state.notice = "示例图库只演示待删除标记，不会移动文件"
            return
        }
        if !state.invalidInputs.isEmpty {
            state.notice = "输入已变化，请重新导入或核对后再处理"
            return
        }
        guard library.manifest.root != nil, validSnapshot != nil, state.day != nil else { return }
        buildTrashManifest(dayKey: dayKey, notice: nil)
    }

    private func buildTrashManifest(dayKey: String, notice: String?) {
        guard let session, let library = state.library, session.library.revision == library.revision,
              let root = library.manifest.root, let snapshot = validSnapshot,
              let day = snapshot.days.first(where: { $0.dayKey == dayKey }) else {
            if state.trash != nil {
                state.trash = nil
                state.dialog = nil
            }
            if let notice { state.notice = notice }
            return
        }
        var byPhoto: [String: trashCandidate] = [:]
        var groups: [trashGroupEntry] = []
        let similarIndex = Dictionary(uniqueKeysWithValues: day.similarGroups.enumerated().map {
            ($0.element.groupId, $0.offset + 1)
        })
        for group in day.groups {
            let title: String
            if group.kind == .normal {
                title = "正常照片"
            } else {
                title = String(format: "相似组 %02d", similarIndex[group.groupId] ?? 0)
            }
            let counts = state.reviews.counts(for: group.memberIds)
            let completed = counts.pending == 0
            var selectable: [String] = []
            for id in group.memberIds {
                let review = state.reviews.photo(id)
                guard review.disposition == .deleted, let photo = state.photosById[id],
                      photo.libraryId == library.manifest.libraryId, !photo.files.isEmpty else { continue }
                let candidate = trashCandidate(photoId: id, groupId: group.groupId, groupTitle: title,
                                               photo: photo, files: photo.files, expectedState: review,
                                               isConflict: review.liked,
                                               isResidual: state.residualPhotoIds.contains(id))
                byPhoto[id] = candidate
                if !review.liked { selectable.append(id) }
            }
            if !selectable.isEmpty {
                groups.append(trashGroupEntry(id: group.groupId, kind: group.kind, title: title,
                                              completed: completed, photoIds: selectable))
            }
        }
        let order = day.orderedIds.filter { byPhoto[$0] != nil }
        let candidates = order.compactMap { byPhoto[$0] }.filter { !$0.isConflict }
        let conflicts = order.compactMap { byPhoto[$0] }.filter { $0.isConflict }
        guard !candidates.isEmpty || !conflicts.isEmpty else {
            if state.trash != nil {
                state.trash = nil
                state.dialog = nil
            }
            state.notice = notice ?? "当前日期没有已标记待删除的照片"
            return
        }
        let manifest = trashManifest(id: UUID(), operationId: UUID(), libraryId: library.manifest.libraryId,
                                     root: root, manifestRevision: library.revision, dayKey: day.dayKey,
                                     directoryPath: root.path, directoryName: library.manifest.name,
                                     groups: groups, candidates: candidates, conflicts: conflicts,
                                     candidateOrder: order, selectableIds: Set(candidates.map(\.photoId)))
        state.trash = trashOperationState(manifest: manifest)
        state.dialog = .trashManifest(trashDialogContext(manifestId: manifest.id,
                                                         operationId: manifest.operationId))
        if let notice { state.notice = notice }
    }

    private func toggleTrashPhoto(_ id: String) {
        guard let trash = state.trash, trash.phase == .manifest,
              case .trashManifest(let context) = state.dialog,
              context.manifestId == trash.manifest.id,
              context.operationId == trash.manifest.operationId,
              trash.manifest.selectableIds.contains(id),
              !trash.manifest.conflicts.contains(where: { $0.photoId == id }) else { return }
        var selected = trash.selectedIds
        if selected.contains(id) {
            selected.remove(id)
        } else {
            selected.insert(id)
        }
        state.trash?.selectedIds = selected
    }

    private func toggleTrashGroup(_ groupId: String) {
        guard let trash = state.trash, trash.phase == .manifest,
              case .trashManifest(let context) = state.dialog,
              context.manifestId == trash.manifest.id,
              let group = trash.manifest.groups.first(where: { $0.id == groupId }) else { return }
        let ids = Set(group.photoIds).intersection(trash.manifest.selectableIds)
        guard !ids.isEmpty else { return }
        var selected = trash.selectedIds
        if ids.isSubset(of: selected) {
            selected.subtract(ids)
        } else {
            selected.formUnion(ids)
        }
        state.trash?.selectedIds = selected
    }

    private func validTrashSelection(_ trash: trashOperationState) -> Bool {
        guard !trash.selectedIds.isEmpty,
              trash.selectedIds.isSubset(of: trash.manifest.selectableIds) else { return false }
        return trash.manifest.conflicts.allSatisfy { !trash.selectedIds.contains($0.photoId) }
    }

    private func trashManifestMatchesCurrent(_ manifest: trashManifest) -> Bool {
        guard let session, let library = state.library,
              session.library.revision == library.revision,
              library.manifest.libraryId == manifest.libraryId,
              library.revision == manifest.manifestRevision,
              library.manifest.root.map({ $0 == manifest.root }) == true,
              let snapshot = validSnapshot,
              snapshot.days.contains(where: { $0.dayKey == manifest.dayKey }) else { return false }
        let currentIds = Set(snapshot.days.flatMap(\.orderedIds))
        for candidate in manifest.allCandidates {
            guard currentIds.contains(candidate.photoId),
                  let current = state.photosById[candidate.photoId],
                  current.libraryId == manifest.libraryId,
                  current.files == candidate.files else { return false }
            let review = state.reviews.photo(candidate.photoId)
            guard review.disposition == candidate.expectedState.disposition,
                  review.liked == candidate.expectedState.liked else { return false }
        }
        return true
    }

    private func requestTrashConfirm() {
        guard let trash = state.trash, trash.phase == .manifest,
              case .trashManifest(let context) = state.dialog,
              context.manifestId == trash.manifest.id,
              context.operationId == trash.manifest.operationId,
              validTrashSelection(trash) else { return }
        guard trashManifestMatchesCurrent(trash.manifest) else {
            buildTrashManifest(dayKey: trash.manifest.dayKey,
                               notice: "标记、喜欢状态或文件清单已变化，请重新核对清单")
            return
        }
        state.trash?.phase = .confirm
        state.dialog = .trashConfirm(context)
    }

    private func backToTrashManifest() {
        guard let trash = state.trash, trash.phase == .confirm,
              case .trashConfirm(let context) = state.dialog,
              context.manifestId == trash.manifest.id else { return }
        state.trash?.phase = .manifest
        state.dialog = .trashManifest(context)
    }

    private func clearTrashDeleteMark(_ photoId: String) {
        guard let trash = state.trash, trash.phase == .manifest,
              case .trashManifest(let context) = state.dialog,
              context.manifestId == trash.manifest.id,
              let candidate = trash.manifest.candidates.first(where: { $0.photoId == photoId }) else { return }
        clearTrashMark(candidate)
    }

    private func clearTrashConflictMark(_ photoId: String) {
        guard let trash = state.trash, trash.phase == .manifest,
              case .trashManifest(let context) = state.dialog,
              context.manifestId == trash.manifest.id,
              let candidate = trash.manifest.conflicts.first(where: { $0.photoId == photoId }) else { return }
        clearTrashMark(candidate)
    }

    private func clearTrashMark(_ candidate: trashCandidate) {
        guard let trash = state.trash, state.library?.revision == trash.manifest.manifestRevision else { return }
        guard reviewEngine.clearDeleteMark(photoId: candidate.photoId, book: &state.reviews) else { return }
        buildTrashManifest(dayKey: trash.manifest.dayKey,
                           notice: "已取消 \(candidate.displayName) 的删除标记，恢复为待处理")
    }

    private func clearSelectedTrashMarks() {
        guard let trash = state.trash, trash.phase == .manifest,
              case .trashManifest(let context) = state.dialog,
              context.manifestId == trash.manifest.id,
              context.operationId == trash.manifest.operationId,
              state.library?.revision == trash.manifest.manifestRevision else { return }
        let selected = trash.manifest.candidates.filter { trash.selectedIds.contains($0.photoId) }
        guard !selected.isEmpty else { return }
        var cleared = 0
        for candidate in selected where reviewEngine.clearDeleteMark(photoId: candidate.photoId,
                                                                     book: &state.reviews) {
            cleared += 1
        }
        guard cleared > 0 else { return }
        buildTrashManifest(dayKey: trash.manifest.dayKey,
                           notice: "已取消 \(cleared) 张照片的删除标记，恢复为待处理")
    }

    private func returnToPreviewFromTrash(_ photoId: String?) {
        guard state.trash != nil, !isTrashExecuting, session != nil else { return }
        state.trash = nil
        state.dialog = nil
        enter(.preview)
        resolveSelection()
        resetZoom()
        if let photoId, state.photosById[photoId] != nil {
            if !state.previewIds.contains(photoId) { state.viewer.favoritesOnly = false }
            selectPhoto(photoId)
        }
    }

    private func dismissTrashResult() {
        guard let trash = state.trash, trash.phase == .result, !isTrashExecuting else { return }
        let result = trash.result
        let restore = trash.restoreResult
        state.trash = nil
        state.dialog = nil
        guard let result else { return }
        if let restore {
            state.notice = restore.message
        } else if result.emptyLibrary {
            state.notice = "图库中的照片已全部移入废纸篓"
        } else if result.residualCount > 0 {
            state.notice = "有 \(result.residualCount) 张照片配对仅剩一个文件，待核对"
        } else if case .failed(let message) = result.publish {
            state.notice = message
        } else if result.requiresReview {
            state.notice = "检测到文件变化，请核对剩余照片"
        }
    }

    private func blockedTrashResult(_ manifest: trashManifest, selected: [trashCandidate],
                                    message: String, fileReason: String,
                                    guidance: [String]) -> trashResult {
        let files = selected.flatMap { candidate in
            candidate.files.map { file in
                trashFileResult(photoId: candidate.photoId, displayName: candidate.displayName,
                                relativeName: file.relativeName, originalURL: file.url,
                                status: .unprocessed(reason: fileReason))
            }
        }
        return trashResult(operationId: manifest.operationId, manifestId: manifest.id,
                           libraryId: manifest.libraryId, dayKey: manifest.dayKey,
                           directoryPath: manifest.directoryPath, files: files,
                           preflightFailure: message, stoppedForTermination: false,
                           publish: .notNeeded, guidance: guidance)
    }

    private func submitTrashConfirm() {
        guard !isTrashExecuting, let trash = state.trash, trash.phase == .confirm,
              !trash.startedOperation,
              case .trashConfirm(let context) = state.dialog,
              context.manifestId == trash.manifest.id,
              context.operationId == trash.manifest.operationId,
              let session, let library = state.library,
              session.library.revision == library.revision,
              library.manifest.libraryId == trash.manifest.libraryId,
              library.manifest.root.map({ $0 == trash.manifest.root }) == true,
              library.revision == trash.manifest.manifestRevision,
              validTrashSelection(trash) else { return }
        guard trashManifestMatchesCurrent(trash.manifest) else {
            buildTrashManifest(dayKey: trash.manifest.dayKey,
                               notice: "标记、喜欢状态或文件清单已变化，请重新核对清单")
            return
        }
        let selected = trash.manifest.selectedCandidates(trash.selectedIds)
        guard !selected.isEmpty, selected.allSatisfy({ !$0.isConflict }) else { return }
        let allFiles = selected.flatMap(\.files)

        if !options.trashEnabled {
            let result = blockedTrashResult(trash.manifest, selected: selected,
                                            message: "当前已关闭移入废纸篓功能，未移动任何文件",
                                            fileReason: "已关闭移入废纸篓功能",
                                            guidance: ["可继续浏览清单、标记与撤回；恢复文件操作能力后需重新扫描核对文件身份。"])
            finalizeTrashResult(result, context: context)
            return
        }
        if !state.invalidInputs.isEmpty {
            let result = blockedTrashResult(trash.manifest, selected: selected,
                                            message: "输入已变化，已停止提交；请重新导入并核对文件",
                                            fileReason: "输入已变化，未执行移动",
                                            guidance: ["请重新导入图库或到访达核对文件后再决定是否处理。"])
            finalizeTrashResult(result, context: context)
            return
        }

        let targets = selected.map { candidate in
            trashTargetPhoto(photoId: candidate.photoId, displayName: candidate.displayName,
                             files: candidate.files)
        }
        let control = trashOperationControl()
        let request = trashExecutionRequest(operationId: trash.manifest.operationId,
                                            manifestId: trash.manifest.id,
                                            libraryId: library.manifest.libraryId,
                                            root: trash.manifest.root,
                                            manifestRevision: library.revision,
                                            dayKey: trash.manifest.dayKey,
                                            directoryPath: trash.manifest.directoryPath,
                                            photos: targets, control: control)
        var next = trash
        next.startedOperation = true
        next.phase = .executing
        next.progress = trashProgressState(title: "正在核对目标文件",
                                           detail: "已选 \(selected.count) 张照片，共 \(allFiles.count) 个文件",
                                           completedFiles: 0, totalFiles: allFiles.count, fraction: 0)
        next.preDeleteLibrary = library
        next.preDeleteSnapshot = state.snapshot
        next.preDeleteReviews = state.reviews
        next.preDeletePhotosById = state.photosById
        next.preDeleteResidualPhotoIds = state.residualPhotoIds
        next.preDeleteGroupingNote = state.filteredGroupingNote
        next.preDeleteSelectedDayKey = state.selectedDayKey
        next.preDeleteSelectedGroupId = state.selectedGroupId
        state.trash = next
        state.dialog = .trashExecuting(context)
        trashControl = control
        trashTask = Task { [weak self] in
            guard let self else { return }
            await self.runTrashOperation(request: request, context: context)
        }
    }

    private func restoreTrashFiles() {
        guard !isTrashExecuting, let trash = state.trash, trash.phase == .result,
              let result = trash.result,
              case .trashResult(let context) = state.dialog,
              context.manifestId == trash.manifest.id,
              context.operationId == trash.manifest.operationId,
              let session, let library = state.library,
              session.library.revision == library.revision,
              library.manifest.libraryId == trash.manifest.libraryId,
              let root = library.manifest.root,
              root == trash.manifest.root else { return }
        let prior = trash.restoreResult?.files ?? []
        var priorByKey: [String: trashRestoreFileResult] = [:]
        for item in prior { priorByKey[item.relativeName] = item }
        var targets: [trashRestoreTarget] = []
        for file in result.movedFiles {
            if let done = priorByKey[file.relativeName], done.status.isRestored { continue }
            if case .moved(let resultURL, let targetAvailable) = file.status,
               targetAvailable, let resultURL {
                targets.append(trashRestoreTarget(photoId: file.photoId, displayName: file.displayName,
                                                  relativeName: file.relativeName,
                                                  originalURL: file.originalURL, trashedURL: resultURL))
            }
        }
        guard !targets.isEmpty else {
            let combined = combinedRestoreFiles(result: result, prior: prior, outcome: [])
            let allDone = combined.contains { $0.status.isRestored }
            let message = allDone ? "已移入的文件都已放回原处" : "没有可自动放回的文件；请到系统废纸篓中手动恢复"
            state.trash?.restoreResult = trashRestoreResult(files: combined, libraryUpdated: false, message: message)
            return
        }
        let control = trashOperationControl()
        let request = trashRestoreRequest(operationId: trash.manifest.operationId,
                                          libraryId: library.manifest.libraryId, root: root,
                                          manifestRevision: library.revision, targets: targets,
                                          control: control)
        var next = trash
        next.phase = .restoring
        next.restoreProgress = trashProgressState(title: "正在放回原处",
                                                  detail: "共 \(targets.count) 个文件",
                                                  completedFiles: 0, totalFiles: targets.count, fraction: 0)
        state.trash = next
        state.dialog = .trashResult(context)
        trashControl = control
        trashTask = Task { [weak self] in
            guard let self else { return }
            await self.runTrashRestore(request: request, context: context, result: result, prior: prior)
        }
    }

    private func combinedRestoreFiles(result: trashResult, prior: [trashRestoreFileResult],
                                      outcome: [trashRestoreFileResult]) -> [trashRestoreFileResult] {
        var byKey: [String: trashRestoreFileResult] = [:]
        for item in prior { byKey[item.relativeName] = item }
        for item in outcome { byKey[item.relativeName] = item }
        return result.movedFiles.map { file in
            if let item = byKey[file.relativeName] { return item }
            return trashRestoreFileResult(photoId: file.photoId, displayName: file.displayName,
                                          relativeName: file.relativeName, originalURL: file.originalURL,
                                          status: .skipped(reason: "系统未返回可用的废纸篓位置，无法自动放回"))
        }
    }

    private func updateTrashRestoreProgress(operationId: UUID, snapshot: trashProgressState) {
        guard let trash = state.trash, trash.manifest.operationId == operationId,
              trash.phase == .restoring else { return }
        state.trash?.restoreProgress = snapshot
    }

    private func runTrashRestore(request: trashRestoreRequest, context: trashDialogContext,
                                 result: trashResult, prior: [trashRestoreFileResult]) async {
        let reporter: @Sendable (trashProgressState) async -> Void = { [weak self] snapshot in
            await self?.updateTrashRestoreProgress(operationId: request.operationId, snapshot: snapshot)
        }
        let outcome = await Task.detached(priority: .userInitiated) {
            await trashFileService.restore(request, report: reporter)
        }.value
        guard state.trash?.manifest.operationId == request.operationId else { return }
        let combined = combinedRestoreFiles(result: result, prior: prior, outcome: outcome.files)
        if outcome.restoredRelativeNames.isEmpty {
            let message = restoreMessage(files: combined, libraryUpdated: false, prefix: "没有文件被放回原处")
            finishTrashRestore(trashRestoreResult(files: combined, libraryUpdated: false, message: message),
                               oldRevision: request.manifestRevision)
            return
        }
        if state.trash?.terminationRequested == true {
            let message = "应用退出前已放回 \(outcome.restoredRelativeNames.count) 个文件，图库未重新扫描"
            finishTrashRestore(trashRestoreResult(files: combined, libraryUpdated: false, message: message),
                               oldRevision: request.manifestRevision)
            return
        }
        guard let session, let library = state.library,
              session.library.revision == library.revision,
              library.revision == request.manifestRevision,
              library.manifest.libraryId == request.libraryId,
              library.manifest.root == request.root else {
            let message = "文件已放回原处，但图库或清单版本在操作期间已变化，未更新当前选片列表"
            finishTrashRestore(trashRestoreResult(files: combined, libraryUpdated: false, message: message),
                               oldRevision: request.manifestRevision)
            return
        }
        let currentIds = Set(state.photosById.keys)
        try? await images.pauseReads(revision: request.manifestRevision, photoIds: currentIds)
        while true {
            if state.trash?.terminationRequested == true { break }
            let imageUsage = images.usage()
            let resourceUsage = coordinator.usage()
            if activeImageRequests == 0, imageUsage.inFlightKeys == 0,
               resourceUsage.decode.running == 0, resourceUsage.rawDecode.running == 0 { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        if state.trash?.terminationRequested == true {
            let message = "应用退出前已放回 \(outcome.restoredRelativeNames.count) 个文件，图库未重新扫描"
            finishTrashRestore(trashRestoreResult(files: combined, libraryUpdated: false, message: message),
                               oldRevision: request.manifestRevision)
            return
        }
        let rootURL = URL(fileURLWithPath: request.root.path, isDirectory: true)
        let progressHandler = fileProgressHandler { [weak self] done, total in
            let detail = total.map { "已读取 \(done) / \($0) 项" } ?? "已读取 \(done) 项"
            self?.updateTrashRestoreProgress(operationId: request.operationId,
                                             snapshot: trashProgressState(title: "正在重新扫描图库",
                                                                          detail: detail,
                                                                          completedFiles: done,
                                                                          totalFiles: total ?? 0,
                                                                          fraction: nil))
        }
        let scanTask = Task.detached(priority: .userInitiated) {
            try await folderScanner.scan(directory: rootURL, importId: request.operationId,
                                         onProgress: progressHandler)
        }
        trashRescanTask = scanTask
        let scanned: libraryManifest
        do {
            scanned = try await scanTask.value
        } catch {
            trashRescanTask = nil
            let message = "文件已放回原处，但重新扫描图库失败：\(describe(error))"
            finishTrashRestore(trashRestoreResult(files: combined, libraryUpdated: false, message: message),
                               oldRevision: request.manifestRevision)
            return
        }
        trashRescanTask = nil
        if state.trash?.terminationRequested == true {
            let message = "应用退出前已放回 \(outcome.restoredRelativeNames.count) 个文件，图库未重新扫描"
            finishTrashRestore(trashRestoreResult(files: combined, libraryUpdated: false, message: message),
                               oldRevision: request.manifestRevision)
            return
        }
        let newRevision = UUID()
        let input = trashRestorePublishInput(operationId: request.operationId, libraryId: request.libraryId,
                                             oldRevision: request.manifestRevision, oldRoot: request.root,
                                             scannedManifest: scanned,
                                             preDeleteLibrary: state.trash?.preDeleteLibrary,
                                             preDeleteSnapshot: state.trash?.preDeleteSnapshot,
                                             preDeleteReviews: state.trash?.preDeleteReviews,
                                             preDeletePhotosById: state.trash?.preDeletePhotosById ?? [:],
                                             preDeleteResidualPhotoIds: state.trash?.preDeleteResidualPhotoIds ?? [],
                                             preDeleteGroupingNote: state.trash?.preDeleteGroupingNote,
                                             restoredRelativeNames: Set(outcome.restoredRelativeNames),
                                             newRevision: newRevision)
        let plan = await Task.detached(priority: .userInitiated) {
            trashRestoreBuilder.build(input)
        }.value
        if state.trash?.terminationRequested == true {
            let message = "应用退出前已放回 \(outcome.restoredRelativeNames.count) 个文件，图库未重新扫描"
            finishTrashRestore(trashRestoreResult(files: combined, libraryUpdated: false, message: message),
                               oldRevision: request.manifestRevision)
            return
        }
        switch plan {
        case .invalid(let message):
            let text = "文件已放回原处，但重新扫描结果无法应用：\(message)"
            finishTrashRestore(trashRestoreResult(files: combined, libraryUpdated: false, message: text),
                               oldRevision: request.manifestRevision)
        case .ready(let published):
            guard let current = state.library,
                  current.revision == request.manifestRevision,
                  current.manifest.libraryId == request.libraryId,
                  current.manifest.root == request.root else {
                let text = "文件已放回原处，但图库或清单版本在重新扫描期间已变化，未更新当前选片列表"
                finishTrashRestore(trashRestoreResult(files: combined, libraryUpdated: false, message: text),
                                   oldRevision: request.manifestRevision)
                return
            }
            let newLibrary = acceptedLibrary(manifest: published.manifest, revision: newRevision)
            images.retire(revision: request.manifestRevision)
            session.replaceLibrary(newLibrary)
            state.library = newLibrary
            state.photosById = published.photosById
            state.snapshot = published.snapshot
            state.reviews = published.reviews
            state.residualPhotoIds = published.residualPhotoIds
            state.filteredGroupingNote = published.note
            let preDay = state.trash?.preDeleteSelectedDayKey
            let preGroup = state.trash?.preDeleteSelectedGroupId
            if let preDay, published.snapshot.days.contains(where: { $0.dayKey == preDay }) {
                state.selectedDayKey = preDay
            } else if !published.snapshot.days.contains(where: { $0.dayKey == state.selectedDayKey }) {
                state.selectedDayKey = published.snapshot.days.first?.dayKey
            }
            if let preGroup, state.day?.groups.contains(where: { $0.groupId == preGroup }) == true {
                state.selectedGroupId = preGroup
            }
            state.invalidInputs = []
            state.failure = nil
            resolveSelection()
            let message = restoreMessage(files: combined, libraryUpdated: true, prefix: nil)
            finishTrashRestore(trashRestoreResult(files: combined, libraryUpdated: true, message: message),
                               oldRevision: request.manifestRevision)
        }
    }

    private func restoreMessage(files: [trashRestoreFileResult], libraryUpdated: Bool,
                                prefix: String?) -> String {
        let restored = files.filter { $0.status.isRestored }.count
        let failed = files.filter { if case .failed = $0.status { return true }; return false }.count
        let skipped = files.filter { if case .skipped = $0.status { return true }; return false }.count
        var parts: [String] = []
        if let prefix { parts.append(prefix) }
        parts.append("已放回 \(restored) 个文件")
        if failed > 0 { parts.append("\(failed) 个失败") }
        if skipped > 0 { parts.append("\(skipped) 个未处理") }
        if libraryUpdated { parts.append("图库已重新扫描并恢复照片") }
        return parts.joined(separator: "；")
    }

    private func finishTrashRestore(_ restoreResult: trashRestoreResult, oldRevision: UUID) {
        trashRescanTask = nil
        trashTask = nil
        trashControl = nil
        if var trash = state.trash {
            trash.phase = .result
            trash.restoreProgress = nil
            trash.restoreResult = restoreResult
            state.trash = trash
        }
        images.resumeReads(revision: oldRevision)
        if let reply = terminationReply {
            terminationReply = nil
            reply(true)
        }
    }

    private func runTrashOperation(request: trashExecutionRequest, context: trashDialogContext) async {
        let photoIds = Set(request.photos.map(\.photoId))
        await waitForImageReadsToFinish(revision: request.manifestRevision, photoIds: photoIds)
        if state.trash?.terminationRequested == true {
            let result = stoppedBeforeMoveResult(request)
            finalizeTrashResult(result, context: context)
            return
        }
        let total = request.photos.reduce(0) { $0 + $1.files.count }
        updateTrashProgress(operationId: request.operationId,
                            snapshot: trashProgressState(title: "正在核对目标文件", detail: "共 \(total) 个文件",
                                                         completedFiles: 0, totalFiles: total, fraction: 0))
        let reporter: @Sendable (trashProgressState) async -> Void = { [weak self] snapshot in
            await self?.updateTrashProgress(operationId: request.operationId, snapshot: snapshot)
        }
        let outcome = await Task.detached(priority: .userInitiated) {
            await trashFileService.execute(request, report: reporter)
        }.value
        guard state.trash?.manifest.operationId == request.operationId else { return }
        await finishTrashExecution(request: request, outcome: outcome, context: context)
    }

    private func waitForImageReadsToFinish(revision: UUID, photoIds: Set<String>) async {
        // 目标照片的排队与在途读取必须先停止，完成回调与底层显影也计入等待，防止移动时仍有文件在用。
        try? await images.pauseReads(revision: revision, photoIds: photoIds)
        while true {
            if state.trash?.terminationRequested == true { return }
            let imageUsage = images.usage()
            let resourceUsage = coordinator.usage()
            if activeImageRequests == 0, imageUsage.inFlightKeys == 0,
               resourceUsage.decode.running == 0, resourceUsage.rawDecode.running == 0 {
                return
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    private func updateTrashProgress(operationId: UUID, snapshot: trashProgressState) {
        guard let trash = state.trash, trash.manifest.operationId == operationId,
              trash.phase == .executing || trash.phase == .finalizing else { return }
        state.trash?.progress = snapshot
    }

    private func stoppedBeforeMoveResult(_ request: trashExecutionRequest) -> trashResult {
        let files = request.photos.flatMap { photo in
            photo.files.map { file in
                trashFileResult(photoId: photo.photoId, displayName: photo.displayName,
                                relativeName: file.relativeName, originalURL: file.url,
                                status: .unprocessed(reason: "应用退出前已停止后续处理"))
            }
        }
        return trashResult(operationId: request.operationId, manifestId: request.manifestId,
                           libraryId: request.libraryId, dayKey: request.dayKey,
                           directoryPath: request.directoryPath, files: files, preflightFailure: nil,
                           stoppedForTermination: true, publish: .deferredForTermination,
                           guidance: ["应用在当前配对处理前停止后续操作并退出；下次打开将重新扫描磁盘，不自动续做。"])
    }

    private func finishTrashExecution(request: trashExecutionRequest, outcome: trashExecutionOutcome,
                                      context: trashDialogContext) async {
        registerInputChanges(outcome.inputChanges)
        var result = outcome.result
        if state.trash?.terminationRequested == true {
            result.publish = .deferredForTermination
            finalizeTrashResult(result, context: context)
            return
        }
        if outcome.movedRelativeNames.isEmpty {
            result.publish = .notNeeded
            finalizeTrashResult(result, context: context)
            return
        }
        guard let session, let library = state.library,
              session.library.revision == library.revision,
              library.revision == request.manifestRevision,
              library.manifest.libraryId == request.libraryId,
              library.manifest.root.map({ $0 == request.root }) == true else {
            result.publish = .failed(message: "图库或清单版本在操作期间已变化，未更新当前选片列表")
            finalizeTrashResult(result, context: context)
            return
        }
        let oldManifest = library.manifest
        let oldSnapshot = state.snapshot
        let oldReviews = state.reviews
        let oldPhotos = state.photosById
        let newRevision = UUID()
        var finalizing = state.trash
        finalizing?.phase = .finalizing
        finalizing?.progress = trashProgressState(title: "正在重新扫描剩余照片",
                                                  detail: "已移入 \(outcome.movedRelativeNames.count) 个文件，正在核对剩余文件",
                                                  completedFiles: 0, totalFiles: oldPhotos.count, fraction: nil)
        state.trash = finalizing
        let rootURL = URL(fileURLWithPath: request.root.path, isDirectory: true)
        let progressHandler = fileProgressHandler { [weak self] done, total in
            let detail = total.map { "已读取 \(done) / \($0) 项" } ?? "已读取 \(done) 项"
            self?.updateTrashProgress(operationId: request.operationId,
                                      snapshot: trashProgressState(title: "正在重新扫描剩余照片", detail: detail,
                                                                   completedFiles: done, totalFiles: total ?? 0,
                                                                   fraction: nil))
        }
        let scanTask = Task.detached(priority: .userInitiated) {
            try await folderScanner.scan(directory: rootURL, importId: request.operationId,
                                         onProgress: progressHandler)
        }
        trashRescanTask = scanTask
        let scanned: libraryManifest
        do {
            scanned = try await scanTask.value
        } catch is CancellationError {
            trashRescanTask = nil
            result.publish = state.trash?.terminationRequested == true
                ? .deferredForTermination
                : .failed(message: "重新扫描已取消，未更新当前图库")
            finalizeTrashResult(result, context: context)
            return
        } catch {
            trashRescanTask = nil
            var changes = (error as? libraryFailure)?.inputChanges ?? []
            if changes.isEmpty {
                do {
                    try verifiedFile.verifyRoot(request.root)
                } catch let verifyError as verifiedFileError {
                    if case .changed = verifyError {
                        changes = [inputChange(libraryId: request.libraryId,
                                               manifestRevision: request.manifestRevision,
                                               root: request.root, scope: .root)]
                    }
                } catch {}
            }
            registerInputChanges(changes)
            if state.trash?.terminationRequested == true {
                result.publish = .deferredForTermination
            } else {
                result.publish = .failed(message: "重新扫描剩余照片失败：\(describe(error))")
            }
            finalizeTrashResult(result, context: context)
            return
        }
        trashRescanTask = nil
        if state.trash?.terminationRequested == true {
            result.publish = .deferredForTermination
            finalizeTrashResult(result, context: context)
            return
        }
        let input = trashPublishInput(operationId: request.operationId, manifestId: request.manifestId,
                                      libraryId: request.libraryId, oldRevision: request.manifestRevision,
                                      oldRoot: request.root, oldManifest: oldManifest,
                                      oldPhotosById: oldPhotos, oldSnapshot: oldSnapshot,
                                      oldReviews: oldReviews, scannedManifest: scanned,
                                      movedRelativeNames: Set(outcome.movedRelativeNames),
                                      newRevision: newRevision)
        let plan = await Task.detached(priority: .userInitiated) {
            trashSelectionBuilder.build(input)
        }.value
        if state.trash?.terminationRequested == true {
            result.publish = .deferredForTermination
            finalizeTrashResult(result, context: context)
            return
        }
        switch plan {
        case .rootChanged(let message, let changes):
            registerInputChanges(changes)
            result.publish = .failed(message: message)
            finalizeTrashResult(result, context: context)
        case .invalid(let message, let changes):
            registerInputChanges(changes)
            result.publish = .failed(message: message)
            finalizeTrashResult(result, context: context)
        case .ready(let published):
            registerInputChanges(published.inputChanges)
            guard let current = state.library,
                  current.revision == request.manifestRevision,
                  current.manifest.libraryId == request.libraryId,
                  current.manifest.root.map({ $0 == request.root }) == true else {
                result.publish = .failed(message: "图库或清单版本在重新扫描期间已变化，未更新当前选片列表")
                finalizeTrashResult(result, context: context)
                return
            }
            let newLibrary = acceptedLibrary(manifest: published.manifest, revision: newRevision)
            images.retire(revision: request.manifestRevision)
            session.replaceLibrary(newLibrary)
            state.library = newLibrary
            state.photosById = published.photosById
            state.snapshot = published.snapshot
            state.reviews = published.reviews
            state.residualPhotoIds = published.residualPhotoIds
            state.filteredGroupingNote = published.note
            state.invalidInputs = []
            state.failure = nil
            resolveSelection()
            result.publish = .published(newRevision: newRevision,
                                        remainingPhotos: published.remainingPhotos,
                                        reusedGrouping: !published.requiresReview,
                                        requiresReview: published.requiresReview,
                                        residualCount: published.residualPhotoIds.count,
                                        emptyLibrary: published.emptyLibrary)
            finalizeTrashResult(result, context: context)
        }
    }

    private func finalizeTrashResult(_ result: trashResult, context: trashDialogContext) {
        trashRescanTask = nil
        trashTask = nil
        trashControl = nil
        if let revision = state.trash?.manifest.manifestRevision {
            images.resumeReads(revision: revision)
        }
        if var trash = state.trash, trash.manifest.operationId == result.operationId {
            trash.phase = .result
            trash.result = result
            trash.progress = nil
            state.trash = trash
            state.dialog = .trashResult(context)
        }
        if let reply = terminationReply {
            terminationReply = nil
            reply(true)
        }
    }

    func requestTermination(_ reply: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard isTrashExecuting else {
            reply(true)
            return
        }
        terminationReply = reply
        state.trash?.terminationRequested = true
        trashControl?.requestStop()
        trashRescanTask?.cancel()
        if trashTask == nil {
            reply(true)
            terminationReply = nil
        }
    }

    private func windowClosed() {
        let locator = currentLocator()
        let candidateOrigin = candidate?.origin
        var currentDialog = false
        if case .mode(.current) = state.dialog { currentDialog = true }
        let preserveTrash = state.trash != nil
        closed = closedWindow(locator: locator, candidateOrigin: candidateOrigin,
                              currentDialog: currentDialog, analyzing: session?.isAnalyzing == true,
                              preserveTrash: preserveTrash)
        if preserveTrash {
            if candidate != nil { invalidateCandidate() }
            return
        }
        if candidate != nil { invalidateCandidate() }
        if let session, let id = session.cancelRequest() {
            coordinator.cancelWaits(forRequest: id)
        }
        state.dialog = nil
        state.progress = nil
    }

    private func windowReopened() {
        guard let closed else { return }
        self.closed = nil
        if closed.preserveTrash {
            restore(closed.locator)
            return
        }
        if let origin = closed.candidateOrigin {
            restore(origin)
            return
        }
        if closed.currentDialog {
            state.route = .home
            return
        }
        var analyzing = closed.analyzing
        if case .failure = closed.locator.route { analyzing = true }
        if analyzing {
            enter(resolvedRoute(for: .analysis))
            resolveSelection()
            return
        }
        restore(closed.locator)
    }

    private func fileProgressHandler(_ body: @escaping @MainActor @Sendable (Int, Int?) -> Void) -> fileProgress {
        #if !appFlowCheck
        let lastDelivery = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        #endif
        return { done, total in
            #if !appFlowCheck
            let now = DispatchTime.now().uptimeNanoseconds
            let deliver = lastDelivery.withLock { previous in
                guard previous == 0 || done == total || (now > previous && now - previous >= 100_000_000) else { return false }
                previous = now
                return true
            }
            guard deliver else { return }
            #endif
            Task { @MainActor in body(done, total) }
        }
    }

    private func groupingProgressHandler(_ body: @escaping @MainActor @Sendable (groupingProgress) -> Void)
        -> @Sendable (groupingProgress) -> Void {
        { progress in
            Task { @MainActor in body(progress) }
        }
    }

    private func describe(_ error: Error) -> String {
        if let failure = error as? libraryFailure { return failure.message }
        if let failure = error as? LocalizedError, let text = failure.errorDescription { return text }
        return error.localizedDescription
    }

    #if appFlowCheck
    @discardableResult
    func reanalyzeForCheck(source: groupingSource, requestId: UUID = UUID()) async -> analysisOutcome {
        guard let session else {
            return .failed(libraryFailure(code: .invalid, message: "当前没有已接受的图库", inputChanges: []))
        }
        guard !session.isAnalyzing else {
            return .failed(libraryFailure(code: .invalid, message: "已有活动分析请求", inputChanges: []))
        }
        _ = session.begin(source: source, requestId: requestId)
        state.route = .analysis
        state.failure = nil
        state.progress = initialAnalysisProgress(session.library.manifest)
        let task = Task { @MainActor [weak self] in
            guard let self else { return analysisOutcome.cancelled }
            return await runAnalysis(requestId: requestId, source: source)
        }
        session.attach(cancel: { task.cancel() })
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
    #endif
}
