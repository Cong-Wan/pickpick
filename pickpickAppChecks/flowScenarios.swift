// version: 1.0
// author: wilbur
// decription: 应用流程集成检查 E01–E12：导入、预览、时间、选片、输入、生命周期、负载与原片核对

import AppKit
import Foundation
import ImageIO

enum checkFlow {
    @MainActor
    static func openSample(_ run: checkRun, _ store: appStore, _ id: String,
                           mode: libraryMode) async throws -> analysisSettle {
        store.send(.openSample(id))
        try await run.waitUntil("示例候选 \(id)", timeout: 120) { store.state.dialog != nil }
        guard case .mode(.candidate(let importId)) = store.state.dialog else {
            throw checkError.step("示例候选未就绪：\(String(describing: store.state.dialog))")
        }
        let outcome = try await run.acceptCandidate(store, importId, mode: mode, timeout: 120)
        guard case .accepted = outcome else { throw checkError.step("示例图库未被接受：\(id)") }
        return mode == .pick ? try await run.settleAnalysis(store, timeout: 600) : .idle
    }

    @MainActor
    static func importLibrary(_ run: checkRun, _ store: appStore, _ url: URL,
                              mode: libraryMode) async throws -> analysisSettle {
        guard case .ready(let importId) = try await run.openCandidate(store, url) else {
            throw checkError.step("候选未就绪：\(url.path)")
        }
        let outcome = try await run.acceptCandidate(store, importId, mode: mode)
        guard case .accepted = outcome else { throw checkError.step("候选未被接受：\(url.path)") }
        return mode == .pick ? try await run.settleAnalysis(store) : .idle
    }

    @MainActor
    static func names(_ store: appStore) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (store.state.manifest?.photos ?? []).map { ($0.id, $0.displayName) })
    }

    @MainActor
    static func photoId(_ store: appStore, _ name: String) throws -> String {
        guard let photo = store.state.manifest?.photos.first(where: { $0.displayName == name }) else {
            throw checkError.step("清单中没有照片 \(name)")
        }
        return photo.id
    }

    @MainActor
    static func displayNames(_ store: appStore, _ ids: [String]) -> [String] {
        let map = names(store)
        return ids.map { map[$0] ?? $0 }
    }

    @MainActor
    static func day(_ store: appStore, _ key: String) -> dayGrouping? {
        store.state.snapshot?.days.first { $0.dayKey == key }
    }

    @MainActor
    static func group(_ store: appStore, day key: String, kind: groupKind, index: Int = 0) throws -> reviewGroup {
        guard let day = day(store, key) else { throw checkError.step("快照没有日期 \(key)") }
        let groups = day.groups.filter { $0.kind == kind }
        guard groups.indices.contains(index) else {
            throw checkError.step("日期 \(key) 没有第 \(index + 1) 个 \(kind.rawValue) 组")
        }
        return groups[index]
    }

    @MainActor
    static func enterGroups(_ store: appStore) {
        switch store.state.route {
        case .review, .buffer: store.send(.back)
        case .preview: store.send(.switchMode(.pick))
        case .failure:
            store.send(.back)
            if store.state.route == .preview { store.send(.switchMode(.pick)) }
        default: break
        }
    }

    @MainActor
    static func openGroup(_ store: appStore, day key: String, groupId: String) {
        enterGroups(store)
        store.send(.selectDay(key))
        store.send(.openGroup(groupId))
    }

    @MainActor
    static func pending(_ store: appStore, _ group: reviewGroup) -> [String] {
        store.state.reviews.pending(in: group)
    }

    @MainActor
    static func counts(_ store: appStore, _ group: reviewGroup) -> reviewCounts {
        store.state.reviews.counts(for: group.memberIds)
    }

    @MainActor
    static func waitReached(_ pause: checkPause, _ label: String, timeout: TimeInterval = 300) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while await pause.hasReached() == false {
            if Date() > deadline { throw checkError.timeout("阶段未到达：\(label)") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    @MainActor
    static func clock(_ store: appStore, _ id: String) -> String {
        store.state.photosById[id]?.captured.clock ?? ""
    }

    @MainActor
    static func libraryCounts(_ store: appStore) -> reviewCounts {
        store.state.reviews.counts(for: store.state.manifest?.photos.map(\.id) ?? [])
    }
}

final class checkOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

enum checkChangeStage: String, Sendable {
    case scan, candidateVerify, acceptedVerify, decode, cacheHitBefore, metadataAfter, coldDecodeAfter, providerReturn
}

enum checkChangeKind: String, Sendable {
    case moved, replaced, symlink, rewritten, unreadable, rootReplaced, fifo
}

struct checkChangeCase: Sendable {
    let name: String
    let stage: checkChangeStage
    let kind: checkChangeKind
    let root: URL
    let retain: URL
    let replacement: URL?
    let linkTarget: URL?
    let newRoot: URL?
}

enum checkChanges {
    @MainActor
    static func prepare(_ run: checkRun, name: String, stage: checkChangeStage,
                                    kind: checkChangeKind) throws -> checkChangeCase {
        guard let source = run.fixtureRoot("access") else { throw checkError.setup("缺少 access 样本") }
        let base = try run.workDirectory("change-\(name)")
        let root = try run.cloneDirectory(source, to: base.appendingPathComponent("root", isDirectory: true))
        let retain = base.appendingPathComponent("retain", isDirectory: true)
        try checkRun.makeDirectory(retain)
        var replacement: URL?
        var linkTarget: URL?
        var newRoot: URL?
        if kind == .replaced || kind == .rootReplaced {
            let from = run.fixturesRoot.appendingPathComponent("scan/amb.JPG")
            let to = base.appendingPathComponent("material-replacement.JPG")
            try FileManager.default.copyItem(at: from, to: to)
            replacement = to
        }
        if kind == .symlink {
            let from = run.fixturesRoot.appendingPathComponent("scan/amb.JPEG")
            let to = base.appendingPathComponent("material-link.JPG")
            try FileManager.default.copyItem(at: from, to: to)
            linkTarget = to
        }
        if kind == .rootReplaced {
            let directory = base.appendingPathComponent("newRoot", isDirectory: true)
            try checkRun.makeDirectory(directory)
            for (name, source) in [("pair.JPG", "scan/amb.JPG"), ("pair.RW2", "scan/solo.RW2"),
                                   ("other.JPG", "scan/scene2.PNG")] {
                try FileManager.default.copyItem(at: run.fixturesRoot.appendingPathComponent(source),
                                                to: directory.appendingPathComponent(name))
            }
            newRoot = directory
        }
        return checkChangeCase(name: name, stage: stage, kind: kind, root: root, retain: retain,
                               replacement: replacement, linkTarget: linkTarget, newRoot: newRoot)
    }

    nonisolated static func apply(_ item: checkChangeCase) throws {
        let target = item.root.appendingPathComponent("pair.JPG")
        let kept = item.retain.appendingPathComponent("pair.JPG")
        switch item.kind {
        case .moved:
            try FileManager.default.moveItem(at: target, to: kept)
        case .replaced:
            guard let replacement = item.replacement else { throw checkError.step("缺少替换副本") }
            try FileManager.default.moveItem(at: target, to: kept)
            try FileManager.default.copyItem(at: replacement, to: target)
        case .symlink:
            guard let linkTarget = item.linkTarget else { throw checkError.step("缺少链接目标") }
            try FileManager.default.moveItem(at: target, to: kept)
            guard symlink(linkTarget.path, target.path) == 0 else {
                throw checkError.step("无法创建符号链接：\(String(cString: strerror(errno)))")
            }
        case .rewritten:
            var info = stat()
            guard lstat(target.path, &info) == 0 else { throw checkError.step("无法读取 \(target.path)") }
            let offset = off_t(info.st_size / 2)
            let handle = try FileHandle(forWritingTo: target)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: Data(repeating: 0x5A, count: 32))
        case .unreadable:
            guard chmod(target.path, 0) == 0 else {
                throw checkError.step("无法撤销读权限：\(String(cString: strerror(errno)))")
            }
        case .rootReplaced:
            guard let newRoot = item.newRoot else { throw checkError.step("缺少新根目录") }
            try FileManager.default.moveItem(at: item.root, to: item.retain.appendingPathComponent("root"))
            try FileManager.default.createDirectory(at: item.root, withIntermediateDirectories: true)
            for name in try checkSupport.fileNames(newRoot) {
                try FileManager.default.copyItem(at: newRoot.appendingPathComponent(name),
                                                 to: item.root.appendingPathComponent(name))
            }
        case .fifo:
            try FileManager.default.moveItem(at: target, to: kept)
            guard mkfifo(target.path, 0o600) == 0 else {
                throw checkError.step("无法创建 FIFO：\(String(cString: strerror(errno)))")
            }
        }
    }

    nonisolated static func state(_ item: checkChangeCase) -> String {
        let target = item.root.appendingPathComponent("pair.JPG")
        var info = stat()
        guard lstat(target.path, &info) == 0 else { return "缺失" }
        let type = info.st_mode & S_IFMT
        let mode = String(info.st_mode & 0o7777, radix: 8)
        if type == S_IFIFO { return "FIFO 权限 \(mode)" }
        if type == S_IFLNK { return "符号链接" }
        if type == S_IFREG { return "普通文件 权限 \(mode) 大小 \(info.st_size)" }
        return "其他类型 \(type)"
    }
}

