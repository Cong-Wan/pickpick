// version: 1.0
// author: wilbur
// decription: 单窗口状态入口：候选导入、会话切换、分析请求、预览定位与选片操作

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

    #if appFlowCheck
    var checkHooks = appFlowCheckHooks()
    #endif

    private struct closedWindow {
        let locator: sessionLocator
        let candidateOrigin: sessionLocator?
        let currentDialog: Bool
        let analyzing: Bool
    }

    init(resourceRoot: URL, options: appLaunchOptions = .current()) {
        self.resourceRoot = resourceRoot
        self.options = options
    }

    func send(_ action: appAction) {
        if isBusy {
            switch action {
            case .cancel, .dismissNotice, .windowClosed, .windowReopened: break
            default: return
            }
        } else if state.dialog != nil {
            switch action {
            case .chooseMode, .chooseTemplate, .dismissDialog, .cancel, .dismissNotice,
                 .windowClosed, .windowReopened:
                break
            default: return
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
        case .decide(let decision): decide(decision)
        case .chooseTemplate(let id): chooseTemplate(id)
        case .undo: undo()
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
                                      detail: "已复核 \(done) / \(count) 个源文件", fraction: fraction)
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
                accept(manifest: manifest, mode: mode)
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
        state.progress = workProgress(title: "正在复核图库文件", detail: "已复核 0 个源文件", fraction: 0)
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let onProgress = fileProgressHandler { [weak self] done, total in
                    self?.verifyProgress(importId: importId, done: done, total: total)
                }
                try await coordinator.withLease(requestId: importId, kind: .verification, key: nil, bytes: 0) {
                    try await folderScanner.verify(manifest: manifest, revision: nil, operationId: importId,
                                                   onProgress: onProgress)
                }
                guard candidate?.importId == importId, candidate?.phase == .verifying,
                      candidate?.confirmedMode == mode, !manifest.photos.isEmpty else { return }
                accept(manifest: manifest, mode: mode)
            } catch is CancellationError {
                return
            } catch {
                finishCandidate(importId: importId, notice: describe(error))
            }
        }
        candidateTask = task
    }

    private func accept(manifest: libraryManifest, mode: libraryMode) {
        endSession()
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
            coordinator.cancelWaits(forRequest: id)
        }
        images.retire(revision: session.library.revision)
        self.session = nil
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
        state.progress = workProgress(title: "正在准备分析", detail: "正在读取拍摄时间", fraction: nil)
        let task = Task { [weak self] in
            guard let self else { return }
            _ = await runAnalysis(requestId: requestId, source: source)
        }
        session.attach(cancel: { task.cancel() })
    }

    @discardableResult
    private func runAnalysis(requestId: UUID, source: groupingSource) async -> analysisOutcome {
        guard let session, session.isActive(requestId) else { return .cancelled }
        let library = session.library
        let manifest = library.manifest
        let provider = provider(for: source)
        do {
            var photos = manifest.photos
            if manifest.isSample {
                reportProgress(requestId: requestId, stage: .metadata, done: photos.count, total: photos.count)
            } else {
                let onProgress = fileProgressHandler { [weak self] done, total in
                    self?.reportProgress(requestId: requestId, stage: .metadata, done: done, total: total)
                }
                photos = try await coordinator.withLease(requestId: requestId, kind: .metadata, key: nil, bytes: 0) {
                    try await metadataReader.enrich(library: library, requestId: requestId, onProgress: onProgress)
                }
            }
            #if appFlowCheck
            await checkHooks.onStage?(.metadata, requestId)
            #endif
            guard session.isActive(requestId) else { return .cancelled }

            if manifest.root != nil {
                try await verifyAccepted(library: library, requestId: requestId, stage: .verification)
            }
            #if appFlowCheck
            await checkHooks.onStage?(.verification, requestId)
            #endif
            guard session.isActive(requestId) else { return .cancelled }

            var request = groupingRequest(requestId: requestId, libraryId: manifest.libraryId,
                                          manifestRevision: library.revision, rootIdentity: manifest.root,
                                          photos: photos)
            #if appFlowCheck
            if let derive = checkHooks.deriveRequest { request = try await derive(request) }
            defer { similarityBridge.discardCheckRequest(requestId) }
            await checkHooks.onStage?(.beforeProvider, requestId)
            #endif
            try groupingValidator.validate(request: request, library: library, expectedSource: source)
            let onProgress = groupingProgressHandler { [weak self] progress in
                self?.acceptProgress(progress)
            }
            let snapshot = try await provider.analyze(request: request, onProgress: onProgress)
            #if appFlowCheck
            await checkHooks.onStage?(.afterProvider, requestId)
            #endif
            guard session.isActive(requestId) else { return .cancelled }

            if manifest.root != nil {
                try await verifyAccepted(library: library, requestId: requestId, stage: .validation)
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
        try await coordinator.withLease(requestId: requestId, kind: .verification, key: nil, bytes: 0) {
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
        switch progress.stage {
        case .metadata:
            return workProgress(title: "正在读取拍摄时间",
                                detail: "已读取 \(progress.photosDone) / \(progress.photosTotal) 张",
                                fraction: fraction(progress.photosDone, progress.photosTotal))
        case .verification:
            return workProgress(title: "正在复核图库文件",
                                detail: "已复核 \(progress.photosDone) / \(progress.photosTotal) 个源文件",
                                fraction: fraction(progress.photosDone, progress.photosTotal))
        case .analysis:
            let total = progress.photosTotal + progress.pairsTotal
            let done = progress.photosDone + progress.pairsDone
            return workProgress(title: "正在分析相似照片",
                                detail: "日期 \(progress.daysDone) / \(progress.daysTotal)"
                                    + " · 照片 \(progress.photosDone) / \(progress.photosTotal)"
                                    + " · 照片对 \(progress.pairsDone) / \(progress.pairsTotal)",
                                fraction: fraction(done, total))
        case .validation:
            return workProgress(title: "正在校验分组结果",
                                detail: "已复核 \(progress.photosDone) / \(progress.photosTotal) 个源文件",
                                fraction: fraction(progress.photosDone, progress.photosTotal))
        }
    }

    private func commit(snapshot: groupingSnapshot, request: groupingRequest,
                        requestId: UUID) throws -> analysisOutcome {
        guard let session, session.isActive(requestId),
              state.library?.revision == session.library.revision else { return .cancelled }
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
        return .published(snapshot)
    }

    /// 已确认的输入变化先于取消交付：同一 revision 已取消请求的通知仍须登记
    private func handleFailure(_ failure: libraryFailure, requestId: UUID) -> analysisOutcome {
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
            enter(.groups)
            resolveSelection()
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

    private func windowClosed() {
        let locator = currentLocator()
        let candidateOrigin = candidate?.origin
        var currentDialog = false
        if case .mode(.current) = state.dialog { currentDialog = true }
        closed = closedWindow(locator: locator, candidateOrigin: candidateOrigin,
                              currentDialog: currentDialog, analyzing: session?.isAnalyzing == true)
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
        state.progress = workProgress(title: "正在准备分析", detail: "正在读取拍摄时间", fraction: nil)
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
