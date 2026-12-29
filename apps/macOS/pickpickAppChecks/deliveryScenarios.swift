// version: 1.1
// author: wilbur
// decription: 验证已取消分析、已复核图像与输入变化通知的迟到交付

import Foundation
import os

@MainActor
enum deliveryScenarios {
    static func latePublication(_ run: checkRun, _ log: checkRecorder, _ root: URL) async throws {
        let store = run.makeStore(dateOnly: true)
        guard case .published(let original) = try await run.importAndPick(store, root),
              let day = original.days.first(where: { $0.orderedIds.count > 1 }), let group = day.normalGroup else {
            throw checkError.step("迟到发布检查缺少按日快照")
        }
        checkFlow.openGroup(store, day: day.dayKey, groupId: group.id)
        store.send(.decide(.keep))
        let history = store.state.reviews
        let oldId = UUID()
        let newId = UUID()
        let pause = checkPause()
        store.checkHooks.onStage = { stage, id in
            if id == oldId && stage == .beforePublish { await pause.holdDelivery() }
        }
        let old = Task { await store.reanalyzeForCheck(source: .dateOnly, requestId: oldId) }
        do { try await checkFlow.waitReached(pause, "原请求完成复核", timeout: 30) }
        catch { await pause.release(); throw error }
        store.send(.cancel)
        if case .mode(let context) = store.state.dialog { store.send(.chooseMode(context, .pick)) }
        let fresh = await store.reanalyzeForCheck(source: .dateOnly, requestId: newId)
        await pause.release()
        guard case .published(let snapshot) = fresh, case .cancelled = await old.value else {
            throw checkError.step("迟到请求或新请求的终态错误")
        }
        log.expect(snapshot.requestId == newId && snapshot.manifestRevision == original.manifestRevision
                   && store.state.snapshot == snapshot && store.state.reviews == history && store.state.progress == nil,
                   "同一版本先发布 \(newId)，再交付已取消的 \(oldId)，保留最新快照和历史")
        checkFlow.openGroup(store, day: day.dayKey, groupId: group.id)
        store.send(.undo)
        log.expect(store.state.pendingIds == group.memberIds && !store.state.canUndo, "旧结果到达后仍可撤回原决定")
    }

    static func candidates(_ run: checkRun, _ log: checkRecorder, _ root: URL) async throws {
        for close in [false, true] {
            let store = run.makeStore()
            _ = try await checkFlow.openSample(run, store, "alpineTrip", mode: .pick)
            let group = try checkFlow.group(store, day: "2026-06-18", kind: .normal)
            checkFlow.openGroup(store, day: "2026-06-18", groupId: group.id)
            store.send(.decide(.keep))
            let before = store.state
            guard case .ready(let id) = try await run.openCandidate(store, root) else { throw checkError.step("确认复核候选未就绪") }
            var interrupted = false
            store.checkHooks.onCandidateProgress = { [weak store] current, done, total in
                guard current == id, let total, done > 0, done < total, !interrupted else { return }
                interrupted = true
                log.note("确认复核 \(id) \(done)/\(total)，关窗 \(close)")
                store?.send(close ? .windowClosed : .cancel)
                if close { store?.send(.windowReopened) }
            }
            store.send(.chooseMode(.candidate(id), .preview))
            store.send(.chooseMode(.candidate(id), .pick))
            try await run.waitUntil("确认复核取消", timeout: 30) {
                store.state.progress == nil && resourceCoordinator.shared.usage().verification.running == 0
            }
            store.checkHooks.onCandidateProgress = nil
            store.send(.chooseMode(.candidate(id), .preview))
            log.expect(interrupted && store.state.route == .review && store.state.dialog == nil && store.state.candidate == nil
                       && store.state.library == before.library && store.state.snapshot == before.snapshot && store.state.reviews == before.reviews
                       && store.state.pendingIds == before.pendingIds && store.state.viewer == before.viewer,
                       "复核\(close ? "关窗重开" : "取消")后旧候选失效，原会话完整恢复")
            store.send(.undo)
            log.expect(store.state.pendingIds == group.memberIds && !store.state.canUndo, "中断候选后可撤回原组决定")
        }
        for mode in [libraryMode.preview, .pick] {
            let store = run.makeStore()
            _ = try await checkFlow.openSample(run, store, "alpineTrip", mode: .pick)
            let group = try checkFlow.group(store, day: "2026-06-18", kind: .normal)
            checkFlow.openGroup(store, day: "2026-06-18", groupId: group.id)
            store.send(.decide(.keep))
            let before = store.state
            let label = "root-\(mode)"
            let original = try checkSimilarity.deriveDirectory(run, label, count: 1)
            let replacement = try checkSimilarity.deriveDirectory(run, "new-\(label)", count: 1)
            guard case .ready(let id) = try await run.openCandidate(store, original) else { throw checkError.step("根目录候选未就绪") }
            try FileManager.default.moveItem(at: original, to: run.workRoot.appendingPathComponent(label))
            try FileManager.default.moveItem(at: replacement, to: original)
            guard case .failed = try await run.acceptCandidate(store, id, mode: mode) else { throw checkError.step("错误接受新根目录") }
            log.expect(store.state.route == .review && store.state.snapshot == before.snapshot && store.state.reviews == before.reviews
                       && store.state.library == before.library && store.state.pendingIds == before.pendingIds, "\(mode) 确认时拒绝同名完整新根，保留原组")
            store.send(.undo)
            log.expect(store.state.pendingIds == group.memberIds && !store.state.canUndo, "根目录变化后仍可撤回")
            guard case .ready(let fresh) = try await run.openCandidate(store, original), fresh != id else { throw checkError.step("新根重新导入未就绪") }
            store.send(.chooseMode(.candidate(fresh), .preview))
            store.send(.chooseMode(.candidate(fresh), .pick))
            try await run.waitUntil("新根确认", timeout: 30) { store.state.progress == nil }
            let revision = store.state.library?.revision
            store.send(.chooseMode(.candidate(fresh), .pick))
            log.expect(revision != nil && revision != before.library?.revision && store.state.library?.revision == revision
                       && store.state.route == .preview && store.state.snapshot == nil && store.state.reviews == reviewBook(),
                       "重新导入只接受首次确认，旧历史随会话结束")
        }
    }