enum flowScenarios {
    @MainActor
    static func e01(_ run: checkRun, _ log: checkRecorder) async throws {
        log.skip("窗口尺寸、截图、滚动与可达性需要真实窗口和屏幕，本命令行检查不启动界面")
        guard let root = run.fixtureRoot("names") else {
            log.skip("缺少 names 样本，长名称数据前置条件未执行")
            return
        }
        let directory = root.lastPathComponent
        log.expect(directory.count == 64 && directory.allSatisfy(\.isASCII),
                   "长目录名为 64 个 ASCII 字符（实测 \(directory.count)）")
        let files = try checkSupport.fileNames(root)
        log.expect(files.contains { $0.count == 64 && $0.hasSuffix(".JPG") },
                   "长文件名为 64 个 ASCII 字符（实测 \(files.map(\.count).sorted().map(String.init).joined(separator: "/"))）")
        log.expect(files.contains("山野之行_01.JPG"), "含中文与全角字符的文件名存在")
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, root, mode: .preview)
        log.expect(store.state.library?.manifest.name == directory, "清单保留完整图库名，截断只发生在视图")
        log.expect(store.state.manifest?.photos.count == 2, "长名称目录为 1 对加 1 张共 2 张（实测 \(store.state.manifest?.photos.count ?? -1)）")
        let names = store.state.manifest?.photos.map(\.displayName) ?? []
        log.expect(names.contains("山野之行_01.JPG"), "中文名照片进入清单")
    }

    @MainActor
    static func e02(_ run: checkRun, _ log: checkRecorder) async throws {
        try await e02Import(run, log)
        try await e02Reimport(run, log)
        try await e02CancelScan(run, log)
        try await e02Changes(run, log)
        if run.options.resourceErrors {
            try await e02Descriptors(run, log)
        } else {
            log.skip("描述符不足检查需要独立进程与临时限额，本次未以 --resourceErrors 启用")
        }
        log.skip("多项拖放与 NSOpenPanel 选择器需要真实窗口事件，本命令行检查不启动界面")
    }

    @MainActor
    static func e02Import(_ run: checkRun, _ log: checkRecorder) async throws {
        guard let scan = run.fixtureRoot("scan"), let empty = run.fixtureRoot("scan", 1),
              let denied = run.fixtureRoot("access", 1) else {
            log.skip("缺少 scan 或 access 样本")
            return
        }
        let store = run.makeStore()
        guard case .ready = try await run.openCandidate(store, scan) else {
            log.fail("scan 目录未形成候选")
            return
        }
        guard let manifest = store.state.candidate else {
            log.fail("候选清单为空")
            return
        }
        log.expect(manifest.photos.count == 8, "scan 目录为 8 张逻辑照片（实测 \(manifest.photos.count)）")
        log.expect(manifest.photos.filter(\.isPaired).count == 1, "scan 目录只有 1 对（实测 \(manifest.photos.filter(\.isPaired).count)）")
        let names = manifest.photos.map(\.displayName)
        log.expect(names.contains("bad.JPG"), "损坏的 bad.JPG 仍保留在清单中")
        log.expect(!names.contains { $0.hasPrefix(".") || $0.contains("inner") || $0.contains("link") },
                   "隐藏文件、子目录、包目录与符号链接均未进入清单")
        if let scene2 = names.firstIndex(of: "scene2.PNG"), let scene10 = names.firstIndex(of: "scene10.WebP") {
            log.expect(scene2 < scene10, "自然序下 scene2 排在 scene10 之前（\(scene2) < \(scene10)）")
        } else {
            log.fail("scan 清单缺少 scene2.PNG 或 scene10.WebP")
        }
        log.expect(manifest.warnings.contains { $0.name.contains("amb") },
                   "amb 三项产生歧义警告（实测 \(manifest.warnings.map { "\($0.name)：\($0.reason)" }.joined(separator: "；"))）")
        log.expect(store.state.library == nil, "候选期间尚无已接受会话")

        store.send(.dismissDialog)
        log.expect(store.state.dialog == nil && store.state.candidate == nil, "关闭模式弹窗后候选被丢弃")

        switch try await run.openCandidate(store, empty) {
        case .failed(let notice):
            log.expect(notice.contains("没有可用"), "空目录按空候选恢复并给出原因（实测：\(notice)）")
        case .ready:
            log.fail("空目录不应形成候选")
        case .cancelled:
            log.fail("空目录候选被取消")
        }
        log.expect(store.state.route == .home && store.state.library == nil, "空目录失败后恢复首页且无会话")

        let file = scan.appendingPathComponent("pair.JPG")
        switch try await run.openCandidate(store, file) {
        case .failed(let notice):
            log.expect(!notice.isEmpty, "选择普通文件按失败恢复并给出原因（实测：\(notice)）")
        case .ready:
            log.fail("普通文件不应形成候选")
        case .cancelled:
            log.fail("普通文件候选被取消")
        }

        let blocked = try run.workDirectory("e02-unreadable-root")
        try FileManager.default.copyItem(at: file, to: blocked.appendingPathComponent("pair.JPG"))
        guard chmod(blocked.path, 0) == 0 else {
            log.fail("无法设置根目录权限")
            return
        }
        defer { chmod(blocked.path, 0o755) }
        switch try await run.openCandidate(store, blocked) {
        case .failed(let notice):
            log.expect(!notice.isEmpty, "根目录不可读时终止候选并给出原因（实测：\(notice)）")
        case .ready:
            log.fail("根目录不可读不应形成候选")
        case .cancelled:
            log.fail("根目录不可读候选被取消")
        }

        switch try await run.openCandidate(store, denied) {
        case .ready(let deniedId):
            guard let manifest = store.state.candidate else {
                log.fail("accessDenied 候选清单为空")
                return
            }
            let names = manifest.photos.map(\.displayName)
            log.expect(manifest.photos.count == 2, "初始不可读时 RAW 与 other.JPG 共 2 张（实测 \(manifest.photos.count)：\(names.joined(separator: "、"))）")
            log.expect(manifest.warnings.contains { $0.name == "pair.JPG" },
                       "模式弹窗数据包含 pair.JPG 的跳过原因（实测 \(manifest.warnings.map { "\($0.name)：\($0.reason)" }.joined(separator: "；"))）")
            let outcome = try await run.acceptCandidate(store, deniedId, mode: .preview)
            log.expect({ if case .accepted = outcome { return true }; return false }(),
                       "初始不可读的两张仍可确认预览")
            log.expect(store.state.manifest?.photos.count == 2, "接受后仍为 2 张")
        case .failed(let notice):
            log.fail("accessDenied 候选失败：\(notice)")
        case .cancelled:
            log.fail("accessDenied 候选被取消")
        }
    }

    @MainActor
    static func e02Reimport(_ run: checkRun, _ log: checkRecorder) async throws {
        guard let first = run.fixtureRoot("formats"), let second = run.fixtureRoot("formats", 1) else {
            log.skip("缺少 formats 样本")
            return
        }
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, first, mode: .preview)
        guard let libraryA = store.state.library else {
            log.fail("formatsA 未被接受")
            return
        }
        let idsA = libraryA.manifest.photos.map(\.id)
        let namesA = libraryA.manifest.photos.map(\.displayName)
        log.expect(libraryA.manifest.photos.count == 7, "formatsA 为 8 源 1 对 7 张（实测 \(libraryA.manifest.photos.count)）")
        log.expect(libraryA.manifest.photos.filter(\.isPaired).count == 1, "pair.JpEg 与 pair.rW2 合为一张")
        if let rose = libraryA.manifest.photos.first(where: { $0.displayName == "Rose.JpG" }),
           let rose2 = libraryA.manifest.photos.first(where: { $0.displayName == "rose.Rw2" }) {
            log.expect(rose.id != rose2.id, "Rose.JpG 与 rose.Rw2 分属不同照片且 ID 不同")
        } else {
            log.fail("formatsA 缺少 Rose.JpG 或 rose.Rw2")
        }
        log.measured("formatsA 清单", namesA.joined(separator: "、"))

        _ = try await checkFlow.importLibrary(run, store, first, mode: .preview)
        guard let libraryB = store.state.library else {
            log.fail("formatsA 重新导入未被接受")
            return
        }
        log.expect(libraryB.manifest.libraryId == libraryA.manifest.libraryId, "同一路径重新导入后图库 ID 不变")
        log.expect(libraryB.manifest.photos.map(\.id) == idsA, "同一路径重新导入后照片 ID 不变")
        log.expect(libraryB.revision != libraryA.revision, "重新导入生成新的清单版本")

        _ = try await checkFlow.importLibrary(run, store, second, mode: .preview)
        guard let libraryC = store.state.library else {
            log.fail("formatsB 未被接受")
            return
        }
        log.expect(libraryC.manifest.libraryId != libraryA.manifest.libraryId, "同名副本的不同根目录图库 ID 不同")
        let idsC = Set(libraryC.manifest.photos.map(\.id))
        log.expect(idsC.isDisjoint(with: Set(idsA)), "不同根目录的照片 ID 互不相同")
    }

    @MainActor
    static func e02CancelScan(_ run: checkRun, _ log: checkRecorder) async throws {
        guard let scan = run.fixtureRoot("scan") else {
            log.skip("缺少 scan 样本")
            return
        }
        let coordinator = resourceCoordinator.shared
        coordinator.resetPeaks()
        let store = run.makeStore()
        let input = run.fixtureRoot("load") ?? run.input
        var cancelled: (UUID, Int)?
        store.checkHooks.onCandidateProgress = { [weak store] importId, done, _ in
            guard done > 0, cancelled == nil else { return }
            cancelled = (importId, done)
            store?.send(.cancel)
        }
        store.send(.openDirectory(input))
        try await run.waitUntil("扫描首项取消", timeout: 30) { store.state.progress == nil }
        store.checkHooks.onCandidateProgress = nil
        guard let cancelled else { throw checkError.step("未在扫描期间收到可取消的进度") }
        log.measured("取消时的扫描进度", "\(cancelled.0) 已读取 \(cancelled.1) 项")
        log.expect(store.state.progress == nil && store.state.candidate == nil && store.state.dialog == nil,
                   "取消后候选立即失效且不弹窗")
        switch try await run.openCandidate(store, scan) {
        case .ready:
            log.expect(store.state.candidate?.photos.count == 8, "取消后可立即导入 scan 并得到 8 张")
            let usage = coordinator.usage()
            log.expect(usage.scan.peakRunning <= 1 && usage.scan.peakWaiting <= 1,
                       "扫描执行峰值 \(usage.scan.peakRunning)、等待峰值 \(usage.scan.peakWaiting) 均不超过 1")
            log.expect(usage.scan.running == 0, "扫描执行位已归还")
        case .failed(let notice):
            log.fail("取消后导入 scan 失败：\(notice)")
        case .cancelled:
            log.fail("取消后导入 scan 被取消")
        }
    }

    @MainActor
    static func e02Changes(_ run: checkRun, _ log: checkRecorder) async throws {
        if run.options.changes {
            try await inputChangeScenarios.matrix(run, log)
            return
        }
        let cases: [(String, checkChangeStage, checkChangeKind)] = [
            ("rootReplaced-candidateVerify", .candidateVerify, .rootReplaced),
            ("fifo-candidateVerify", .candidateVerify, .fifo),
            ("unreadable-acceptedVerify", .acceptedVerify, .unreadable),
            ("moved-metadataAfter", .metadataAfter, .moved),
            ("replaced-decode", .decode, .replaced),
            ("symlink-providerReturn", .providerReturn, .symlink),
            ("rewritten-providerReturn", .providerReturn, .rewritten),
        ]
        for (name, stage, kind) in cases {
            let item = try checkChanges.prepare(run, name: name, stage: stage, kind: kind)
            try await inputChangeScenarios.execute(run, log, item)
        }
        log.skip("完整的 8 阶段 × 7 类型变化矩阵需要 --changes，本次执行 7 个代表组合")
    }

    @MainActor
    static func e02Descriptors(_ run: checkRun, _ log: checkRecorder) async throws {
        guard let scan = run.fixtureRoot("scan") else {
            log.skip("缺少 scan 样本")
            return
        }
        let manifest = try await folderScanner.scan(directory: scan, importId: UUID()) { _, _ in }
        var saved = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &saved) == 0 else {
            log.fail("无法读取描述符限额")
            return
        }
        var lowered = saved
        lowered.rlim_cur = min(saved.rlim_cur, 64)
        guard setrlimit(RLIMIT_NOFILE, &lowered) == 0 else {
            log.fail("无法调低描述符软限额")
            return
        }
        var occupied: [Int32] = []
        while occupied.count < 4096 {
            let fd = open("/dev/null", O_RDONLY)
            if fd < 0 { break }
            occupied.append(fd)
        }
        func release() {
            for fd in occupied { close(fd) }
            occupied.removeAll()
            var restore = saved
            setrlimit(RLIMIT_NOFILE, &restore)
        }
        defer { release() }
        do {
            try await folderScanner.verify(manifest: manifest, revision: UUID(), operationId: UUID()) { _, _ in }
            log.fail("描述符耗尽时整批复核未失败")
        } catch let failure as libraryFailure {
            log.expect(failure.code == .resources, "描述符耗尽按资源错误终止（实测 code \(failure.code.rawValue)：\(failure.message)）")
            log.expect(failure.inputChanges.isEmpty, "资源错误本身不产生失效记录")
        } catch {
            log.fail("描述符耗尽时出现非预期错误：\(error.localizedDescription)")
        }
        release()
        do {
            try await folderScanner.verify(manifest: manifest, revision: UUID(), operationId: UUID()) { _, _ in }
            log.pass("恢复限额后同一清单复核成功")
        } catch {
            log.fail("恢复限额后复核仍失败：\(error.localizedDescription)")
        }
    }

    @MainActor
    static func e03(_ run: checkRun, _ log: checkRecorder) async throws {
        guard let times = run.fixtureRoot("times") else {
            log.skip("缺少 times 样本")
            return
        }
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, times, mode: .preview)
        guard let library = store.state.library else {
            log.fail("times 未被接受")
            return
        }
        let order = library.manifest.photos.map(\.id)
        log.expect(store.state.viewer.photoId == order.first, "预览默认选中首张")
        store.send(.movePhoto(-1))
        log.expect(store.state.viewer.photoId == order.first, "首张再向前不移动")
        store.send(.movePhoto(1))
        log.expect(store.state.viewer.photoId == order[1], "向后移动到第二张")
        store.send(.selectPhoto(order.last ?? ""))
        store.send(.movePhoto(1))
        log.expect(store.state.viewer.photoId == order.last, "末张再向后不移动")

        let liked = [order[0], order[2], order[4]]
        for id in liked { store.send(.selectPhoto(id)); store.send(.toggleLike) }
        store.send(.selectPhoto(order[2]))
        store.send(.toggleFavorites)
        log.expect(store.state.previewIds == liked, "只看喜欢列出三张（实测 \(store.state.previewIds.count)）")
        log.expect(store.state.viewer.photoId == order[2], "切换筛选后当前项仍在新列表")
        store.send(.toggleLike)
        log.expect(store.state.previewIds == [order[0], order[4]], "取消中间项后列表剩两张")
        log.expect(store.state.viewer.photoId == order[4], "取消中间项后选中原位置上的下一张")
        store.send(.toggleLike)
        log.expect(store.state.previewIds == [order[0]], "取消末项后剩一张")
        log.expect(store.state.viewer.photoId == order[0], "取消末项后退到前一张")
        store.send(.toggleLike)
        log.expect(store.state.previewIds.isEmpty && store.state.viewer.photoId == nil, "取消唯一项后为空态")
        store.send(.toggleFavorites)
        log.expect(store.state.previewIds == order, "关闭筛选后恢复全部照片")

        let records = photoImageService.shared
        let aId = try checkFlow.photoId(store, "a.JPG")
        _ = try await store.image(for: displayRequest(revision: library.revision, photoId: aId, source: .jpeg,
                                                      role: .thumbnail, longEdge: 320))
        if let record = records.recentRecords(limit: 4).last(where: { $0.photoId == aId }) {
            log.expect(record.path == .primaryImage, "无缩略图 JPG 走主图路径（实测 \(record.path.rawValue)）")
            log.measured("a.JPG 交付尺寸", "\(record.deliveredWidth)×\(record.deliveredHeight)")
        } else {
            log.fail("未取得 a.JPG 的读取记录")
        }
        let fId = try checkFlow.photoId(store, "f.HEIC")
        _ = try await store.image(for: displayRequest(revision: library.revision, photoId: fId, source: .jpeg,
                                                      role: .single, longEdge: 1440))
        if let record = records.recentRecords(limit: 4).last(where: { $0.photoId == fId }) {
            log.expect(record.sourceWidth == 1440 && record.sourceHeight == 1200,
                       "f.HEIC 使用主图索引 1 的 1440×1200（实测 \(record.sourceWidth)×\(record.sourceHeight)）")
            log.expect(record.frame == 1, "f.HEIC 记录的主图帧号为 1（实测 \(record.frame)）")
        } else {
            log.fail("未取得 f.HEIC 的读取记录")
        }

        let scanStore = run.makeStore()
        _ = try await checkFlow.importLibrary(run, scanStore, run.fixtureRoot("scan") ?? times, mode: .preview)
        if let scanLibrary = scanStore.state.library,
           let bad = scanLibrary.manifest.photos.first(where: { $0.displayName == "bad.JPG" }) {
            do {
                _ = try await scanStore.image(for: displayRequest(revision: scanLibrary.revision, photoId: bad.id,
                                                                  source: .jpeg, role: .single, longEdge: 800))
                log.fail("损坏源仍交付图像")
            } catch {
                log.pass("损坏源按可展示的失败原因拒绝：\(error.localizedDescription)")
            }
        }

        let rawStore = run.makeStore()
        _ = try await checkFlow.importLibrary(run, rawStore, run.input, mode: .preview)
        guard let rawLibrary = rawStore.state.library else {
            log.fail("真实图库未被接受")
            return
        }
        log.expect(rawLibrary.manifest.photos.count == 136 && rawLibrary.manifest.photos.allSatisfy(\.isPaired),
                   "真实图库为 136 对（实测 \(rawLibrary.manifest.photos.count) 张，配对 \(rawLibrary.manifest.photos.filter(\.isPaired).count)）")
        let pairId = try checkFlow.photoId(rawStore, "P1004658.JPG")
        let coordinator = resourceCoordinator.shared
        var budget = coordinator.currentBudget
        budget.rawDecodeSlots = 0
        coordinator.setBudget(budget)
        let before = photoImageService.shared.usage().rawFullDecodes
        let first = try await rawStore.image(for: displayRequest(revision: rawLibrary.revision, photoId: pairId,
                                                                 source: .raw, role: .single, longEdge: 2560))
        let firstRecord = photoImageService.shared.recentRecords(limit: 8).last { $0.photoId == pairId }
        log.expect(first.source == .rawPreview, "禁用全解码时只读内嵌预览（实际来源 \(first.source.rawValue)）")
        log.expect(first.notice != nil, "禁用全解码时给出低分辨率提示（实测：\(first.notice ?? "无")）")
        if let record = firstRecord {
            log.expect(record.embeddedOffset == 6144 && record.embeddedLength == 540013,
                       "内嵌预览偏移 6144、长度 540013（实测 \(record.embeddedOffset)、\(record.embeddedLength)）")
            log.expect(record.sourceWidth == 1920 && record.sourceHeight == 1280 && record.orientation == 8,
                       "内嵌预览 1920×1280、方向 8（实测 \(record.sourceWidth)×\(record.sourceHeight)、方向 \(record.orientation)）")
            log.expect(record.effectiveWidth == 1280 && record.effectiveHeight == 1920,
                       "方向校正后 1280×1920（实测 \(record.effectiveWidth)×\(record.effectiveHeight)）")
            log.expect(max(record.deliveredWidth, record.deliveredHeight) == 1920,
                       "禁用全解码时保留长边 1920（实测 \(record.deliveredWidth)×\(record.deliveredHeight)）")
            log.measured("第一轮读取路径", "\(record.path.rawValue)、提示 \(record.notice ?? "无")、升级说明 \(record.upgradeNote ?? "无")")
        } else {
            log.fail("未取得第一轮 RAW 读取记录")
        }
        coordinator.setBudget(.initial)
        let second = try await rawStore.image(for: displayRequest(revision: rawLibrary.revision, photoId: pairId,
                                                                  source: .raw, role: .single, longEdge: 2560))
        let secondRecord = photoImageService.shared.recentRecords(limit: 8).last { $0.photoId == pairId }
        log.expect(second.source == .rawDecode, "开放额度后升级到系统 RAW 解码（实际来源 \(second.source.rawValue)）")
        if let record = secondRecord {
            log.expect(max(record.deliveredWidth, record.deliveredHeight) == 2560,
                       "升级后长边 2560（实测 \(record.deliveredWidth)×\(record.deliveredHeight)）")
            log.measured("第二轮读取路径", "\(record.path.rawValue)、有效尺寸 \(record.effectiveWidth)×\(record.effectiveHeight)")
        } else {
            log.fail("未取得第二轮 RAW 读取记录")
        }
        let after = photoImageService.shared.usage().rawFullDecodes
        log.expect(after - before == 1, "全解码调用次数增加 1（实测 \(after - before)）")

        store.send(.selectPhoto(order[0]))
        store.send(.zoom(0.5))
        store.send(.pan(CGSize(width: 40, height: 20)))
        store.send(.rotate(90))
        log.expect(store.state.viewer.zoom == 1 && store.state.viewer.pan == .zero, "旋转后回到适应并归零平移")
        store.send(.zoom(10))
        log.expect(store.state.viewer.zoom == 5, "缩放上限 5 倍（实测 \(store.state.viewer.zoom)）")
        try await deliveryScenarios.lateImage(run, log)
        log.skip("画布平移与窗口事件另由窗口检查执行")
    }

    @MainActor
    static func e04(_ run: checkRun, _ log: checkRecorder) async throws {
        try await e04Times(run, log)
        try await e04PairedTimes(run, log)
        try await e04DerivedDates(run, log)
        try await e04CancelReenter(run, log)
        try await e04Rejections(run, log)
    }

    @MainActor
    static func e04Times(_ run: checkRun, _ log: checkRecorder) async throws {
        guard let times = run.fixtureRoot("times"), let group = run.fixtureGroup("times") else {
            log.skip("缺少 times 样本")
            return
        }
        let store = run.makeStore(dateOnly: true)
        guard case .published(let snapshot) = try await checkFlow.importLibrary(run, store, times, mode: .pick) else {
            log.fail("times 未发布快照")
            return
        }
        var matched = 0
        for file in group.files {
            guard let expectation = file.expectation.capture else { continue }
            let name = URL(fileURLWithPath: file.path).lastPathComponent
            guard let photo = store.state.photosById.values.first(where: { $0.displayName == name
                || $0.files.contains { $0.relativeName == name } }) else {
                log.fail("清单缺少 \(name)")
                continue
            }
            let captured = photo.captured
            let wall = String(format: "%04d-%02d-%02d %02d:%02d:%02d", captured.year, captured.month, captured.day,
                              captured.hour, captured.minute, captured.second)
            let ok = captured.source.rawValue == expectation.timeSource && captured.dayKey == expectation.dayKey
                && wall == expectation.wallTime && captured.nanosecond == expectation.nanosecond
                && captured.utcOffsetMinutes == expectation.utcOffsetMinutes
            if ok {
                matched += 1
            } else {
                log.fail("\(name) 时间不符：期望 \(expectation.timeSource) \(expectation.wallTime) 纳秒 \(expectation.nanosecond) 偏移 \(expectation.utcOffsetMinutes.map(String.init) ?? "未知")，"
                         + "实测 \(captured.source.rawValue) \(wall) 纳秒 \(captured.nanosecond) 偏移 \(captured.utcOffsetMinutes.map(String.init) ?? "未知")")
            }
        }
        log.expect(matched == group.files.filter { $0.expectation.capture != nil }.count,
                   "times 全部带期望的照片时间一致（实测 \(matched) 张）")
        let expectedOrder = group.dayOrder
        log.expect(snapshot.days.map(\.dayKey) == expectedOrder.map(\.dayKey),
                   "日期降序为 \(expectedOrder.map(\.dayKey).joined(separator: "、"))（实测 \(snapshot.days.map(\.dayKey).joined(separator: "、"))）")
        for (index, record) in expectedOrder.enumerated() where snapshot.days.indices.contains(index) {
            let day = snapshot.days[index]
            let names = checkFlow.displayNames(store, day.orderedIds)
            log.expect(names == record.names, "日期 \(record.dayKey) 日内顺序为 \(record.names.joined(separator: "、"))（实测 \(names.joined(separator: "、"))）")
            log.expect(day.timeFallbackCount == record.timeFallbackCount,
                       "日期 \(record.dayKey) 回退数 \(record.timeFallbackCount)（实测 \(day.timeFallbackCount)）")
        }
        if let day = checkFlow.day(store, "2026-06-18"), let normal = day.normalGroup {
            let names = checkFlow.displayNames(store, normal.memberIds)
            log.expect(names == ["c.JPG", "b.JPG", "f.HEIC", "e.JPG", "d.JPG", "h.HEIC"],
                       "18 日正常组顺序正确（实测 \(names.joined(separator: "、"))）")
            log.expect(store.state.reviews.coverIds(for: normal).first == normal.memberIds.first, "封面首张为 c")
            let clocks = day.orderedIds.map { checkFlow.clock(store, $0) }.filter { !$0.isEmpty }
            let range = clocks.min().map { min in
                (clocks.max() ?? min) == min ? min : "\(min)–\(clocks.max() ?? min)"
            } ?? ""
            log.expect(range == "00:00:01–10:00:00", "18 日时间范围 00:00:01–10:00:00（实测 \(range)）")
        } else {
            log.fail("18 日缺少正常组")
        }
    }

    @MainActor
    static func e04PairedTimes(_ run: checkRun, _ log: checkRecorder) async throws {
        guard let root = run.fixtureRoot("pairedTimes"), let group = run.fixtureGroup("pairedTimes") else {
            log.skip("缺少 pairedTimes 样本")
            return
        }
        let store = run.makeStore(dateOnly: true)
        guard case .published = try await checkFlow.importLibrary(run, store, root, mode: .pick) else {
            log.fail("pairedTimes 未发布快照")
            return
        }
        var matched = 0
        for file in group.files {
            guard let expectation = file.expectation.capture else { continue }
            let name = URL(fileURLWithPath: file.path).lastPathComponent
            guard let photo = store.state.photosById.values.first(where: { $0.files.contains { $0.relativeName == name } }) else {
                log.fail("清单缺少 \(name)")
                continue
            }
            let captured = photo.captured
            let wall = String(format: "%04d-%02d-%02d %02d:%02d:%02d", captured.year, captured.month, captured.day,
                              captured.hour, captured.minute, captured.second)
            let ok = captured.source.rawValue == expectation.timeSource && wall == expectation.wallTime
                && captured.nanosecond == expectation.nanosecond
                && captured.utcOffsetMinutes == expectation.utcOffsetMinutes
            if ok {
                matched += 1
            } else {
                log.fail("\(name) 时间不符：期望 \(expectation.timeSource) \(expectation.wallTime) 纳秒 \(expectation.nanosecond) 偏移 \(expectation.utcOffsetMinutes.map(String.init) ?? "未知")，"
                         + "实测 \(captured.source.rawValue) \(wall) 纳秒 \(captured.nanosecond) 偏移 \(captured.utcOffsetMinutes.map(String.init) ?? "未知")")
            }
        }
        log.expect(matched == group.files.filter { $0.expectation.capture != nil }.count,
                   "pairedTimes 全部带期望的照片时间一致（实测 \(matched) 张）")
        let photos = (store.state.manifest?.photos ?? []).compactMap { store.state.photosById[$0.id] }
        guard let tieA = photos.first(where: { $0.displayName == "tieA.JPG" }),
              let tieB = photos.first(where: { $0.displayName == "tieB.JPG" }) else {
            log.fail("pairedTimes 缺少 tieA/tieB")
            return
        }
        let forward = try photoDayPartition.batches(photos)
        let backward = try photoDayPartition.batches(Array(photos.reversed()))
        log.expect(forward.map { $0.photos.map(\.id) } == backward.map { $0.photos.map(\.id) },
                   "同一排序函数对逆序输入得到相同结果")
        let tieDay = forward.first { $0.photos.contains { $0.id == tieA.id } }
        if let tieDay {
            let ids = tieDay.photos.map(\.id)
            let first = ids.first { $0 == tieA.id || $0 == tieB.id }
            log.expect(first == min(tieA.id, tieB.id), "同秒同纳秒按稳定 ID 升序（实测 \(checkFlow.displayNames(store, ids).joined(separator: "、"))）")
        }
        if let invalid = photos.first(where: { $0.displayName == "invalid.JPG" }) {
            log.expect(invalid.captured.source == .otherMetadata && invalid.captured.dayKey == "2026-06-15",
                       "无效日期跳过并回退到 Digitized（实测 \(invalid.captured.source.rawValue) \(invalid.captured.dayKey)）")
        } else {
            log.fail("pairedTimes 缺少 invalid.JPG")
        }
    }

    @MainActor
    static func e04DerivedDates(_ run: checkRun, _ log: checkRecorder) async throws {
        guard let times = run.fixtureRoot("times") else {
            log.skip("缺少 times 样本")
            return
        }
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, times, mode: .pick)
        guard store.state.library != nil else {
            log.fail("times 未被接受")
            return
        }
        let iId = try checkFlow.photoId(store, "i.JPG")
        run.bridge.deriveRequest { request in
            var photos = request.photos
            for index in photos.indices where photos[index].id == iId {
                photos[index].captured = .missing
            }
            return groupingRequest(requestId: request.requestId, libraryId: request.libraryId,
                                   manifestRevision: request.manifestRevision, rootIdentity: request.rootIdentity,
                                   photos: photos)
        }
        let mixed = await store.reanalyzeForCheck(source: .similarity)
        run.bridge.deriveRequest(nil)
        switch mixed {
        case .published(let snapshot):
            log.expect(snapshot.days.last?.dayKey.isEmpty == true, "混合输入在末尾补未知日")
            let unknown = snapshot.days.last
            log.expect(unknown?.orderedIds == [iId], "未知组只含 i（实测 \(checkFlow.displayNames(store, unknown?.orderedIds ?? []).joined(separator: "、"))）")
            log.expect(unknown?.photoSummaries == nil && unknown?.pairSummary == nil, "未知日不带核心摘要与照片对汇总")
            if let day19 = snapshot.days.first(where: { $0.dayKey == "2026-06-19" }) {
                log.expect(day19.timeFallbackCount == 1, "19 日回退数变为 1（实测 \(day19.timeFallbackCount)）")
                log.expect(checkFlow.displayNames(store, day19.orderedIds) == ["g.JPG"], "19 日只剩 g")
            } else {
                log.fail("混合输入缺少 19 日")
            }
        case .failed(let failure):
            log.fail("混合输入未发布：\(failure.message)")
        case .cancelled:
            log.fail("混合输入被取消")
        }
        run.bridge.deriveRequest { request in
            let photos = request.photos.map { photo -> photoAsset in
                var copy = photo
                copy.captured = .missing
                return copy
            }
            return groupingRequest(requestId: request.requestId, libraryId: request.libraryId,
                                   manifestRevision: request.manifestRevision, rootIdentity: request.rootIdentity,
                                   photos: photos)
        }
        let all = await store.reanalyzeForCheck(source: .similarity)
        run.bridge.deriveRequest(nil)
        switch all {
        case .published(let snapshot):
            log.expect(snapshot.days.count == 1 && snapshot.days[0].dayKey.isEmpty, "全部未知时只有一个未知日")
            log.expect(snapshot.days[0].orderedIds == snapshot.days[0].orderedIds.sorted(), "未知组按 ID 升序")
            log.expect(snapshot.days[0].timeFallbackCount == 0, "全部未知时回退数为 0")
            log.expect(snapshot.algorithmVersion == nil && snapshot.featureFingerprint == nil
                       && snapshot.evidenceFingerprint == nil && snapshot.configFingerprint == nil,
                       "全部未知时无算法版本与指纹")
            log.expect(snapshot.days[0].photoSummaries == nil, "全部未知时无核心摘要")
        case .failed(let failure):
            log.fail("全部未知未发布：\(failure.message)")
        case .cancelled:
            log.fail("全部未知被取消")
        }
    }

    @MainActor
    static func e04CancelReenter(_ run: checkRun, _ log: checkRecorder) async throws {
        guard let times = run.fixtureRoot("times") else {
            log.skip("缺少 times 样本")
            return
        }
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, times, mode: .preview)
        let coordinator = resourceCoordinator.shared
        let stages: [(String, appFlowCheckStage)] = [("元数据", .metadata), ("提交前复核", .verification),
                                                      ("发布前复核", .beforePublish)]
        for (label, stage) in stages {
            coordinator.resetPeaks()
            for round in 1...3 {
                let pause = checkPause()
                let once = checkOnce()
                run.bridge.onStage { current, _ in
                    guard current == stage, once.take() else { return }
                    await pause.markReached()
                    _ = await pause.wait()
                }
                let task = Task { @MainActor in await store.reanalyzeForCheck(source: .similarity) }
                try await checkFlow.waitReached(pause, "\(label) 第 \(round) 轮")
                store.send(.cancel)
                await pause.release()
                let outcome = await task.value
                run.bridge.onStage(nil)
                log.expect({ if case .cancelled = outcome { return true }; return false }(),
                           "\(label) 第 \(round) 轮在阶段内取消")
                log.expect(store.state.snapshot == nil, "\(label) 第 \(round) 轮取消后未发布快照")
            }
            let usage = coordinator.usage()
            log.expect(usage.metadata.peakRunning <= 1 && usage.metadata.peakWaiting <= 1,
                       "\(label) 取消重进期间元数据执行 \(usage.metadata.peakRunning)、等待 \(usage.metadata.peakWaiting) 均不超过 1")
            log.expect(usage.verification.peakRunning <= 1 && usage.verification.peakWaiting <= 1,
                       "\(label) 取消重进期间整批复核执行 \(usage.verification.peakRunning)、等待 \(usage.verification.peakWaiting) 均不超过 1")
            log.expect(usage.analysis.peakRunning <= 1 && usage.analysis.peakWaiting <= 1,
                       "\(label) 取消重进期间分析执行 \(usage.analysis.peakRunning)、等待 \(usage.analysis.peakWaiting) 均不超过 1")
        }
        let outcome = await store.reanalyzeForCheck(source: .similarity)
        switch outcome {
        case .published(let snapshot):
            log.expect(snapshot.source == .similarity, "连续取消后末次放行成功发布（来源 \(snapshot.source.rawValue)）")
        case .failed(let failure):
            log.fail("末次放行失败：\(failure.message)")
        case .cancelled:
            log.fail("末次放行被取消")
        }
        if let load = run.fixtureRoot("load") {
            try await loadScenarios.cancellation(run, log, load)
        } else {
            log.skip("408 张取消重进需要 load 样本，本次使用 times 的 9 张真实样本")
        }
    }

    @MainActor
    static func e04Rejections(_ run: checkRun, _ log: checkRecorder) async throws {
        guard let times = run.fixtureRoot("times") else {
            log.skip("缺少 times 样本")
            return
        }
        let store = run.makeStore()
        _ = try await checkFlow.importLibrary(run, store, times, mode: .preview)
        guard store.state.library != nil else {
            log.fail("times 未被接受")
            return
        }
        let requestCases: [(String, @Sendable (groupingRequest) -> groupingRequest)] = [
            ("漏掉一张照片", { request in
                groupingRequest(requestId: request.requestId, libraryId: request.libraryId,
                                manifestRevision: request.manifestRevision, rootIdentity: request.rootIdentity,
                                photos: Array(request.photos.dropLast()))
            }),
            ("配对缺一侧", { request in
                var photos = request.photos
                if let index = photos.firstIndex(where: { $0.files.count == 2 }) {
                    photos[index].files = Array(photos[index].files.prefix(1))
                }
                return groupingRequest(requestId: request.requestId, libraryId: request.libraryId,
                                       manifestRevision: request.manifestRevision, rootIdentity: request.rootIdentity,
                                       photos: photos)
            }),
            ("替换为另一有效 ID", { request in
                var photos = request.photos
                if photos.count >= 2 {
                    let other = photos[1].id
                    photos[0] = photoAsset(id: other, libraryId: photos[0].libraryId, displayName: photos[0].displayName,
                                           files: photos[0].files, captured: photos[0].captured, sample: photos[0].sample)
                }
                return groupingRequest(requestId: request.requestId, libraryId: request.libraryId,
                                       manifestRevision: request.manifestRevision, rootIdentity: request.rootIdentity,
                                       photos: photos)
            }),
            ("预览顺序改变", { request in
                var photos = request.photos
                if photos.count >= 2 { photos.swapAt(0, 1) }
                return groupingRequest(requestId: request.requestId, libraryId: request.libraryId,
                                       manifestRevision: request.manifestRevision, rootIdentity: request.rootIdentity,
                                       photos: photos)
            }),
            ("扫描版本改变", { request in
                var photos = request.photos
                if !photos.isEmpty {
                    var files = photos[0].files
                    let file = files[0]
                    files[0] = sourceFile(url: file.url, relativeName: file.relativeName, kind: file.kind,
                                          version: file.version, contentVersion: file.contentVersion &+ 1,
                                          pixelWidth: file.pixelWidth, pixelHeight: file.pixelHeight,
                                          exifOrientation: file.exifOrientation)
                    photos[0].files = files
                }
                return groupingRequest(requestId: request.requestId, libraryId: request.libraryId,
                                       manifestRevision: request.manifestRevision, rootIdentity: request.rootIdentity,
                                       photos: photos)
            }),
        ]
        for (label, mutate) in requestCases {
            run.bridge.deriveRequest { request in mutate(request) }
            let outcome = await store.reanalyzeForCheck(source: .similarity)
            run.bridge.deriveRequest(nil)
            switch outcome {
            case .failed(let failure):
                log.expect(failure.code == .invalid, "请求侧「\(label)」在进入提供者前被拒绝（实测：\(failure.message)）")
            case .published:
                log.fail("请求侧「\(label)」未被拒绝")
            case .cancelled:
                log.fail("请求侧「\(label)」被取消")
            }
            log.expect(store.state.snapshot == nil, "请求侧「\(label)」拒绝后未发布快照")
        }
        let baseline = await store.reanalyzeForCheck(source: .similarity)
        guard case .published(let snapshot) = baseline else {
            log.fail("基线快照未发布")
            return
        }
        let resultCases: [(String, @Sendable (groupingRequest, groupingSnapshot) -> (groupingRequest, groupingSnapshot))] = [
            ("错来源", { request, snapshot in
                (request, groupingSnapshot(requestId: snapshot.requestId, libraryId: snapshot.libraryId,
                                           manifestRevision: snapshot.manifestRevision, source: .dateOnly,
                                           days: snapshot.days, algorithmVersion: snapshot.algorithmVersion,
                                           featureFingerprint: snapshot.featureFingerprint,
                                           evidenceFingerprint: snapshot.evidenceFingerprint,
                                           configFingerprint: snapshot.configFingerprint))
            }),
            ("空组 ID", { request, snapshot in
                var days = snapshot.days
                if let index = days.firstIndex(where: { $0.normalGroup != nil }), let normal = days[index].normalGroup {
                    days[index] = dayGrouping(dayKey: days[index].dayKey, orderedIds: days[index].orderedIds,
                                              normalGroup: reviewGroup(groupId: "", kind: .normal, memberIds: normal.memberIds,
                                                                       minPairScore: nil, minPairFirst: nil, minPairSecond: nil),
                                              similarGroups: days[index].similarGroups,
                                              timeFallbackCount: days[index].timeFallbackCount,
                                              failures: days[index].failures, photoSummaries: days[index].photoSummaries,
                                              pairSummary: days[index].pairSummary)
                }
                return (request, groupingSnapshot(requestId: snapshot.requestId, libraryId: snapshot.libraryId,
                                                  manifestRevision: snapshot.manifestRevision, source: snapshot.source,
                                                  days: days, algorithmVersion: snapshot.algorithmVersion,
                                                  featureFingerprint: snapshot.featureFingerprint,
                                                  evidenceFingerprint: snapshot.evidenceFingerprint,
                                                  configFingerprint: snapshot.configFingerprint))
            }),
            ("错组型", { request, snapshot in
                var days = snapshot.days
                if let index = days.firstIndex(where: { $0.normalGroup != nil }), let normal = days[index].normalGroup {
                    days[index] = dayGrouping(dayKey: days[index].dayKey, orderedIds: days[index].orderedIds,
                                              normalGroup: reviewGroup(groupId: normal.groupId, kind: .similar,
                                                                       memberIds: normal.memberIds, minPairScore: nil,
                                                                       minPairFirst: nil, minPairSecond: nil),
                                              similarGroups: days[index].similarGroups,
                                              timeFallbackCount: days[index].timeFallbackCount,
                                              failures: days[index].failures, photoSummaries: days[index].photoSummaries,
                                              pairSummary: days[index].pairSummary)
                }
                return (request, groupingSnapshot(requestId: snapshot.requestId, libraryId: snapshot.libraryId,
                                                  manifestRevision: snapshot.manifestRevision, source: snapshot.source,
                                                  days: days, algorithmVersion: snapshot.algorithmVersion,
                                                  featureFingerprint: snapshot.featureFingerprint,
                                                  evidenceFingerprint: snapshot.evidenceFingerprint,
                                                  configFingerprint: snapshot.configFingerprint))
            }),
            ("日期增删", { request, snapshot in
                (request, groupingSnapshot(requestId: snapshot.requestId, libraryId: snapshot.libraryId,
                                           manifestRevision: snapshot.manifestRevision, source: snapshot.source,
                                           days: Array(snapshot.days.dropLast()), algorithmVersion: snapshot.algorithmVersion,
                                           featureFingerprint: snapshot.featureFingerprint,
                                           evidenceFingerprint: snapshot.evidenceFingerprint,
                                           configFingerprint: snapshot.configFingerprint))
            }),
            ("整日成员与正常组倒序", { request, snapshot in
                var days = snapshot.days
                if let index = days.firstIndex(where: { $0.normalGroup != nil }), let normal = days[index].normalGroup {
                    days[index] = dayGrouping(dayKey: days[index].dayKey, orderedIds: days[index].orderedIds.reversed(),
                                              normalGroup: reviewGroup(groupId: normal.groupId, kind: .normal,
                                                                       memberIds: normal.memberIds.reversed(),
                                                                       minPairScore: nil, minPairFirst: nil, minPairSecond: nil),
                                              similarGroups: days[index].similarGroups,
                                              timeFallbackCount: days[index].timeFallbackCount,
                                              failures: days[index].failures, photoSummaries: days[index].photoSummaries,
                                              pairSummary: days[index].pairSummary)
                }
                return (request, groupingSnapshot(requestId: snapshot.requestId, libraryId: snapshot.libraryId,
                                                  manifestRevision: snapshot.manifestRevision, source: snapshot.source,
                                                  days: days, algorithmVersion: snapshot.algorithmVersion,
                                                  featureFingerprint: snapshot.featureFingerprint,
                                                  evidenceFingerprint: snapshot.evidenceFingerprint,
                                                  configFingerprint: snapshot.configFingerprint))
            }),
            ("跨日成员", { request, snapshot in
                var days = snapshot.days
                if days.count >= 2, let normal = days[0].normalGroup, let member = normal.memberIds.first,
                   let other = days[1].normalGroup {
                    days[0] = dayGrouping(dayKey: days[0].dayKey, orderedIds: days[0].orderedIds,
                                          normalGroup: reviewGroup(groupId: normal.groupId, kind: .normal,
                                                                   memberIds: Array(normal.memberIds.dropFirst()),
                                                                   minPairScore: nil, minPairFirst: nil, minPairSecond: nil),
                                          similarGroups: days[0].similarGroups,
                                          timeFallbackCount: days[0].timeFallbackCount, failures: days[0].failures,
                                          photoSummaries: days[0].photoSummaries, pairSummary: days[0].pairSummary)
                    days[1] = dayGrouping(dayKey: days[1].dayKey, orderedIds: days[1].orderedIds,
                                          normalGroup: reviewGroup(groupId: other.groupId, kind: .normal,
                                                                   memberIds: other.memberIds + [member],
                                                                   minPairScore: nil, minPairFirst: nil, minPairSecond: nil),
                                          similarGroups: days[1].similarGroups,
                                          timeFallbackCount: days[1].timeFallbackCount, failures: days[1].failures,
                                          photoSummaries: days[1].photoSummaries, pairSummary: days[1].pairSummary)
                }
                return (request, groupingSnapshot(requestId: snapshot.requestId, libraryId: snapshot.libraryId,
                                                  manifestRevision: snapshot.manifestRevision, source: snapshot.source,
                                                  days: days, algorithmVersion: snapshot.algorithmVersion,
                                                  featureFingerprint: snapshot.featureFingerprint,
                                                  evidenceFingerprint: snapshot.evidenceFingerprint,
                                                  configFingerprint: snapshot.configFingerprint))
            }),
            ("重复成员", { request, snapshot in
                var days = snapshot.days
                if let index = days.firstIndex(where: { $0.normalGroup != nil }), let normal = days[index].normalGroup,
                   let member = normal.memberIds.first {
                    days[index] = dayGrouping(dayKey: days[index].dayKey, orderedIds: days[index].orderedIds,
                                              normalGroup: reviewGroup(groupId: normal.groupId, kind: .normal,
                                                                       memberIds: normal.memberIds + [member],
                                                                       minPairScore: nil, minPairFirst: nil, minPairSecond: nil),
                                              similarGroups: days[index].similarGroups,
                                              timeFallbackCount: days[index].timeFallbackCount,
                                              failures: days[index].failures, photoSummaries: days[index].photoSummaries,
                                              pairSummary: days[index].pairSummary)
                }
                return (request, groupingSnapshot(requestId: snapshot.requestId, libraryId: snapshot.libraryId,
                                                  manifestRevision: snapshot.manifestRevision, source: snapshot.source,
                                                  days: days, algorithmVersion: snapshot.algorithmVersion,
                                                  featureFingerprint: snapshot.featureFingerprint,
                                                  evidenceFingerprint: snapshot.evidenceFingerprint,
                                                  configFingerprint: snapshot.configFingerprint))
            }),
            ("遗漏成员", { request, snapshot in
                var days = snapshot.days
                if let index = days.firstIndex(where: { $0.normalGroup != nil }), let normal = days[index].normalGroup,
                   normal.memberIds.count > 1 {
                    days[index] = dayGrouping(dayKey: days[index].dayKey, orderedIds: days[index].orderedIds,
                                              normalGroup: reviewGroup(groupId: normal.groupId, kind: .normal,
                                                                       memberIds: normal.memberIds.dropLast(),
                                                                       minPairScore: nil, minPairFirst: nil, minPairSecond: nil),
                                              similarGroups: days[index].similarGroups,
                                              timeFallbackCount: days[index].timeFallbackCount,
                                              failures: days[index].failures, photoSummaries: days[index].photoSummaries,
                                              pairSummary: days[index].pairSummary)
                }
                return (request, groupingSnapshot(requestId: snapshot.requestId, libraryId: snapshot.libraryId,
                                                  manifestRevision: snapshot.manifestRevision, source: snapshot.source,
                                                  days: days, algorithmVersion: snapshot.algorithmVersion,
                                                  featureFingerprint: snapshot.featureFingerprint,
                                                  evidenceFingerprint: snapshot.evidenceFingerprint,
                                                  configFingerprint: snapshot.configFingerprint))
            }),
            ("回退数错误", { request, snapshot in
                var days = snapshot.days
                if !days.isEmpty {
                    days[0] = dayGrouping(dayKey: days[0].dayKey, orderedIds: days[0].orderedIds,
                                          normalGroup: days[0].normalGroup, similarGroups: days[0].similarGroups,
                                          timeFallbackCount: days[0].timeFallbackCount + 1, failures: days[0].failures,
                                          photoSummaries: days[0].photoSummaries, pairSummary: days[0].pairSummary)
                }
                return (request, groupingSnapshot(requestId: snapshot.requestId, libraryId: snapshot.libraryId,
                                                  manifestRevision: snapshot.manifestRevision, source: snapshot.source,
                                                  days: days, algorithmVersion: snapshot.algorithmVersion,
                                                  featureFingerprint: snapshot.featureFingerprint,
                                                  evidenceFingerprint: snapshot.evidenceFingerprint,
                                                  configFingerprint: snapshot.configFingerprint))
            }),
            ("正常组换成另一唯一 ID", { request, snapshot in
                var days = snapshot.days
                if let index = days.firstIndex(where: { $0.normalGroup != nil }), let normal = days[index].normalGroup {
                    days[index] = dayGrouping(dayKey: days[index].dayKey, orderedIds: days[index].orderedIds,
                                              normalGroup: reviewGroup(groupId: normal.groupId + "-other", kind: .normal,
                                                                       memberIds: normal.memberIds, minPairScore: nil,
                                                                       minPairFirst: nil, minPairSecond: nil),
                                              similarGroups: days[index].similarGroups,
                                              timeFallbackCount: days[index].timeFallbackCount,
                                              failures: days[index].failures, photoSummaries: days[index].photoSummaries,
                                              pairSummary: days[index].pairSummary)
                }
                return (request, groupingSnapshot(requestId: snapshot.requestId, libraryId: snapshot.libraryId,
                                                  manifestRevision: snapshot.manifestRevision, source: snapshot.source,
                                                  days: days, algorithmVersion: snapshot.algorithmVersion,
                                                  featureFingerprint: snapshot.featureFingerprint,
                                                  evidenceFingerprint: snapshot.evidenceFingerprint,
                                                  configFingerprint: snapshot.configFingerprint))
            }),
            ("跳过核心的快照带指纹", { request, snapshot in
                var photos = request.photos
                photos = photos.map { photo in
                    var copy = photo
                    copy.captured = .missing
                    return copy
                }
                let unknown = dayGrouping(dayKey: "", orderedIds: photos.map(\.id),
                                          normalGroup: reviewGroup(groupId: stableGroupId(kind: .normal, libraryId: request.libraryId,
                                                                                            dayKey: "", memberIds: photos.map(\.id)),
                                                                   kind: .normal, memberIds: photos.map(\.id),
                                                                   minPairScore: nil, minPairFirst: nil, minPairSecond: nil),
                                          similarGroups: [], timeFallbackCount: 0, failures: [],
                                          photoSummaries: nil, pairSummary: nil)
                let derived = groupingRequest(requestId: request.requestId, libraryId: request.libraryId,
                                              manifestRevision: request.manifestRevision, rootIdentity: request.rootIdentity,
                                              photos: photos)
                return (derived, groupingSnapshot(requestId: snapshot.requestId, libraryId: snapshot.libraryId,
                                                  manifestRevision: snapshot.manifestRevision, source: .similarity,
                                                  days: [unknown], algorithmVersion: "1.0.0",
                                                  featureFingerprint: "x", evidenceFingerprint: nil,
                                                  configFingerprint: nil))
            }),
        ]
        for (label, mutate) in resultCases {
            run.bridge.deriveResult { request, snapshot in mutate(request, snapshot) }
            let outcome = await store.reanalyzeForCheck(source: .similarity)
            run.bridge.deriveResult(nil)
            switch outcome {
            case .failed(let failure):
                log.expect(!failure.message.isEmpty, "快照侧「\(label)」被拒绝（实测：\(failure.message)）")
            case .published:
                log.fail("快照侧「\(label)」未被拒绝")
            case .cancelled:
                log.fail("快照侧「\(label)」被取消")
            }
            log.expect(store.state.snapshot?.requestId == snapshot.requestId, "快照侧「\(label)」拒绝后原快照保留")
        }
        try await deliveryScenarios.latePublication(run, log, times)
    }

    @MainActor
    static func e05(_ run: checkRun, _ log: checkRecorder) async throws {
        let store = run.makeStore()
        guard case .published = try await checkFlow.openSample(run, store, "alpineTrip", mode: .pick) else {
            log.fail("山野之行未发布快照")
            return
        }
        let likeId = try checkFlow.photoId(store, "DSC_4142.JPG")
        store.send(.switchMode(.preview))
        store.send(.selectPhoto(likeId))
        store.send(.toggleLike)
        log.expect(store.state.reviews.photo(likeId).liked && store.state.reviews.photo(likeId).likeRevision == 1,
                   "预览喜欢 4142，修订号为 1")
        store.send(.switchMode(.pick))
        store.send(.selectDay("2026-06-16"))
        log.expect(store.state.selectedDayKey == "2026-06-16", "切换到 6 月 16 日")
        store.send(.selectDay("2026-06-18"))
        let normal = try checkFlow.group(store, day: "2026-06-18", kind: .normal)
        log.expect(checkFlow.displayNames(store, normal.memberIds) == ["DSC_4142.JPG", "DSC_4145.JPG", "DSC_4146.JPG"],
                   "6 月 18 日正常组为 4142、4145、4146")
        checkFlow.openGroup(store, day: "2026-06-18", groupId: normal.groupId)
        log.expect(store.state.route == .review, "进入组内挑选")
        log.expect(checkFlow.pending(store, normal).count == 3, "待选 3 张")
        store.send(.decide(.delete))
        store.send(.decide(.likeAndKeep))
        store.send(.decide(.keep))
        let counts = checkFlow.counts(store, normal)
        log.expect(counts.processed == 3 && counts.kept == 2 && counts.liked == 1 && counts.deleted == 1,
                   "进度 3/3，保留 2、喜欢 1、删除 1（实测 \(counts.processed)/\(counts.total)、保留 \(counts.kept)、喜欢 \(counts.liked)、删除 \(counts.deleted)）")
        log.expect(store.state.route == .buffer, "待选为零后进入完成缓冲页")
        store.send(.undo)
        let afterUndo = checkFlow.counts(store, normal)
        log.expect(afterUndo.processed == 2, "撤回后进度 2/3（实测 \(afterUndo.processed)）")
        log.expect(store.state.route == .review, "撤回后回到组内挑选")
        store.send(.back)
        log.expect(store.state.route == .groups, "返回日期页")
        checkFlow.openGroup(store, day: "2026-06-18", groupId: normal.groupId)
        log.expect(checkFlow.pending(store, normal).count == 1, "再次进入仍可继续挑选")
        store.send(.switchMode(.preview))
        log.expect(store.state.route == .preview, "切回预览")
        log.expect(store.state.reviews.photo(likeId).disposition == .deleted, "预览中 4142 仍为删除标记")
        log.skip("日期滚入视区、心形与手势提示需要真实界面，本命令行检查未执行")
    }

    @MainActor
    static func e06(_ run: checkRun, _ log: checkRecorder) async throws {
        let store = run.makeStore()
        guard case .published = try await checkFlow.openSample(run, store, "alpineTrip", mode: .pick) else {
            log.fail("山野之行未发布快照")
            return
        }
        let group = try checkFlow.group(store, day: "2026-06-18", kind: .similar, index: 0)
        log.expect(checkFlow.displayNames(store, group.memberIds) == ["DSC_4138.JPG", "DSC_4139.JPG", "DSC_4140.JPG", "DSC_4141.JPG"],
                   "首个四张组为 4138–4141")
        checkFlow.openGroup(store, day: "2026-06-18", groupId: group.groupId)
        log.expect(store.state.pendingIds.prefix(2).map { checkFlow.displayNames(store, [$0])[0] } == ["DSC_4138.JPG", "DSC_4139.JPG"],
                   "初始左侧 4138、右侧 4139")
        store.send(.decide(.keepRight))
        log.expect(checkFlow.displayNames(store, checkFlow.pending(store, group)) == ["DSC_4139.JPG", "DSC_4140.JPG", "DSC_4141.JPG"],
                   "留右后队列为 4139、4140、4141")
        store.send(.decide(.keepBoth))
        guard case .template(let left, let right) = store.state.dialog else {
            log.fail("待选超过两张时未弹出模板选择")
            return
        }
        log.expect(checkFlow.displayNames(store, [left, right]) == ["DSC_4139.JPG", "DSC_4140.JPG"], "模板弹窗左右为 4139、4140")
        store.send(.dismissDialog)
        log.expect(store.state.dialog == nil && checkFlow.pending(store, group).count == 3, "取消模板弹窗不发生事务")
        store.send(.decide(.keepBoth))
        store.send(.chooseTemplate(left))
        log.expect(store.state.route == .buffer, "确认模板后进入完成缓冲页")
        log.expect(store.state.reviews.group(group.groupId).templatePhotoId == group.memberIds[3],
                   "自动保留 4141 并以它为模板")
        log.expect(store.state.reviews.coverIds(for: group).first == group.memberIds[3], "封面为 4141")
        if let step = store.state.reviews.group(group.groupId).history.last {
            log.expect(reviewEngine.showsAutoKeepNotice(step), "本步处理三张并显示自动保留提示")
        } else {
            log.fail("缺少撤回历史")
        }
        store.send(.undo)
        log.expect(checkFlow.pending(store, group) == Array(group.memberIds.dropFirst()),
                   "撤回都保留及自动保留后恢复 [4139,4140,4141]")
        log.expect(store.state.reviews.group(group.groupId).templatePhotoId == nil, "恢复确认模板前的无模板状态")
        store.send(.undo)
        log.expect(checkFlow.pending(store, group) == group.memberIds, "第二次撤回恢复四张")
        log.expect(store.state.reviews.group(group.groupId).templatePhotoId == nil, "第二次撤回后无模板")

        store.send(.decide(.keepBoth))
        guard case .template(let left2, let right2) = store.state.dialog else {
            log.fail("第二条路径未弹出模板选择")
            return
        }
        store.send(.chooseTemplate(right2))
        log.expect(checkFlow.displayNames(store, checkFlow.pending(store, group)) == ["DSC_4140.JPG", "DSC_4141.JPG"],
                   "都保留后剩 [4140,4141]")
        log.expect(store.state.reviews.group(group.groupId).templatePhotoId == group.memberIds[1], "模板为 4139")
        store.send(.decide(.keepLeft))
        log.expect(store.state.route == .buffer, "最后两张留左后进入缓冲页")
        log.expect(store.state.reviews.group(group.groupId).templatePhotoId == group.memberIds[2],
                   "自动保留 4140 并以它为模板")
        if let step = store.state.reviews.group(group.groupId).history.last {
            log.expect(!reviewEngine.showsAutoKeepNotice(step), "本步处理两张，不显示自动保留提示")
        }
        _ = left2
    }

    @MainActor
    static func e07(_ run: checkRun, _ log: checkRecorder) async throws {
        let store = run.makeStore()
        guard case .published = try await checkFlow.openSample(run, store, "alpineTrip", mode: .pick) else {
            log.fail("山野之行未发布快照")
            return
        }
        let group = try checkFlow.group(store, day: "2026-06-18", kind: .similar, index: 0)
        checkFlow.openGroup(store, day: "2026-06-18", groupId: group.groupId)
        store.send(.decide(.keepBoth))
        guard case .template(_, let initialRight) = store.state.dialog else {
            log.fail("未弹出模板选择")
            return
        }
        store.send(.chooseTemplate(initialRight))
        store.send(.decide(.keepLeft))
        log.expect(store.state.route == .buffer && store.state.reviews.group(group.id).templatePhotoId == group.memberIds[2],
                   "最后两张留左后自动保留 4140 并更新模板")
        store.send(.undo)
        log.expect(checkFlow.displayNames(store, checkFlow.pending(store, group)) == ["DSC_4140.JPG", "DSC_4141.JPG"],
                   "第一次撤回恢复 [4140,4141]")
        log.expect(store.state.reviews.group(group.groupId).templatePhotoId == group.memberIds[1], "恢复 4139 模板封面")
        store.send(.undo)
        log.expect(checkFlow.pending(store, group) == group.memberIds, "第二次撤回恢复四张")
        log.expect(store.state.reviews.coverIds(for: group).first == group.memberIds[0], "恢复默认 4138 封面")

        store.send(.decide(.keepBoth))
        guard case .template(_, let right) = store.state.dialog else {
            log.fail("未弹出模板选择")
            return
        }
        store.send(.chooseTemplate(right))
        store.send(.decide(.keepBoth))
        log.expect(store.state.route == .buffer, "最后两张全留后进入缓冲页")
        log.expect(store.state.reviews.group(group.groupId).templatePhotoId == group.memberIds[1], "最后两张全留沿用 4139 模板")
        store.send(.undo)
        store.send(.decide(.deleteBoth))
        log.expect(store.state.route == .buffer, "最后两张全不选后进入缓冲页")
        log.expect(store.state.reviews.group(group.groupId).templatePhotoId == group.memberIds[1], "最后两张全不选沿用 4139 模板")
        store.send(.undo)
        store.send(.undo)
        log.expect(checkFlow.pending(store, group) == group.memberIds, "连续撤回回到四张")

        let pair = try checkFlow.group(store, day: "2026-06-18", kind: .similar, index: 1)
        log.expect(checkFlow.displayNames(store, pair.memberIds) == ["DSC_4143.JPG", "DSC_4144.JPG"], "两张组为 4143、4144")
        checkFlow.openGroup(store, day: "2026-06-18", groupId: pair.groupId)
        for (label, decision, kept) in [("留左", reviewDecision.keepLeft, [0]), ("留右", .keepRight, [1]),
                                        ("全留", .keepBoth, [0, 1]), ("全不选", .deleteBoth, [])] {
            store.send(.decide(decision))
            let counts = checkFlow.counts(store, pair)
            log.expect(counts.kept == kept.count, "两张组\(label)后保留 \(kept.count) 张（实测 \(counts.kept)）")
            log.expect(store.state.route == .buffer, "两张组\(label)后进入缓冲页")
            store.send(.undo)
            log.expect(checkFlow.pending(store, pair) == pair.memberIds, "两张组\(label)撤回后恢复两张")
        }

        let trio = try checkFlow.group(store, day: "2026-06-17", kind: .similar, index: 0)
        log.expect(trio.memberIds.count == 3, "6 月 17 日三张组（实测 \(trio.memberIds.count)）")
        checkFlow.openGroup(store, day: "2026-06-17", groupId: trio.groupId)
        store.send(.decide(.deleteBoth))
        log.expect(store.state.route == .buffer, "三张组全不选后进入缓冲页")
        if let step = store.state.reviews.group(trio.groupId).history.last {
            log.expect(step.changes.count == 3 && reviewEngine.showsAutoKeepNotice(step),
                       "三张组一次处理三张并提示自动保留末张（实测 \(step.changes.count) 项）")
        } else {
            log.fail("三张组缺少撤回历史")
        }
        store.send(.undo)
        log.expect(checkFlow.pending(store, trio) == trio.memberIds, "三张组一次撤回恢复全部")
    }

    @MainActor
    static func e08(_ run: checkRun, _ log: checkRecorder) async throws {
        for session in ["甲", "乙"] {
            let store = run.makeStore()
            guard case .published = try await checkFlow.openSample(run, store, "alpineTrip", mode: .pick) else {
                log.fail("\(session) 未发布快照")
                continue
            }
            let likeId = try checkFlow.photoId(store, "DSC_4142.JPG")
            let normal = try checkFlow.group(store, day: "2026-06-18", kind: .normal)
            store.send(.switchMode(.preview))
            store.send(.selectPhoto(likeId))
            store.send(.toggleLike)
            checkFlow.openGroup(store, day: "2026-06-18", groupId: normal.groupId)
            store.send(.decide(.delete))
            log.expect(store.state.reviews.photo(likeId).disposition == .deleted, "\(session) 挑选删除 4142")
            if session == "乙" {
                store.send(.switchMode(.preview))
                store.send(.selectPhoto(likeId))
                store.send(.toggleLike)
                store.send(.toggleLike)
                checkFlow.openGroup(store, day: "2026-06-18", groupId: normal.groupId)
            }
            store.send(.undo)
            let state = store.state.reviews.photo(likeId)
            log.expect(state.disposition == .pending, "\(session) 撤回后恢复 pending")
            log.expect(checkFlow.pending(store, normal).first == likeId, "\(session) 撤回后恢复原队首")
            let counts = checkFlow.counts(store, normal)
            let library = checkFlow.libraryCounts(store)
            log.expect(counts.processed == 0 && counts.deleted == 0 && library.processed == 0 && library.deleted == 0,
                       "\(session) 组、日与全库已处理及删除数归零")
            if session == "甲" {
                log.expect(state.liked && state.likeRevision == 1 && counts.liked == 1 && library.liked == 1,
                           "甲恢复喜欢，修订号 1，各级喜欢数 1")
            } else {
                log.expect(!state.liked && state.likeRevision == 3 && counts.liked == 0 && library.liked == 0,
                           "乙保持未喜欢，修订号 3，各级喜欢数 0（实测修订号 \(state.likeRevision)）")
            }
        }
    }

    @MainActor
    static func e09(_ run: checkRun, _ log: checkRecorder) async throws {
        let store = run.makeStore()
        guard case .published = try await checkFlow.openSample(run, store, "alpineTrip", mode: .pick) else {
            log.fail("山野之行未发布快照")
            return
        }
        let router = inputRouter(store: store)
        let normal = try checkFlow.group(store, day: "2026-06-18", kind: .normal)
        checkFlow.openGroup(store, day: "2026-06-18", groupId: normal.groupId)
        var clock: TimeInterval = 1000

        func scroll(_ dx: CGFloat, _ dy: CGFloat, phase: NSEvent.Phase = [], momentum: NSEvent.Phase = [],
                    advance: TimeInterval = 0.02) {
            clock += advance
            router.handleScroll(inputScroll(deltaX: dx, deltaY: dy, precise: true, inverted: true, phase: phase,
                                           momentum: momentum, flags: [], timestamp: clock))
        }

        log.expect(!store.state.canUndo, "初次进入正常组时没有撤回记录")
        router.perform(.undo)
        log.expect(store.state.pendingIds == normal.memberIds, "空历史撤回不改变待选队列")
        scroll(47, 0, phase: .began)
        scroll(0, 0, phase: .ended)
        scroll(-30, 0, phase: .began)
        scroll(50, 0)
        var counts = checkFlow.counts(store, normal)
        log.expect(counts.kept == 1 && counts.deleted == 0, "左 30 右 50 的同一手势只触发一次保留（实测保留 \(counts.kept)、删除 \(counts.deleted)）")

        let before = checkFlow.counts(store, normal).processed
        scroll(0, 60, phase: .began)
        scroll(10, 10, phase: .began)
        log.expect(checkFlow.counts(store, normal).processed == before, "纵向占优与两轴相等不累计、不触发")

        scroll(47, 0, phase: .began)
        scroll(0, 0, phase: .ended)
        log.expect(checkFlow.counts(store, normal).processed == before, "47 pt 结束无动作")
        scroll(-47, 0, phase: .began)
        log.expect(checkFlow.counts(store, normal).processed == before, "新手势从零开始，47 pt 仍不触发")
        scroll(-1, 0)
        counts = checkFlow.counts(store, normal)
        log.expect(counts.deleted == 1, "累计到 48 pt 触发一次删除（实测删除 \(counts.deleted)）")

        scroll(48, 16, phase: .began)
        log.expect(store.state.route == .buffer, "第三次决策后进入缓冲页")
        scroll(80, 0)
        scroll(80, 0, momentum: .changed)
        log.expect(store.state.route == .buffer, "同手势余量与惯性事件不退出缓冲页")

        scroll(47, 0, phase: .began)
        log.expect(store.state.route == .buffer, "缓冲页横向 47 pt 留在原页")
        scroll(1, 0)
        log.expect(store.state.route == .groups, "缓冲页横向达到 48 pt 返回分组")

        checkFlow.openGroup(store, day: "2026-06-18", groupId: normal.groupId)
        store.send(.undo)
        store.send(.decide(.keep))
        log.expect(store.state.route == .buffer, "再次进入缓冲页")
        scroll(0, 30, phase: .began)
        log.expect(store.state.route == .groups, "缓冲页新手势纵向占优立即返回")

        checkFlow.openGroup(store, day: "2026-06-18", groupId: normal.groupId)
        log.expect(store.state.route == .buffer && store.state.canUndo, "完成组重新进入缓冲页，保留撤回历史")
        router.perform(.openFolder)
        log.expect(store.state.route == .buffer && store.state.dialog == nil, "缓冲页不响应打开目录命令")
        router.perform(.undo)
        log.expect(store.state.route == .review && checkFlow.counts(store, normal).processed == 2, "撤回末次决策后恢复挑选")
        store.send(.help)
        log.expect(store.state.dialog == .shortcuts, "打开快捷键弹窗")
        router.perform(.decide(.delete))
        log.expect(checkFlow.counts(store, normal).processed == 2, "弹窗期间决策不穿透")
        store.send(.dismissDialog)
        log.skip("键盘重复、组合键、输入法与鼠标多击序列需要真实按键窗口与事件监视器，本命令行检查未执行")
    }

    @MainActor
    static func e10(_ run: checkRun, _ log: checkRecorder) async throws {
        guard let scan = run.fixtureRoot("scan") else {
            log.skip("缺少 scan 样本")
            return
        }
        let single = try run.workDirectory("e10-single")
        try FileManager.default.copyItem(at: run.fixturesRoot.appendingPathComponent("scan/amb.JPG"),
                                         to: single.appendingPathComponent("only.JPG"))
        let store = run.makeStore()
        guard case .published = try await checkFlow.openSample(run, store, "alpineTrip", mode: .pick) else {
            log.fail("山野之行未发布快照")
            return
        }
        let normal = try checkFlow.group(store, day: "2026-06-18", kind: .normal)
        checkFlow.openGroup(store, day: "2026-06-18", groupId: normal.groupId)
        store.send(.decide(.keep))
        let head = checkFlow.pending(store, normal).first
        log.expect(head != nil && !store.state.reviews.group(normal.groupId).history.isEmpty, "原组已保留一张且历史非空")

        func restored(_ label: String) {
            log.expect(store.state.route == .review && store.state.selectedGroupId == normal.groupId
                       && checkFlow.pending(store, normal).first == head
                       && !store.state.reviews.group(normal.groupId).history.isEmpty,
                       "\(label) 恢复原组、队首与历史")
        }

        store.send(.openDirectory(run.input))
        store.send(.cancel)
        restored("扫描阶段取消")

        guard case .ready = try await run.openCandidate(store, scan) else {
            log.fail("候选未就绪")
            return
        }
        store.send(.dismissDialog)
        restored("模式弹窗取消")

        guard case .ready(let importId) = try await run.openCandidate(store, scan) else {
            log.fail("候选未就绪")
            return
        }
        store.send(.chooseMode(.candidate(importId), .preview))
        store.send(.cancel)
        restored("确认复核阶段取消")

        for mode in [libraryMode.preview, libraryMode.pick] {
            let root = try run.workDirectory("e10-missing-\(mode == .preview ? "preview" : "pick")")
            try FileManager.default.copyItem(at: run.fixturesRoot.appendingPathComponent("scan/amb.JPG"),
                                             to: root.appendingPathComponent("only.JPG"))
            guard case .ready(let id) = try await run.openCandidate(store, root) else {
                log.fail("单源候选未就绪")
                return
            }
            try FileManager.default.moveItem(at: root.appendingPathComponent("only.JPG"),
                                             to: root.appendingPathComponent("moved.JPG"))
            let outcome = try await run.acceptCandidate(store, id, mode: mode)
            log.expect({ if case .failed = outcome { return true }; return false }(),
                       "模式弹窗期间移走唯一源后确认\(mode == .preview ? "预览" : "挑选")被拒绝")
            restored("唯一源消失后")
        }

        let cancelStore = run.makeStore()
        _ = try await checkFlow.importLibrary(run, cancelStore, scan, mode: .preview)
        guard let revision = cancelStore.state.library?.revision else {
            log.fail("取消分析用的图库未被接受")
            return
        }
        let once = checkOnce()
        run.bridge.onProgress { progress in
            guard progress.stage == .analysis, progress.photosDone > 0 || progress.pairsDone > 0, once.take() else { return }
            Task { @MainActor in cancelStore.send(.cancel) }
        }
        let outcome = await cancelStore.reanalyzeForCheck(source: .similarity)
        run.bridge.onProgress(nil)
        log.expect({ if case .cancelled = outcome { return true }; return false }(), "计算期间取消使请求失效")
        log.expect(cancelStore.state.route == .home, "取消后回到首页")
        guard case .mode(.current(let libraryId, let currentRevision, let dialogId)) = cancelStore.state.dialog else {
            log.fail("取消后未展示当前会话弹窗")
            return
        }
        log.expect(libraryId == cancelStore.state.library?.manifest.libraryId && currentRevision == revision,
                   "当前会话弹窗绑定图库与清单版本")
        cancelStore.send(.chooseMode(.current(libraryId: libraryId, revision: currentRevision, dialogId: dialogId), .preview))
        log.expect(cancelStore.state.dialog == nil && cancelStore.state.route == .preview, "选择预览后恢复预览")
        cancelStore.send(.chooseMode(.current(libraryId: libraryId, revision: currentRevision, dialogId: dialogId), .preview))
        log.expect(cancelStore.state.dialog == nil, "已消费的弹窗标识再次提交无效")
        _ = outcome

        store.send(.openDirectory(scan))
        store.send(.windowClosed)
        log.expect(store.state.dialog == nil && store.state.progress == nil, "关窗清除候选、弹窗与忙碌")
        store.send(.windowReopened)
        restored("候选中关窗重开")
        store.send(.undo)
        log.expect(store.state.pendingIds == normal.memberIds && !store.state.canUndo, "关窗重开后可实际撤回原组决策")
        store.send(.windowClosed)
        store.send(.windowReopened)
        log.expect(store.state.library != nil, "普通页面关窗重开保留会话")
        try await deliveryScenarios.candidates(run, log, run.fixtureRoot("load") ?? run.input)
        try await deliveryScenarios.cancelFirstPick(run, log, scan)
        try await deliveryScenarios.retryAfterChange(run, log)
        log.skip("⌘O 目录选择器与真实窗口关闭事件需要界面，本命令行检查以 openDirectory 与 windowClosed 入口覆盖")
    }

    @MainActor
    static func e11(_ run: checkRun, _ log: checkRecorder) async throws {
        let coordinator = resourceCoordinator.shared
        coordinator.resetPeaks()
        let store = run.makeStore()
        let started = Date()
        _ = try await checkFlow.importLibrary(run, store, run.input, mode: .preview)
        let scanSeconds = Date().timeIntervalSince(started)
        log.measured("真实图库扫描与确认复核耗时", String(format: "%.2f", scanSeconds) + " 秒")
        guard let library = store.state.library else {
            log.fail("真实图库未被接受")
            return
        }
        let ids = library.manifest.photos.prefix(24).map(\.id)
        for id in ids {
            _ = try await store.image(for: displayRequest(revision: library.revision, photoId: id, source: .jpeg,
                                                          role: .thumbnail, longEdge: 320))
        }
        for id in ids.prefix(6) {
            _ = try await store.image(for: displayRequest(revision: library.revision, photoId: id, source: .jpeg,
                                                          role: .single, longEdge: 2048))
        }
        try await run.waitUntil("解码结束", timeout: 30) { coordinator.usage().decode.running == 0 }
        let usage = coordinator.usage()
        log.expect(usage.decode.peakRunning <= 2, "解码并发峰值不超过 2（实测 \(usage.decode.peakRunning)）")
        log.expect(usage.rawDecode.peakRunning <= 1, "RAW 全解码并发峰值不超过 1（实测 \(usage.rawDecode.peakRunning)）")
        log.expect(usage.peakDecodeWaitKeys <= 32, "等待队列不同键峰值不超过 32（实测 \(usage.peakDecodeWaitKeys)）")
        log.expect(usage.peakDecodeBytes <= 384 << 20, "在途解码字节峰值不超过 384 MiB（实测 \(usage.peakDecodeBytes)）")
        log.expect(usage.decode.running == 0 && usage.decode.waiting == 0, "队列排空后解码执行与等待归零")
        let images = photoImageService.shared.usage()
        log.expect(images.peakThumbnailCacheBytes <= 64 << 20 && images.peakMainCacheBytes <= 256 << 20
                   && images.peakVisibleBytes <= 256 << 20,
                   "缩略图、主图与可见图峰值分别为 \(images.peakThumbnailCacheBytes)、\(images.peakMainCacheBytes)、\(images.peakVisibleBytes) 字节，均在预算内")
        log.measured("进程常驻内存峰值", "\(checkSupport.peakResidentBytes() >> 20) MiB")
        log.measured("缓存条目", "缩略图 \(images.thumbnailCacheCount)、主图 \(images.mainCacheCount)、合并请求 \(images.coalescedRequests)、淘汰 \(images.evictedEntries)")
        if let load = run.fixtureRoot("load") {
            try await loadScenarios.browse(run, log, load)
        } else {
            log.skip("load/ 的 408 张三轮浏览与可见图预算不足需要 --heavy，本次未执行")
        }
    }

    @MainActor
    static func e12(_ run: checkRun, _ log: checkRecorder) async throws {
        let names = try checkSupport.fileNames(run.samplesRoot)
        var decoded = 0
        var sizes: [String] = []
        for name in names {
            let url = run.samplesRoot.appendingPathComponent(name)
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                log.fail("资源无法打开：\(name)")
                continue
            }
            let index = CGImageSourceGetPrimaryImageIndex(source)
            guard index < CGImageSourceGetCount(source),
                  let image = CGImageSourceCreateImageAtIndex(source, index,
                                                              [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
                  image.width > 0, image.height > 0 else {
                log.fail("资源无法解码：\(name)")
                continue
            }
            decoded += 1
            sizes.append("\(name) \(image.width)×\(image.height)")
        }
        log.expect(names.count == 24 && decoded == 24, "24 份示例资源全部可解码（实测 \(decoded)/\(names.count)）")
        log.measured("资源尺寸", sizes.joined(separator: "；"))

        let expected: [(String, String, Int, Int, String)] = [
            ("alpineTrip", "山野之行", 19, 3, "DSC_4146.JPG"),
            ("tokyoStreet", "东京街头", 11, 2, "DSC_2680.JPG"),
            ("coastWalk", "海岸漫游", 11, 2, "DSC_1526.JPG"),
        ]
        for (id, name, count, days, first) in expected {
            let store = run.makeStore()
            guard case .published(let snapshot) = try await checkFlow.openSample(run, store, id, mode: .pick) else {
                log.fail("\(name) 未发布快照")
                continue
            }
            let photos = store.state.manifest?.photos ?? []
            log.expect(photos.count == count, "\(name) 共 \(count) 张（实测 \(photos.count)）")
            log.expect(snapshot.days.count == days, "\(name) 共 \(days) 个拍摄日（实测 \(snapshot.days.count)）")
            log.expect(photos.first?.displayName == first, "\(name) 预览首张为 \(first)（实测 \(photos.first?.displayName ?? "无")）")
            log.expect(snapshot.source == .sample, "\(name) 使用预置分组")
            if id == "alpineTrip" {
                let group = try checkFlow.group(store, day: "2026-06-18", kind: .similar, index: 0)
                log.expect(checkFlow.displayNames(store, group.memberIds) == ["DSC_4138.JPG", "DSC_4139.JPG", "DSC_4140.JPG", "DSC_4141.JPG"],
                           "山野之行 6 月 18 日四张组顺序为 4138–4141")
                let normal = try checkFlow.group(store, day: "2026-06-18", kind: .normal)
                log.expect(checkFlow.displayNames(store, normal.memberIds) == ["DSC_4142.JPG", "DSC_4145.JPG", "DSC_4146.JPG"],
                           "山野之行 6 月 18 日正常组为 4142、4145、4146")
                if let day16 = checkFlow.day(store, "2026-06-16") {
                    log.expect(day16.similarGroups.count == 1 && day16.normalGroup?.memberIds.count == 1,
                               "6 月 16 日为单相似组加单张正常组")
                }
                store.send(.switchMode(.preview))
                log.expect(store.state.route == .preview, "切到预览")
                store.send(.switchMode(.pick))
                checkFlow.openGroup(store, day: "2026-06-18", groupId: normal.groupId)
                store.send(.decide(.keep))
                log.expect(checkFlow.counts(store, normal).kept == 1, "组内保留一张")
                store.send(.undo)
                log.expect(checkFlow.counts(store, normal).processed == 0, "撤回后恢复")
                store.send(.back)
                store.send(.back)
                log.expect(store.state.route == .home, "返回首页")
                store.send(.resumeLibrary)
                log.expect(store.state.route == .groups, "从首页恢复当前图库")
            }
        }
        log.note("原片核对在全部场景结束后由入口统一执行并并入本项")
    }
}
