// version: 1.1
// author: wilbur
// decription: 在原生文件读取、错误登记与 RAW 全解码期间验证取消、额度和输入变化归属

import Darwin
import Foundation

private final class descriptorLimit: @unchecked Sendable {
    private let lock = NSLock()
    private var original: rlimit?
    private var occupied: [Int32] = []

    func exhaust() throws {
        try lock.withLock {
            var saved = rlimit()
            guard original == nil, getrlimit(RLIMIT_NOFILE, &saved) == 0 else { throw checkError.step("无法读取描述符限额") }
            var limited = saved
            limited.rlim_cur = min(saved.rlim_cur, 128)
            guard setrlimit(RLIMIT_NOFILE, &limited) == 0 else { throw checkError.step("无法调低描述符限额") }
            original = saved
            while occupied.count < 256 {
                let fd = Darwin.open("/dev/null", O_RDONLY)
                if fd < 0 {
                    guard errno == EMFILE else { throw checkError.step("描述符申请失败，errno \(errno)") }
                    return
                }
                occupied.append(fd)
            }
            throw checkError.step("未达到描述符限额")
        }
    }

    func restore() throws {
        try lock.withLock {
            guard var saved = original else { return }
            for descriptor in occupied { Darwin.close(descriptor) }
            occupied.removeAll()
            guard setrlimit(RLIMIT_NOFILE, &saved) == 0 else { throw checkError.step("无法恢复描述符限额") }
            original = nil
        }
    }
}

private enum nativeFault: String {
    case batchFifo, fetchFifo, unselectedRaw, afterCore, batchLimit, fetchLimit, simultaneous
}

private final class nativeObservation: @unchecked Sendable {
    private let kind: nativeFault
    private let directory: URL
    private let saved: URL
    private let limit = descriptorLimit()
    private let changed = DispatchSemaphore(value: 0)
    private let reported = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var errorText: String?
    private var events: [String] = []
    private let once = checkOnce()

    init(_ kind: nativeFault, _ directory: URL, _ saved: URL) {
        self.kind = kind
        self.directory = directory
        self.saved = saved
    }

    private func record(_ event: String) {
        lock.withLock { events.append(event) }
    }

    func observe(_ stage: String, _ path: String) {
        do { try handle(stage, path) }
        catch {
            lock.withLock { if errorText == nil { errorText = error.localizedDescription } }
            changed.signal()
            reported.signal()
        }
    }

    private func handle(_ stage: String, _ path: String) throws {
        let name = (path as NSString).lastPathComponent
        let first = name == "P1004658.JPG"
        if stage == "resourceFailure" {
            try limit.restore()
            record("资源错误已登记")
            reported.signal()
            return
        }
        if kind == .simultaneous {
            if stage == "inputChange" && name == "P1004658.RW2" {
                record("RAW 变化已检出")
                changed.signal()
                guard reported.wait(timeout: .now() + 10) == .success else { throw checkError.timeout("未等到第二个 fetch 的资源错误") }
                record("继续登记 RAW 变化")
                return
            }
            if stage == "fetchOpen" && name == "P1004659.JPG" {
                guard changed.wait(timeout: .now() + 10) == .success else { throw checkError.timeout("未等到第一个 fetch 检出输入变化") }
                try limit.exhaust()
                return
            }
        }
        switch kind {
        case .batchFifo, .fetchFifo:
            guard first, stage == (kind == .batchFifo ? "verifyOpen" : "fetchOpen"), once.take() else { return }
            let source = directory.appendingPathComponent(name)
            try FileManager.default.moveItem(at: source, to: saved)
            guard mkfifo(source.path, 0o600) == 0 else { throw checkError.step("无法在副本原路径创建 FIFO") }
        case .unselectedRaw, .simultaneous:
            guard first, stage == (kind == .unselectedRaw ? "afterRead" : "fetchOpen"), once.take() else { return }
            let raw = directory.appendingPathComponent("P1004658.RW2")
            if kind == .unselectedRaw {
                guard chmod(raw.path, 0) == 0 else { throw checkError.step("无法撤销 RAW 副本权限") }
            } else {
                try FileManager.default.moveItem(at: raw, to: saved)
            }
        case .afterCore:
            guard stage == "afterCore", once.take() else { return }
            try FileManager.default.moveItem(at: directory.appendingPathComponent("P1004658.JPG"), to: saved)
        case .batchLimit, .fetchLimit:
            guard first, stage == (kind == .batchLimit ? "verifyOpen" : "fetchOpen"), once.take() else { return }
            try limit.exhaust()
        }
        record(stage)
    }