    static func cancelFirstPick(_ run: checkRun, _ log: checkRecorder, _ root: URL) async throws {
        for choice in [libraryMode.preview, .pick, nil] {
            let store = run.makeStore()
            _ = try await checkFlow.importLibrary(run, store, root, mode: .preview)
            let ids = store.state.previewIds
            guard ids.count > 2 else { throw checkError.step("首次分析样本数不足") }
            for id in ids.prefix(3) { store.send(.selectPhoto(id)); store.send(.toggleLike) }
            store.send(.toggleFavorites)
            store.send(.selectPhoto(ids[1]))
            let before = store.state
            let once = checkOnce()
            store.checkHooks.onProgress = { [weak store] event in
                guard event.stage == .metadata, event.photosDone > 0, event.photosDone < event.photosTotal, once.take() else { return }
                MainActor.assumeIsolated { store?.send(.cancel) }
            }
            store.send(.switchMode(.pick))
            try await run.waitUntil("首次挑选取消", timeout: 30) { store.state.progress == nil }
            store.checkHooks.onProgress = nil
            guard case .mode(let context) = store.state.dialog, case .current = context else { throw checkError.step("取消后缺少当前会话弹窗") }
            if let choice {
                store.send(.chooseMode(context, choice))
                if choice == .pick {
                    guard case .published = try await run.settleAnalysis(store) else { throw checkError.step("取消后重新挑选未发布") }
                }
            } else {
                store.send(.dismissDialog)
                log.expect(store.state.route == .home, "关闭当前会话弹窗停留在首页")
                store.send(.resumeLibrary)
            }
            store.send(.chooseMode(context, .preview))
            log.expect(store.state.route == (choice == .pick ? .groups : .preview) && store.state.library == before.library
                       && store.state.viewer == before.viewer && store.state.reviews == before.reviews && store.state.dialog == nil,
                       "取消后\(choice.map { String(describing: $0) } ?? "关闭再恢复")保留筛选、定位、喜欢和版本，旧弹窗失效")
        }
    }

