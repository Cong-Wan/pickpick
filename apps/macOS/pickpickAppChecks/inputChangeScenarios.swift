// version: 1.1
// author: wilbur
// decription: 对独立文件副本执行扫描、确认、解码及发布阶段的变化检查

import Foundation

private final class fileMutation: @unchecked Sendable {
    private let lock = NSLock()
    private let item: checkChangeCase
    private let target: String
    private var armed: Bool
    private var result: Result<Void, Error>?

    init(_ item: checkChangeCase) {
        self.item = item
        target = item.root.resolvingSymlinksInPath().appendingPathComponent("pair.JPG").path
        armed = item.stage != .acceptedVerify && item.stage != .providerReturn
    }

    func stage(_ stage: appFlowCheckStage) {
        lock.withLock {
            if item.stage == .acceptedVerify && stage == .metadata { armed = true }
            if item.stage == .providerReturn && stage == .afterProvider { apply() }
        }
    }

    func observe(_ point: verifiedFile.observationPoint, _ path: URL) throws {
        guard path.path == target else { return }
        let afterRead = item.stage == .metadataAfter || item.stage == .coldDecodeAfter
        guard point == (afterRead ? .beforeVerification : .beforeOpen) else { return }
        try lock.withLock {
            guard armed else { return }
            apply()
            try result?.get()
        }
    }

    private func apply() {
        guard result == nil else { return }
        result = Result { try checkChanges.apply(item) }
    }

    func verify() throws {
        try lock.withLock {
            guard let result else { throw checkError.step("未到达文件变化阶段 \(item.stage.rawValue)") }
            try result.get()
        }
    }
}

@MainActor
enum inputChangeScenarios {
    static func matrix(_ run: checkRun, _ log: checkRecorder) async throws {
        guard let samples = run.fixtureGroup("changes")?.changes else { throw checkError.setup("缺少 changes 样本") }
        var covered = Set<String>()
        for sample in samples {
            guard let stage = checkChangeStage(rawValue: sample.stage), let kind = checkChangeKind(rawValue: sample.type) else {
                throw checkError.setup("样本的变化阶段或类型无效")
            }
            let name = "\(sample.stage)/\(sample.type)"
            guard covered.insert(name).inserted else { throw checkError.setup("重复的变化样本 \(name)") }
            let root = run.fixturesRoot.appendingPathComponent(sample.root, isDirectory: true)
            let base = root.deletingLastPathComponent()
            let item = checkChangeCase(name: name, stage: stage, kind: kind, root: root,
                                       retain: base.appendingPathComponent("retain", isDirectory: true),
                                       replacement: sample.replacement.map { run.fixturesRoot.appendingPathComponent($0) },
                                       linkTarget: sample.linkTarget.map { run.fixturesRoot.appendingPathComponent($0) },
                                       newRoot: sample.newRoot.map { run.fixturesRoot.appendingPathComponent($0) })
            do { try await execute(run, log, item) }
            catch { log.fail("\(name) 检查中断，\(error.localizedDescription)") }
        }
        log.expect(covered.count == 56, "8 个阶段与 7 种变化各使用独立副本，共 \(covered.count) 组")
    }

