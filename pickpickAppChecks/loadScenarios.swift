// version: 1.1
// author: wilbur
// decription: 大图库连续浏览、运行中取消和相似度资源预算检查

import Darwin
import Foundation

@MainActor
enum loadScenarios {
    private static let resources = resourceCoordinator.shared
    private static let images = photoImageService.shared

    private static func settled(_ run: checkRun) async throws {
        try await run.waitUntil("执行位与图像释放", timeout: 30) {
            let usage = resources.usage()
            let display = images.usage()
            return [usage.scan, usage.metadata, usage.verification, usage.decode, usage.rawDecode, usage.analysis]
                .allSatisfy { $0.running == 0 && $0.waiting == 0 }
                && usage.callbackBytes + usage.decodeBytes + usage.analysisBytes == 0
                && display.visibleBytes == 0 && display.inFlightKeys == 0
        }
    }

    private static func restore(_ store: appStore, _ group: reviewGroup, _ before: appState) throws {
        let current = store.state
        guard current.progress == nil, current.snapshot == before.snapshot, current.reviews == before.reviews,
              current.viewer == before.viewer, current.library?.revision == before.library?.revision else {
            throw checkError.step("取消或超限后已发布的会话发生变化")
        }
        if case .mode(let mode) = current.dialog { store.send(.chooseMode(mode, .pick)) }
        if store.state.route == .failure { store.send(.back) }
        if store.state.route == .groups { store.send(.openGroup(group.id)) }
        guard store.state.route == .review, store.state.canUndo else { throw checkError.step("原组无法撤回") }
        store.send(.undo)
        guard store.state.pendingIds == group.memberIds, !store.state.canUndo else { throw checkError.step("撤回后队首或历史错误") }
    }

    static func cancellation(_ run: checkRun, _ log: checkRecorder, _ root: URL) async throws {
        for stage in [groupingProgress.stageKind.metadata, .verification, .validation] {
            let store = run.makeStore(dateOnly: true)
            guard case .published(let snapshot) = try await run.importAndPick(store, root),
                  let group = snapshot.days.first?.normalGroup, group.memberIds.count == 408 else {
                throw checkError.step("缺少 408 张照片的按日快照")
            }
            store.send(.openGroup(group.id))
            for round in 1...3 {
                store.send(.decide(.keep))
                let before = store.state
                let id = UUID()
                let once = checkOnce()
                store.checkHooks.onProgress = { [weak store] event in
                    guard event.requestId == id, event.stage == stage, event.photosDone > 0,
                          event.photosDone < event.photosTotal, once.take() else { return }
                    MainActor.assumeIsolated {
                        log.note("\(stage) 第 \(round) 次取消 \(id) 进度 \(event.photosDone)/\(event.photosTotal)")
                        store?.send(.cancel)
                    }
                }
                let result = await store.reanalyzeForCheck(source: .dateOnly, requestId: id)
                store.checkHooks.onProgress = nil
                guard case .cancelled = result, !once.take() else { throw checkError.step("\(stage) 未在处理期间取消") }
                try restore(store, group, before)
                try await settled(run)
                log.pass("\(stage) 第 \(round) 次取消后原组可撤回，资源已归还")
            }
            let finalId = UUID()
            guard case .published(let final) = await store.reanalyzeForCheck(source: .dateOnly, requestId: finalId) else {
                throw checkError.step("\(stage) 取消后未能重进")
            }
            log.expect(final.requestId == finalId && final.manifestRevision == snapshot.manifestRevision, "\(stage) 末次请求 \(finalId) 发布")
        }
    }

    static func browse(_ run: checkRun, _ log: checkRecorder, _ root: URL) async throws {
        let store = run.makeStore(dateOnly: true)
        _ = try await checkFlow.importLibrary(run, store, root, mode: .preview)
        let ids = store.state.previewIds
        guard ids.count == 408, let revision = store.state.library?.revision else { throw checkError.step("浏览清单不是 408 张") }
        defer { images.retire(revision: revision) }
        for round in 1...3 {
            let start = ContinuousClock.now
            for offset in stride(from: 0, to: ids.count, by: 12) {
                let page = ids[offset..<(offset + 12)]
                store.send(.selectPhoto(ids[offset]))
                try await withThrowingTaskGroup(of: displayImage.self) { jobs in
                    let main = displayRequest(revision: revision, photoId: ids[offset], source: .jpeg, role: .single, longEdge: 2048)
                    jobs.addTask { try await store.image(for: main) }
                    for id in page {
                        let thumb = displayRequest(revision: revision, photoId: id, source: .jpeg, role: .thumbnail, longEdge: 320)
                        jobs.addTask { try await store.image(for: thumb) }
                    }
                    var frames: [displayImage] = []
                    for try await image in jobs { frames.append(image) }
                    guard frames.count == 13, frames.allSatisfy({ $0.pixels.width > 0 && $0.pixels.height > 0 }) else {
                        throw checkError.step("第 \(round) 轮偏移 \(offset) 的图像未全部交付")
                    }
                }
            }
            for _ in 1...3 {
                let oldId = store.state.viewer.photoId
                store.checkHooks.onProgress = { [weak store] event in
                    if event.stage == .metadata && event.photosDone == 1 {
                        MainActor.assumeIsolated { store?.send(.cancel) }
                    }
                }
                store.send(.switchMode(.pick))
                try await run.waitUntil("浏览后取消", timeout: 30) { store.state.progress == nil }
                store.checkHooks.onProgress = nil
                guard case .mode(let mode) = store.state.dialog else { throw checkError.step("取消后没有当前会话弹窗") }
                store.send(.chooseMode(mode, .preview))
                guard store.state.viewer.photoId == oldId && store.state.snapshot == nil else { throw checkError.step("取消后预览定位变化") }
            }
            try await settled(run)
            let usage = resources.usage()
            let display = images.usage()
            log.expect(usage.peakDecodeBytes <= resources.currentBudget.decodeBytes && usage.decode.peakRunning <= 2 && usage.rawDecode.peakRunning <= 1
                       && usage.peakDecodeWaitKeys <= 32
                       && display.peakMainCacheBytes <= imageBudget.initial.mainCacheBytes
                       && display.peakThumbnailCacheBytes <= 64 << 20
                       && display.peakVisibleBytes <= imageBudget.initial.visibleBytes,
                       "第 \(round) 轮 408 张缩略图和 34 张主图，取消重进 3 次，队列已排空，耗时 \(start.duration(to: .now))")
            log.note("内存峰值 \(checkSupport.peakResidentBytes())，在途峰值 \(usage.peakDecodeBytes)，\(display)")
        }
        try await pressure(store, revision, ids, log)
        try await settled(run)
    }