    static func retryAfterChange(_ run: checkRun, _ log: checkRecorder) async throws {
        let directory = try checkSimilarity.deriveDirectory(run, "retry", count: 1, paired: true)
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, directory, mode: .preview)
        let original = store.state.library
        try FileManager.default.moveItem(at: directory.appendingPathComponent("P1004658.JPG"), to: run.workRoot.appendingPathComponent("retry.JPG"))
        let failed = OSAllocatedUnfairLock(initialState: Set<UUID>())
        store.checkHooks.beforeFailureDelivery = { id, _ in
            failed.withLock { _ = $0.insert(id) }
        }
        store.send(.switchMode(.pick))
        for round in 1...2 {
            guard case .failed(let error) = try await run.settleAnalysis(store, timeout: 30) else { throw checkError.step("变化后未显示失败页") }
            log.expect(error.code == .changed && store.state.invalidInputs.count == 1 && store.state.snapshot == nil,
                       "第 \(round) 次分析发现移走的 JPG 并保留原版本")
            if round == 1 { store.send(.retry) }
        }
        let requests = failed.withLock { $0 }
        log.note("失败与重试请求 \(requests)")
        store.send(.back)
        log.expect(requests.count == 2 && store.state.route == .preview && store.state.library == original,
                   "重试使用新请求，首次失败返回预览，实际失败请求数 \(requests.count)")
    }

    static func lateImage(_ run: checkRun, _ log: checkRecorder) async throws {
        let directory = try checkSimilarity.deriveDirectory(run, "late-image", count: 1, paired: true)
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, directory, mode: .preview)
        guard let library = store.state.library, let photo = library.manifest.photos.first,
              let file = photo.files.first(where: { $0.kind == .jpeg }) else { throw checkError.step("无法读回迟到图像副本") }
        defer { photoImageService.shared.retire(revision: library.revision) }
        let request = displayRequest(revision: library.revision, photoId: photo.id, source: .jpeg, role: .single, longEdge: 640)
        let pause = checkPause()
        store.checkHooks.beforeImageDelivery = { value in if value == request { await pause.holdDelivery() } }
        let old = Task { try await store.image(for: request) }
        do {
            try await checkFlow.waitReached(pause, "图像复核完成", timeout: 30)
            store.checkHooks.beforeImageDelivery = nil
            try FileManager.default.moveItem(at: file.url, to: run.workRoot.appendingPathComponent("late-image.JPG"))
            do {
                _ = try await store.image(for: request)
                throw checkError.step("缓存命中未检出移走的源文件")
            } catch let failure as libraryFailure {
                log.expect(failure.code == .changed && store.state.invalidInputs.contains(.source(photoId: photo.id, relativeName: file.relativeName, contentVersion: file.contentVersion)),
                           "另一读取检出 JPG 失效并清除引用")
            }
        } catch { await pause.release(); throw error }
        await pause.release()
        do {
            _ = try await old.value
            log.fail("已复核的旧图像覆盖失效状态")
        } catch imageServiceError.invalidated { log.pass("已完成复核的旧图像在主线程交付前被拒绝") }
        let alternate = try await store.image(for: .init(revision: library.revision, photoId: photo.id, source: .raw, role: .single, longEdge: 640))
        log.expect(alternate.source == .rawDecode && alternate.pixels.width == 4000 && alternate.pixels.height == 6000,
                   "迟到 JPG 未影响健康 RAW 的全尺寸显影")
    }

    static func lateChange(_ run: checkRun, _ log: checkRecorder, replace: Bool) async throws {
        let label = replace ? "new-revision" : "same-revision"
        let directory = try checkSimilarity.deriveDirectory(run, "late-\(label)", count: 2, paired: true)
        let store = run.makeStore(dateOnly: true)
        guard case .published(let original) = try await run.importAndPick(store, directory),
              let library = store.state.library, let photo = library.manifest.photos.first,
              let file = photo.files.first(where: { $0.kind == .jpeg }) else { throw checkError.step("缺少迟到通知副本") }
        defer { if let revision = store.state.library?.revision { photoImageService.shared.retire(revision: revision) } }
        let id = UUID()
        let pause = checkPause()
        store.checkHooks.beforeFailureDelivery = { request, failure in
            if request == id && failure.code == .changed && !failure.inputChanges.isEmpty { await pause.holdDelivery() }
        }
        let held = run.workRoot.appendingPathComponent("held-\(label).JPG")
        try FileManager.default.moveItem(at: file.url, to: held)
        let old = Task { await store.reanalyzeForCheck(source: .similarity, requestId: id) }
        do {
            try await checkFlow.waitReached(pause, "等待输入变化通知", timeout: 30)
            store.send(.cancel)
            if case .mode(let mode) = store.state.dialog { store.send(.chooseMode(mode, .preview)) }
            if replace {
                try FileManager.default.moveItem(at: held, to: file.url)
                _ = try await checkFlow.importLibrary(run, store, directory, mode: .preview)
            }
        } catch { await pause.release(); throw error }
        let before = store.state
        await pause.release()
        guard case .cancelled = await old.value else { throw checkError.step("旧请求终态没有失效") }
        let scope = inputScope.source(photoId: photo.id, relativeName: file.relativeName, contentVersion: file.contentVersion)
        if replace {
            log.expect(store.state.library?.revision != original.manifestRevision && store.state.invalidInputs.isEmpty,
                       "同路径重新导入后忽略旧版本的输入变化通知")
        } else {
            log.expect(store.state.snapshot == original && store.state.invalidInputs == [scope], "已取消请求的确切变化仍登记在同一版本")
        }
        log.expect(before.route == store.state.route && before.progress == store.state.progress && before.notice == store.state.notice
                   && store.state.failure == nil, "\(label) 迟到通知未改写当前路由、进度或错误")
    }
}