    func finish() throws -> [String] {
        try limit.restore()
        return try lock.withLock {
            if let errorText { throw checkError.step(errorText) }
            guard !events.isEmpty else { throw checkError.step("原生阶段未触发 \(kind.rawValue)") }
            return events
        }
    }
}

@MainActor
enum nativeBoundaryScenarios {
    static func failures(_ run: checkRun, _ log: checkRecorder) async throws {
        var cases: [nativeFault] = [.batchFifo, .fetchFifo, .unselectedRaw, .afterCore]
        if run.options.resourceErrors { cases += [.batchLimit, .fetchLimit, .simultaneous] }
        else { log.skip("原生描述符耗尽和双线程错误交错需要 --resourceErrors") }
        for kind in cases {
            do { try await failure(run, log, kind) }
            catch { log.fail("\(kind.rawValue) 中断，\(error.localizedDescription)") }
        }
    }

    private static func failure(_ run: checkRun, _ log: checkRecorder, _ kind: nativeFault) async throws {
        let directory = try checkSimilarity.deriveDirectory(run, "native-\(kind.rawValue)", count: 2, paired: true)
        let saved = run.workRoot.appendingPathComponent("held-\(kind.rawValue)")
        let store = run.makeStore(dateOnly: true)
        guard case .published(let old) = try await run.importAndPick(store, directory),
              let group = old.days.first?.normalGroup, let library = store.state.library,
              let pair = library.manifest.photos.first(where: { $0.displayName == "P1004658.JPG" }) else {
            throw checkError.step("未取得双图按日快照")
        }
        defer { photoImageService.shared.retire(revision: library.revision) }
        store.send(.openGroup(group.id))
        store.send(.decide(.keep))
        let history = store.state.reviews
        let observer = nativeObservation(kind, directory, saved)
        let id = UUID()
        run.bridge.onStage { stage, requestId in
            if stage == .beforeProvider && id == requestId {
                similarityBridge.observe(requestId: requestId) { stage, path in observer.observe(stage, path) }
            }
        }
        let outcome = await store.reanalyzeForCheck(source: .similarity, requestId: id)
        run.bridge.onStage(nil)
        let events = try observer.finish()
        guard case .failed(let failure) = outcome else { throw checkError.step("原生分析没有拒绝本次变化") }
        let pureLimit = kind == .batchLimit || kind == .fetchLimit
        let expected: libraryFailure.reason = pureLimit || kind == .simultaneous ? .resources : .changed
        log.expect(failure.code == expected && (expected != .resources || failure.message.contains("errno 24")),
                   "\(kind.rawValue) 请求 \(id) 事件 \(events) 返回 \(failure.code.rawValue)，\(failure.message)")
        log.expect(store.state.snapshot == old && store.state.reviews == history && store.state.library?.revision == library.revision,
                   "\(kind.rawValue) 原快照、选择和历史保留")
        if pureLimit {
            log.expect(failure.inputChanges.isEmpty && store.state.invalidInputs.isEmpty, "\(kind.rawValue) 资源错误未隔离输入")
        } else {
            let raw = kind == .unselectedRaw || kind == .simultaneous
            guard let file = pair.files.first(where: { $0.kind == (raw ? .raw : .jpeg) }), let root = library.manifest.root else {
                throw checkError.step("缺少原文件版本")
            }
            let scope = inputScope.source(photoId: pair.id, relativeName: file.relativeName, contentVersion: file.contentVersion)
            let change = inputChange(libraryId: library.manifest.libraryId, manifestRevision: library.revision, root: root, scope: scope)
            log.expect(failure.inputChanges == [change] && store.state.invalidInputs == [scope], "\(kind.rawValue) 精确登记 \(file.relativeName) 的版本和根身份")
            let alternate = try await store.image(for: .init(revision: library.revision, photoId: pair.id, source: raw ? .jpeg : .raw, role: .single, longEdge: 640))
            log.expect(alternate.source == (raw ? .jpeg : .rawDecode) && max(alternate.pixels.width, alternate.pixels.height) == 6000,
                       "\(kind.rawValue) 另一侧仍可读完整原图")
        }
        store.send(.back)
        if store.state.route == .groups { store.send(.openGroup(group.id)) }
        store.send(.undo)
        log.expect(store.state.pendingIds == group.memberIds && !store.state.canUndo, "\(kind.rawValue) 原组可撤回")
        if pureLimit {
            let retry = await store.reanalyzeForCheck(source: .similarity)
            log.expect(checkSimilarity.published(retry)?.manifestRevision == library.revision, "\(kind.rawValue) 恢复限额后同版本重试成功")
        }
        let traces = checkSupport.analysisTraces(run.productionTrace())[id.uuidString] ?? []
        log.expect(traces.filter { $0.contains("event=completion") }.count == 1, "\(kind.rawValue) 只交付一次终态")
    }