    private static func pressure(_ store: appStore, _ revision: UUID, _ ids: [String], _ log: checkRecorder) async throws {
        let fixed = try await store.image(for: .init(revision: revision, photoId: ids[2], source: .jpeg, role: .thumbnail, longEdge: 320))
        let fixedBytes = UInt64(fixed.pixels.bytesPerRow * fixed.pixels.height)
        var budget = imageBudget.initial
        budget.visibleBytes = 2 * (103 << 20) + fixedBytes
        images.setBudget(budget)
        defer { images.setBudget(.initial) }
        var held = [fixed]
        for id in ids.prefix(2) {
            let frame = try await store.image(for: .init(revision: revision, photoId: id, source: .jpeg, role: .comparison, longEdge: 640))
            guard max(frame.pixels.width, frame.pixels.height) == 6000 else { throw checkError.step("双图低倍率请求未交付原图") }
            held.append(frame)
        }
        let occupied = images.usage().visibleBytes
        for (index, id) in ids.prefix(2).enumerated() {
            let same = try await store.image(for: .init(revision: revision, photoId: id, source: .jpeg, role: .comparison, longEdge: 6000))
            log.expect(same.pixels === held[index + 1].pixels, "双图增加倍率时复用原图")
        }
        do {
            _ = try await store.image(for: .init(revision: revision, photoId: ids[3], source: .jpeg, role: .comparison, longEdge: 640))
            log.fail("剩余额度不足时仍交付了第三张照片")
        } catch imageServiceError.displayBudget {
            log.pass("可见图额度不足时拒绝额外原图，不降档")
        }
        _ = withExtendedLifetime(held) {
            log.expect(occupied <= budget.visibleBytes && images.usage().visibleBytes == occupied && images.usage().inFlightKeys == 0,
                       "两张完整原图和固定缩略图的可见额度保持不变")
        }
    }

    static func analyze(_ run: checkRun, _ log: checkRecorder, _ name: String, _ root: URL) async throws {
        let count = name == "loadThousand" ? 1000 : 408
        let days = name == "loadThreeDays" ? 3 : 1
        let perDay = count / days
        let pairs = UInt64(perDay * (perDay - 1) / 2)
        let store = run.makeStore(dateOnly: true)
        guard case .published(let snapshot) = try await run.importAndPick(store, root), snapshot.days.count == days,
              snapshot.days.allSatisfy({ $0.orderedIds.count == perDay }), let group = snapshot.days.first?.normalGroup else {
            throw checkError.step("\(name) 初始日期或照片数错误")
        }
        store.send(.openGroup(group.id))
        store.send(.decide(.keep))
        let before = store.state
        try await settled(run)
        resources.resetPeaks()
        let start = ContinuousClock.now
        let (outcome, dump, id) = await checkSimilarity.analyze(run, store)
        try await settled(run)
        let usage = resources.usage()
        log.measured(name, "\(id)，\(count) 张，\(days) 天，\(UInt64(days) * pairs) 对，耗时 \(start.duration(to: .now))，RSS 峰值 \(checkSupport.peakResidentBytes())，\(usage)")
        if count == 1000 {
            guard case .failed(let failure) = outcome else { throw checkError.step("1000 张同日照片未按预算拒绝") }
            let entered = run.productionTrace().contains("analysis request=\(id) event=enter")
            log.expect(failure.code == .resources && !entered && usage.decode.peakRunning == 0, "进入核心前拒绝，\(failure.message)")
            try restore(store, group, before)
            log.pass("预算拒绝后原快照和选片状态保留并实际撤回")
            return
        }
        guard case .published(let result) = outcome, let dump else { throw checkError.step("\(name) 未发布或缺少原生结果，\(checkSimilarity.message(outcome))") }
        log.attach(checkSupport.nativeURL(run.output, id))
        log.expect(result.requestId == id && result.days.count == days && result.days.allSatisfy { $0.pairSummary?.totalPairs == pairs }
                   && dump.totalPairs == UInt64(days) * pairs, "\(name) 原生和实际发布的每日照片对数正确")
        log.expect(usage.analysis.peakRunning == 1 && usage.peakAnalysisBytes <= resources.currentBudget.analysisBytes
                   && usage.peakDecodeBytes <= resources.currentBudget.decodeBytes && usage.decode.peakRunning <= 2,
                   "\(name) 估算 \(dump.peakEstimateBytes) 字节，分析和解码峰值在预算内")
    }
}