    static func execute(_ run: checkRun, _ log: checkRecorder, _ item: checkChangeCase) async throws {
        let store = run.makeStore(dateOnly: true)
        let mutation = fileMutation(item)
        let observe: @Sendable (verifiedFile.observationPoint, URL) throws -> Void = { try mutation.observe($0, $1) }
        let label = item.name
        let target = item.root.appendingPathComponent("pair.JPG")
        let before = try verifiedFile.inspect(target, relativeName: "pair.JPG")
        defer {
            if let revision = store.state.library?.revision { photoImageService.shared.retire(revision: revision) }
        }
        switch item.stage {
        case .scan:
            let outcome = try await verifiedFile.$observe.withValue(observe) { try await run.openCandidate(store, item.root) }
            if item.kind == .rootReplaced {
                guard case .failed(let message) = outcome, !message.isEmpty else { throw checkError.step("根目录变化后扫描未失败") }
                log.pass("\(label) 拒绝候选，\(message)")
            } else {
                guard case .ready = outcome, let candidate = store.state.candidate else { throw checkError.step("未保留有效的扫描结果") }
                log.expect(candidate.photos.count == 2 && !candidate.photos.contains(where: \.isPaired)
                           && candidate.warnings.contains { $0.name == "pair.JPG" }, "\(label) 警告并跳过 JPG，保留 RAW 与其他照片")
                store.send(.dismissDialog)
            }
        case .candidateVerify:
            guard case .ready(let id) = try await run.openCandidate(store, item.root) else { throw checkError.step("候选未就绪") }
            let outcome = try await verifiedFile.$observe.withValue(observe) { try await run.acceptCandidate(store, id, mode: .preview) }
            guard case .failed(let message) = outcome else { throw checkError.step("候选确认未拒绝变化") }
            log.expect(store.state.library == nil && message.contains("复核"), "\(label) 拒绝整批，\(message)")
        default:
            guard case .published(let snapshot) = try await run.importAndPick(store, item.root),
                  let library = store.state.library, let group = snapshot.days.first?.normalGroup,
                  let pair = library.manifest.photos.first(where: \.isPaired),
                  let file = pair.files.first(where: { $0.relativeName == "pair.JPG" }),
                  let other = library.manifest.photos.first(where: { $0.displayName == "other.JPG" }) else {
                throw checkError.step("按日快照缺少配对图或其他照片")
            }
            store.send(.openGroup(group.id))
            store.send(.decide(.keep))
            let book = store.state.reviews
            guard !book.group(group.id).history.isEmpty else { throw checkError.step("未建立撤回历史") }
            let jpeg = displayRequest(revision: library.revision, photoId: pair.id, source: .jpeg, role: .single, longEdge: 640)
            if item.stage == .cacheHitBefore { _ = try await store.image(for: jpeg) }
            store.checkHooks.onStage = { stage, _ in mutation.stage(stage) }
            let failure = try await verifiedFile.$observe.withValue(observe) {
                try await failureAfterChange(store, item.stage, jpeg)
            }
            let scope: inputScope = item.kind == .rootReplaced ? .root : .source(photoId: pair.id, relativeName: file.relativeName, contentVersion: file.contentVersion)
            log.expect(failure.code == .changed && failure.inputChanges.contains { $0.scope == scope && $0.manifestRevision == library.revision }
                       && store.state.invalidInputs == [scope], "\(label) 精确隔离，\(failure.message)")
            log.expect(store.state.library?.revision == library.revision && store.state.snapshot == snapshot && store.state.reviews == book,
                       "\(label) 原清单、快照和选片历史保留")
            do {
                _ = try await store.image(for: jpeg)
                log.fail("\(label) 已失效的源仍交付图像")
            } catch { log.pass("\(label) 拒绝再次交付 JPG") }
            if scope != .root {
                let raw = try await store.image(for: .init(revision: library.revision, photoId: pair.id, source: .raw, role: .single, longEdge: 640))
                let image = try await store.image(for: .init(revision: library.revision, photoId: other.id, source: .jpeg, role: .thumbnail, longEdge: 320))
                log.expect(raw.source == .rawDecode && raw.pixels.width == 4000 && raw.pixels.height == 6000
                           && image.pixels.width > 0, "\(label) 健康 RAW 交付原图，另一张照片可读")
            }
            if store.state.route == .failure { store.send(.back) }
            if store.state.route == .groups { store.send(.openGroup(group.id)) }
            store.send(.undo)
            log.expect(store.state.pendingIds == group.memberIds && !store.state.canUndo, "\(label) 实际撤回恢复整组待选")
        }
        try mutation.verify()
        if item.kind == .rewritten {
            let after = try verifiedFile.inspect(target, relativeName: "pair.JPG")
            guard let firstModification = before.modified, let lastModification = after.modified,
                  let firstChange = before.changed, let lastChange = after.changed else {
                throw checkError.step("等长改写缺少版本时间")
            }
            log.expect(before.inode == after.inode && before.byteSize == after.byteSize && before != after,
                       "\(label) 等长改写，文件号 \(after.inode)，大小 \(after.byteSize)，修改时间 \(firstModification) → \(lastModification)，状态时间 \(firstChange) → \(lastChange)")
        }
        log.note("\(label) \(checkChanges.state(item))")
    }

    private static func failureAfterChange(_ store: appStore, _ stage: checkChangeStage, _ request: displayRequest) async throws -> libraryFailure {
        if stage == .decode || stage == .coldDecodeAfter || stage == .cacheHitBefore {
            do { _ = try await store.image(for: request) }
            catch let failure as libraryFailure { return failure }
            throw checkError.step("变化源交付了图像")
        }
        let outcome = await store.reanalyzeForCheck(source: stage == .providerReturn ? .similarity : .dateOnly)
        guard case .failed(let failure) = outcome else { throw checkError.step("变化后分析未拒绝该批次") }
        return failure
    }
}