    static func rawCancellation(_ run: checkRun, _ log: checkRecorder) async throws {
        let directory = try checkSimilarity.deriveDirectory(run, "s05-raw", count: 2, paired: true)
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, directory, mode: .preview)
        guard let library = store.state.library, let first = library.manifest.photos.first else { throw checkError.step("RAW 样本缺少照片") }
        let resources = resourceCoordinator.shared
        let id = UUID()
        let once = checkOnce()
        let ready = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); run.bridge.onStage(nil) }
        run.bridge.plan(requestId: id, config: .rawDecodeOnly)
        run.bridge.onStage { stage, request in
            guard stage == .beforeProvider && id == request else { return }
            similarityBridge.observe(requestId: request) { stage, _ in
                guard stage == "afterRead" && once.take() else { return }
                ready.signal()
                _ = release.wait(timeout: .now() + 30)
            }
        }
        let previous = Task { await store.reanalyzeForCheck(source: .similarity, requestId: id) }
        try await run.waitUntil("RAW 解码尚未归还", timeout: 20) { ready.wait(timeout: .now()) == .success }
        let held = resources.usage()
        store.send(.cancel)
        guard case .mode(let mode) = store.state.dialog else { throw checkError.step("取消后缺少模式弹窗") }
        store.send(.chooseMode(mode, .preview))
        let display = Task { try await store.image(for: .init(revision: library.revision, photoId: first.id, source: .raw, role: .single, longEdge: 2560)) }
        try await run.waitUntil("预览 RAW 请求排队", timeout: 15) { resources.usage().rawDecode.waiting == 1 }
        let queued = resources.usage()
        let nextId = UUID()
        let next = Task { await store.reanalyzeForCheck(source: .similarity, requestId: nextId) }
        try await run.waitUntil("新分析等待前次退出", timeout: 10) { resources.usage().analysis.waiting == 1 }
        release.signal()
        guard case .cancelled = await previous.value else { throw checkError.step("前次 RAW 分析未取消") }
        let image = try await display.value
        guard case .published(let result) = await next.value else { throw checkError.step("RAW 解码归还后新请求未发布") }
        let peak = resources.usage()
        log.expect(held.rawDecode.running == 1 && queued.rawDecode.running == 1 && queued.rawDecode.waiting == 1
                   && peak.rawDecode.peakRunning == 1 && peak.decode.peakRunning <= 2 && peak.peakDecodeBytes <= resources.currentBudget.decodeBytes,
                   "取消时旧 RAW 解码持有额度，预览等待 1 项，RAW 执行峰值 \(peak.rawDecode.peakRunning)，在途峰值 \(peak.peakDecodeBytes)")
        log.expect(image.source == .rawDecode && max(image.pixels.width, image.pixels.height) == 6000,
                   "预览在额度归还后完成全分辨率 RAW 显影")
        log.expect(result.requestId == nextId && store.state.snapshot == result && result.manifestRevision == library.revision,
                   "旧 RAW 请求 \(id) 取消，仅发布 \(nextId)")
    }
}
