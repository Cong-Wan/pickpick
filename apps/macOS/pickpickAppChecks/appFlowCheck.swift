// version: 1.2
// author: wilbur
// decription: 独立集成检查程序入口：按 E01–E12 与 S01–S10 用生产模块、真实应用资源与真实文件执行可复现检查

import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO

enum checkStatus: String, Codable, Sendable { case passed, failed, notExecuted }

struct checkItem: Codable, Sendable {
    let status: checkStatus
    let message: String
}

struct checkRecord: Codable, Sendable {
    let id: String
    let title: String
    let status: checkStatus
    let startedAt: String
    let durationSeconds: Double
    let items: [checkItem]
    let evidence: [String]
    let log: String
}

enum checkError: LocalizedError {
    case setup(String)
    case step(String)
    case timeout(String)

    var errorDescription: String? {
        switch self {
        case .setup(let text), .step(let text), .timeout(let text): return text
        }
    }
}

struct fileFact: Codable, Sendable, Equatable {
    let size: UInt64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int
    let digest: String
}

struct checkOptions: Sendable {
    let app: URL
    let input: URL
    let output: URL
    let only: Set<String>
    let heavy: Bool
    let changes: Bool
    let resourceErrors: Bool
    let fixtureGroups: Set<checkFixtures.group>
    let arguments: [String]

    static let allScenarioIds = ["E01", "E02", "E03", "E04", "E05", "E06", "E07", "E08", "E09", "E10", "E11", "E12",
                                 "S01", "S02", "S03", "S04", "S05", "S06", "S07", "S08", "S09", "S10"]

    static func parse(_ arguments: [String]) throws -> checkOptions {
        var app: String?
        var input: String?
        var output: String?
        var only: Set<String> = []
        var heavy = false
        var changes = false
        var resourceErrors = false
        var groups: Set<checkFixtures.group> = [.times, .pairedTimes, .scan, .formats, .days, .lowPair, .access,
                                                .names, .orientation, .damaged, .sameDay]
        var index = 1
        while index < arguments.count {
            let key = arguments[index]
            func value() throws -> String {
                guard index + 1 < arguments.count else { throw checkError.setup("参数 \(key) 缺少取值") }
                index += 1
                return arguments[index]
            }
            switch key {
            case "--app": app = try value()
            case "--input": input = try value()
            case "--output": output = try value()
            case "--only":
                for token in try value().split(separator: ",") {
                    let id = token.uppercased()
                    guard allScenarioIds.contains(id) else { throw checkError.setup("未知的检查编号：\(id)") }
                    only.insert(id)
                }
            case "--fixtures":
                var selected: Set<checkFixtures.group> = []
                for token in try value().split(separator: ",") {
                    guard let group = checkFixtures.group(rawValue: String(token)) else {
                        throw checkError.setup("未知的样本组：\(token)")
                    }
                    selected.insert(group)
                }
                groups = selected
            case "--heavy": heavy = true
            case "--changes": changes = true
            case "--resourceErrors":
                resourceErrors = true
            default:
                throw checkError.setup("未知参数：\(key)")
            }
            index += 1
        }
        guard let app, let input, let output else {
            throw checkError.setup("用法：appFlowCheck --app <pickpick.app> --input <只读图库> --output <全新目录>"
                                   + " [--only E02,S03] [--fixtures times,scan] [--heavy] [--changes] [--resourceErrors]")
        }
        if heavy {
            if only.isEmpty || !only.isDisjoint(with: ["E02", "E04", "E10", "E11"]) { groups.insert(.load) }
            if only.isEmpty || only.contains("S08") { groups.formUnion([.sameDay, .loadSameDay, .loadThreeDays, .loadThousand]) }
        }
        if changes { groups.formUnion([.changes, .access, .scan]) }
        return checkOptions(app: URL(fileURLWithPath: app).standardizedFileURL,
                            input: URL(fileURLWithPath: input, isDirectory: true).standardizedFileURL,
                            output: URL(fileURLWithPath: output, isDirectory: true).standardizedFileURL,
                            only: only.isEmpty ? Set(allScenarioIds) : only,
                            heavy: heavy, changes: changes, resourceErrors: resourceErrors,
                            fixtureGroups: groups, arguments: arguments)
    }
}

struct checkStageEvent: Sendable {
    let stage: appFlowCheckStage
    let requestId: UUID
}

struct checkPlan {
    let config: similarityBridgeConfig
    let derivation: similarityBridgeCheckDerivation

    static let coreDefault = checkPlan(config: .coreDefault, derivation: .none)
}

final class checkBridge: @unchecked Sendable {
    private let lock = NSLock()
    private let outputDirectory: URL
    private var plans: [UUID: checkPlan] = [:]
    private var stageHandler: (@Sendable (appFlowCheckStage, UUID) async -> Void)?
    private var progressHandler: (@Sendable (groupingProgress) -> Void)?
    private var requestDeriver: (@Sendable (groupingRequest) async throws -> groupingRequest)?
    private var resultDeriver: (@Sendable (groupingRequest, groupingSnapshot) async throws
                                -> (groupingRequest, groupingSnapshot))?
    private var stages: [checkStageEvent] = []
    private var progressLog: [groupingProgress] = []

    init(outputDirectory: URL) {
        self.outputDirectory = outputDirectory
    }

    func plan(requestId: UUID, config: similarityBridgeConfig = .coreDefault,
              derivation: similarityBridgeCheckDerivation = .none) {
        lock.lock()
        plans[requestId] = checkPlan(config: config, derivation: derivation)
        lock.unlock()
    }

    private func takePlan(_ requestId: UUID) -> checkPlan {
        lock.withLock { plans.removeValue(forKey: requestId) ?? .coreDefault }
    }

    func onStage(_ handler: (@Sendable (appFlowCheckStage, UUID) async -> Void)?) {
        lock.lock()
        stageHandler = handler
        lock.unlock()
    }

    func onProgress(_ handler: (@Sendable (groupingProgress) -> Void)?) {
        lock.lock()
        progressHandler = handler
        lock.unlock()
    }

    func deriveRequest(_ handler: (@Sendable (groupingRequest) async throws -> groupingRequest)?) {
        lock.lock()
        requestDeriver = handler
        lock.unlock()
    }

    func deriveResult(_ handler: (@Sendable (groupingRequest, groupingSnapshot) async throws
                                   -> (groupingRequest, groupingSnapshot))?) {
        lock.lock()
        resultDeriver = handler
        lock.unlock()
    }

    @MainActor
    func install(on store: appStore) {
        store.checkHooks.onStage = { [self] stage, requestId in
            if stage == .beforeProvider { register(requestId: requestId) }
            record(stage: stage, requestId: requestId)
            let handler = currentStageHandler()
            if let handler { await handler(stage, requestId) }
        }
        store.checkHooks.onProgress = { [self] progress in
            record(progress: progress)
            let handler = currentProgressHandler()
            handler?(progress)
        }
        store.checkHooks.deriveRequest = { [self] request in
            guard let handler = currentRequestDeriver() else { return request }
            return try await handler(request)
        }
        store.checkHooks.deriveResult = { [self] request, snapshot in
            guard let handler = currentResultDeriver() else { return (request, snapshot) }
            return try await handler(request, snapshot)
        }
    }

    func stageEvents() -> [checkStageEvent] {
        lock.lock()
        defer { lock.unlock() }
        return stages
    }

    func progressEvents() -> [groupingProgress] {
        lock.lock()
        defer { lock.unlock() }
        return progressLog
    }

    func clearEvents() {
        lock.lock()
        stages.removeAll()
        progressLog.removeAll()
        lock.unlock()
    }

    func reset() {
        lock.lock()
        plans.removeAll()
        stageHandler = nil
        progressHandler = nil
        requestDeriver = nil
        resultDeriver = nil
        stages.removeAll()
        progressLog.removeAll()
        lock.unlock()
    }

    private func register(requestId: UUID) {
        let plan = takePlan(requestId)
        similarityGroupingProvider.registerCheckRequest(requestId: requestId, outputDirectory: outputDirectory,
                                                        config: plan.config, derivation: plan.derivation)
    }

    private func record(stage: appFlowCheckStage, requestId: UUID) {
        lock.lock()
        stages.append(checkStageEvent(stage: stage, requestId: requestId))
        lock.unlock()
    }

    private func record(progress: groupingProgress) {
        lock.lock()
        progressLog.append(progress)
        lock.unlock()
    }

    private func currentStageHandler() -> (@Sendable (appFlowCheckStage, UUID) async -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        return stageHandler
    }

    private func currentProgressHandler() -> (@Sendable (groupingProgress) -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        return progressHandler
    }

    private func currentRequestDeriver() -> (@Sendable (groupingRequest) async throws -> groupingRequest)? {
        lock.lock()
        defer { lock.unlock() }
        return requestDeriver
    }

    private func currentResultDeriver() -> (@Sendable (groupingRequest, groupingSnapshot) async throws
                                            -> (groupingRequest, groupingSnapshot))? {
        lock.lock()
        defer { lock.unlock() }
        return resultDeriver
    }
}

actor checkPause {
    private var released = false
    private var reached = false

    func markReached() { reached = true }

    func hasReached() -> Bool { reached }

    private var continuation: CheckedContinuation<Void, Never>?

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }

    func holdDelivery() async {
        reached = true
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func wait() async -> Bool {
        while !released {
            if Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return true
    }
}

struct nativeDump: Codable, Sendable {
    let requestId: String
    let libraryId: String
    let manifestRevision: String
    let configIdentifier: String
    let checkDerivation: String?
    let algorithmVersion: String
    let featureFingerprint: String
    let evidenceFingerprint: String
    let configFingerprint: String
    let retrievalFingerprint: String?
    let peakEstimateBytes: UInt64
    let totalPairs: UInt64
    let config: nativeConfig
    let days: [nativeDay]
}

struct nativeConfig: Codable, Sendable {
    let detailLongEdge: Int
    let minSourceLongEdge: Int
    let sourceOrder: [String]
    let featureThreads: Int
    let pairThreads: Int
    let memoryBudgetBytes: UInt64
    let tilePhotos: Int
}

struct nativeGroup: Codable, Sendable {
    let groupId: String
    let members: [String]
    let minPairScore: Double
    let minPairScoreNormalized: Bool
    let minPairFirst: String
    let minPairSecond: String
}

struct nativeFailure: Codable, Sendable {
    let photoId: String
    let reason: String
}

struct nativeQuality: Codable, Sendable {
    let exposureGood: Double
    let medianLuma: Double
    let activeCells: Int
    let sharpness: Double
}

struct nativePhoto: Codable, Sendable {
    let photoId: String
    let analyzed: Bool
    let usedSource: String
    let sourceWidth: Int
    let sourceHeight: Int
    let keypoints: Int
    let weakKeypoints: Int
    let quality: nativeQuality
}

struct nativePairDiagnostic: Codable, Sendable {
    let first: String
    let second: String
    let reason: String
    let details: String
}

struct nativePairSummary: Codable, Sendable {
    let totalPairs: UInt64
    let comparedPairs: UInt64?
    let skippedPairs: UInt64?
    let sourceUnavailableCount: UInt64
    let computeFailedCount: UInt64
    let diagnostics: [nativePairDiagnostic]
}

struct nativeRetrieval: Codable, Sendable {
    let mode: String
    let totalPairs: UInt64
    let comparedPairs: UInt64
    let skippedPairs: UInt64
    let candidatePairs: UInt64
    let componentCompletionPairs: UInt64
    let auditPairs: UInt64
    let timePairs: UInt64
    let layoutPairs: UInt64
    let vladPairs: UInt64
    let pHashPairs: UInt64
    let indexMode: String?
    let indexVersion: String?
    let fallbackReason: String
}

struct nativeDay: Codable, Sendable {
    let dayKey: String
    let timeFallbackCount: UInt64
    let normalMembers: [String]
    let similarGroups: [nativeGroup]
    let failures: [nativeFailure]
    let photos: [nativePhoto]
    let pairSummary: nativePairSummary
    let retrieval: nativeRetrieval?
}

enum candidateOutcome: Sendable {
    case ready(UUID)
    case failed(String)
    case cancelled
}

enum acceptOutcome: Sendable {
    case accepted
    case failed(String)
    case cancelled
}

enum analysisSettle: Sendable {
    case published(groupingSnapshot)
    case failed(libraryFailure)
    case cancelled
    case idle
}

@MainActor
final class checkRun {
    let options: checkOptions
    let app: URL
    let resourceRoot: URL
    let samplesRoot: URL
    let input: URL
    let output: URL
    let fixturesRoot: URL
    let logsRoot: URL
    let derivedRoot: URL
    let workRoot: URL
    let traceURL: URL
    let bridge: checkBridge

    private(set) var fixtures: checkFixtures.report?
    private var records: [String: checkRecord] = [:]
    private var order: [String] = []
    private var console: FileHandle?
    private let startedAt = Date()

    init(options: checkOptions) throws {
        self.options = options
        app = options.app
        input = options.input
        output = options.output
        guard let bundle = Bundle(url: options.app) else {
            throw checkError.setup("无法解析应用包：\(options.app.path)")
        }
        guard let resources = bundle.resourceURL else {
            throw checkError.setup("应用包缺少资源目录：\(options.app.path)")
        }
        resourceRoot = resources
        samplesRoot = resources.appendingPathComponent("samples", isDirectory: true)
        fixturesRoot = output.appendingPathComponent("fixtures", isDirectory: true)
        logsRoot = output.appendingPathComponent("logs", isDirectory: true)
        derivedRoot = output.appendingPathComponent("derived", isDirectory: true)
        workRoot = output.appendingPathComponent("work", isDirectory: true)
        traceURL = logsRoot.appendingPathComponent("production-trace.log")
        bridge = checkBridge(outputDirectory: output)

        var ancestor = output
        while !FileManager.default.fileExists(atPath: ancestor.path) {
            let parent = ancestor.deletingLastPathComponent()
            guard parent.path != ancestor.path else { throw checkError.setup("无法定位输出目录的父级目录") }
            ancestor = parent
        }
        let location = ancestor.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        for source in [input, app] {
            let protected = source.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            guard !location.starts(with: protected, by: { $0.caseInsensitiveCompare($1) == .orderedSame }) else {
                throw checkError.setup("输出目录不得位于只读图库或应用包内")
            }
        }
        var info = stat()
        if lstat(output.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR else { throw checkError.setup("输出路径不是目录：\(output.path)") }
            let existing = try FileManager.default.contentsOfDirectory(atPath: output.path)
            guard existing.isEmpty else { throw checkError.setup("输出目录必须为全新空目录：\(output.path)") }
        } else {
            try checkRun.makeDirectory(output)
        }
        for directory in [fixturesRoot, logsRoot, derivedRoot, workRoot] {
            try checkRun.makeDirectory(directory)
        }
        let savedOut = dup(1)
        let savedErr = dup(2)
        guard savedOut >= 0, savedErr >= 0 else { throw checkError.setup("无法复制标准输出描述符") }
        let traceFD = open(traceURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard traceFD >= 0 else { throw checkError.setup("无法创建追踪文件：\(traceURL.path)") }
        dup2(traceFD, 1)
        dup2(traceFD, 2)
        close(traceFD)
        console = FileHandle(fileDescriptor: savedOut, closeOnDealloc: false)
        close(savedErr)
    }

    nonisolated static func makeDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw checkError.setup("路径已存在且不是目录：\(url.path)") }
            return
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    nonisolated static func digest(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func fact(of url: URL) throws -> fileFact {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw checkError.setup("无法读取文件属性：\(url.path)") }
        return fileFact(size: UInt64(info.st_size), modifiedSeconds: Int64(info.st_mtimespec.tv_sec),
                        modifiedNanoseconds: Int(info.st_mtimespec.tv_nsec), digest: try digest(of: url))
    }

    nonisolated static func snapshot(_ root: URL) async throws -> [String: fileFact] {
        try await Task.detached(priority: .utility) {
            var result: [String: fileFact] = [:]
            for url in try checkRun.regularFiles(root) {
                let name = url.path.dropFirst(root.path.count + 1)
                result[String(name)] = try checkRun.fact(of: url)
            }
            return result
        }.value
    }

    nonisolated static func regularFiles(_ root: URL) throws -> [URL] {
        var enumerationFailure: Error?
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                                                              options: [.skipsHiddenFiles], errorHandler: { _, error in
            enumerationFailure = error
            return false
        }) else {
            throw checkError.setup("无法枚举目录：\(root.path)")
        }
        var files: [URL] = []
        while let item = enumerator.nextObject() {
            guard let url = item as? URL else { continue }
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw checkError.setup("无法核对文件属性：\(url.path)") }
            if (info.st_mode & S_IFMT) == S_IFREG { files.append(url) }
        }
        if let enumerationFailure { throw enumerationFailure }
        return files.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
    }

    func setFixtures(_ report: checkFixtures.report) {
        fixtures = report
    }

    func fixtureGroup(_ name: String) -> checkFixtures.groupRecord? {
        fixtures?.groups.first { $0.group == name }
    }

    func fixtureRoot(_ group: String, _ index: Int = 0) -> URL? {
        guard let record = fixtureGroup(group), record.roots.indices.contains(index) else { return nil }
        return fixturesRoot.appendingPathComponent(record.roots[index], isDirectory: true)
    }

    func fixtureRoots(_ group: String) -> [URL] {
        (fixtureGroup(group)?.roots ?? []).map { fixturesRoot.appendingPathComponent($0, isDirectory: true) }
    }

    func cloneDirectory(_ source: URL, to destination: URL) throws -> URL {
        try checkRun.makeDirectory(destination)
        let names = try FileManager.default.contentsOfDirectory(atPath: source.path)
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        for name in names {
            let from = source.appendingPathComponent(name)
            var info = stat()
            guard lstat(from.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            let to = destination.appendingPathComponent(name)
            try FileManager.default.copyItem(at: from, to: to)
        }
        return destination
    }

    func derivedDirectory(_ name: String) throws -> URL {
        let url = derivedRoot.appendingPathComponent(name, isDirectory: true)
        try checkRun.makeDirectory(url)
        return url
    }

    func workDirectory(_ name: String) throws -> URL {
        let url = workRoot.appendingPathComponent(name, isDirectory: true)
        try checkRun.makeDirectory(url)
        return url
    }

    func begin(_ id: String, _ title: String) throws -> checkRecorder {
        let url = logsRoot.appendingPathComponent("\(id).log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: url.path) else {
            throw checkError.setup("无法创建日志：\(url.path)")
        }
        handle.seekToEndOfFile()
        return checkRecorder(id: id, title: title, logURL: url, handle: handle, console: console)
    }

    func finish(_ recorder: checkRecorder) {
        recorder.close()
        let record = recorder.makeRecord()
        records[record.id] = record
        if !order.contains(record.id) { order.append(record.id) }
        write("[\(record.id)] \(record.status.rawValue) · \(record.title) · \(String(format: "%.1f", record.durationSeconds))s")
    }

    func amend(_ id: String, items: [checkItem], evidence: [String] = []) {
        guard let record = records[id] else { return }
        var merged = record.items
        merged.append(contentsOf: items)
        let status: checkStatus = merged.contains { $0.status == .failed } ? .failed
            : (merged.contains { $0.status == .passed } ? .passed : .notExecuted)
        records[id] = checkRecord(id: record.id, title: record.title, status: status, startedAt: record.startedAt,
                                  durationSeconds: record.durationSeconds, items: merged,
                                  evidence: record.evidence + evidence, log: record.log)
    }

    func record(_ id: String) -> checkRecord? { records[id] }

    func allRecords() -> [checkRecord] { order.compactMap { records[$0] } }

    var hasFailure: Bool { allRecords().contains { $0.status == .failed } }

    func write(_ text: String) {
        guard let console, let data = (text + "\n").data(using: .utf8) else { return }
        try? console.write(contentsOf: data)
    }

    func productionTrace() -> String {
        fflush(nil)
        guard let data = try? Data(contentsOf: traceURL) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    func makeStore(dateOnly: Bool = false) -> appStore {
        let store = appStore(resourceRoot: resourceRoot, options: appLaunchOptions(dateOnly: dateOnly))
        bridge.install(on: store)
        return store
    }

    func waitUntil(_ label: String, timeout: TimeInterval = 600, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() {
            if Date() > deadline { throw checkError.timeout("等待超时：\(label)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func openCandidate(_ store: appStore, _ url: URL, timeout: TimeInterval = 600) async throws -> candidateOutcome {
        if store.state.notice != nil { store.send(.dismissNotice) }
        store.send(.openDirectory(url))
        guard store.state.progress != nil else {
            throw checkError.step("打开目录未启动候选：\(url.path)（路由 \(store.state.route)、弹窗 \(String(describing: store.state.dialog))）")
        }
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let state = store.state
            if case .mode(.candidate(let importId)) = state.dialog { return .ready(importId) }
            if state.progress == nil, state.candidate == nil, state.dialog == nil {
                if let notice = state.notice { return .failed(notice) }
                return .cancelled
            }
            if Date() > deadline { throw checkError.timeout("候选扫描超时：\(url.path)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func acceptCandidate(_ store: appStore, _ importId: UUID, mode: libraryMode,
                         timeout: TimeInterval = 900) async throws -> acceptOutcome {
        let revisionBefore = store.state.library?.revision
        if store.state.notice != nil { store.send(.dismissNotice) }
        store.send(.chooseMode(.candidate(importId), mode))
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let state = store.state
            if state.library?.revision != revisionBefore, state.dialog == nil { return .accepted }
            if state.progress == nil, state.dialog == nil {
                if let notice = state.notice { return .failed(notice) }
                if state.library?.revision == revisionBefore { return .cancelled }
            }
            if Date() > deadline { throw checkError.timeout("候选确认超时：\(importId)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func settleAnalysis(_ store: appStore, timeout: TimeInterval = 1800) async throws -> analysisSettle {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let state = store.state
            if state.progress == nil, state.route != .analysis {
                if state.route == .failure, let failure = state.failure { return .failed(failure) }
                if state.route == .groups, let snapshot = state.snapshot { return .published(snapshot) }
                if state.route == .home { return .cancelled }
                return .idle
            }
            if Date() > deadline { throw checkError.timeout("分析超时：\(store.state.progress?.detail ?? "")") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func importAndPick(_ store: appStore, _ url: URL, timeout: TimeInterval = 1800) async throws -> analysisSettle {
        switch try await openCandidate(store, url) {
        case .ready(let importId):
            switch try await acceptCandidate(store, importId, mode: .pick, timeout: timeout) {
            case .accepted: return try await settleAnalysis(store, timeout: timeout)
            case .failed(let notice): throw checkError.step("候选确认失败：\(notice)")
            case .cancelled: return .cancelled
            }
        case .failed(let notice): throw checkError.step("候选扫描失败：\(notice)")
        case .cancelled: return .cancelled
        }
    }

    func writeResults() throws {
        let records = allRecords()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let payload = checkSummary(generatedAt: ISO8601DateFormatter().string(from: Date()),
                                   durationSeconds: Date().timeIntervalSince(startedAt),
                                   arguments: options.arguments,
                                   app: app.path, input: input.path, output: output.path,
                                   records: records)
        let data = try encoder.encode(payload)
        try data.write(to: output.appendingPathComponent("results.json"))
        var lines: [String] = []
        lines.append("appFlowCheck \(payload.generatedAt) · 耗时 \(String(format: "%.1f", payload.durationSeconds))s")
        lines.append("应用：\(app.path)")
        lines.append("输入：\(input.path)")
        for record in records {
            let failed = record.items.filter { $0.status == .failed }.count
            let skipped = record.items.filter { $0.status == .notExecuted }.count
            lines.append("\(record.id)\t\(record.status.rawValue)\t通过 \(record.items.count - failed - skipped)"
                         + "\t失败 \(failed)\t未执行 \(skipped)\t\(record.title)")
        }
        try (lines.joined(separator: "\n") + "\n")
            .write(to: output.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
    }
}

struct checkSummary: Codable, Sendable {
    let generatedAt: String
    let durationSeconds: Double
    let arguments: [String]
    let app: String
    let input: String
    let output: String
    let records: [checkRecord]
}

@MainActor
final class checkRecorder {
    let id: String
    let title: String
    let logURL: URL
    private let handle: FileHandle
    private let console: FileHandle?
    private let startedAt = Date()
    private var items: [checkItem] = []
    private var evidence: [String] = []

    init(id: String, title: String, logURL: URL, handle: FileHandle, console: FileHandle?) {
        self.id = id
        self.title = title
        self.logURL = logURL
        self.handle = handle
        self.console = console
        note("开始 \(id) · \(title)")
    }

    func note(_ text: String) {
        let line = "[\(id)] \(text)\n"
        if let data = line.data(using: .utf8) {
            try? handle.write(contentsOf: data)
            try? console?.write(contentsOf: data)
        }
    }

    @discardableResult
    func expect(_ condition: Bool, _ message: String) -> Bool {
        items.append(checkItem(status: condition ? .passed : .failed, message: message))
        note((condition ? "通过 · " : "失败 · ") + message)
        return condition
    }

    func fail(_ message: String) {
        items.append(checkItem(status: .failed, message: message))
        note("失败 · \(message)")
    }

    func pass(_ message: String) {
        items.append(checkItem(status: .passed, message: message))
        note("通过 · \(message)")
    }

    func skip(_ message: String) {
        items.append(checkItem(status: .notExecuted, message: message))
        note("未执行 · \(message)")
    }

    func measured(_ label: String, _ value: String) {
        items.append(checkItem(status: .passed, message: "实测 \(label)：\(value)"))
        note("实测 \(label)：\(value)")
    }

    func attach(_ url: URL) {
        evidence.append(url.path)
    }

    func attach(_ path: String) {
        evidence.append(path)
    }

    var failed: Bool { items.contains { $0.status == .failed } }

    func close() {
        note("结束 \(id) · 失败 \(items.filter { $0.status == .failed }.count) 项"
             + " · 未执行 \(items.filter { $0.status == .notExecuted }.count) 项")
        try? handle.close()
    }

    func makeRecord() -> checkRecord {
        let status: checkStatus = items.contains { $0.status == .failed } ? .failed
            : (items.contains { $0.status == .passed } ? .passed : .notExecuted)
        return checkRecord(id: id, title: title, status: status,
                           startedAt: ISO8601DateFormatter().string(from: startedAt),
                           durationSeconds: Date().timeIntervalSince(startedAt),
                           items: items, evidence: evidence, log: logURL.path)
    }
}

struct checkScenario {
    let id: String
    let title: String
    let body: @MainActor (checkRun, checkRecorder) async throws -> Void

    init(id: String, title: String, _ body: @escaping @MainActor (checkRun, checkRecorder) async throws -> Void) {
        self.id = id
        self.title = title
        self.body = body
    }
}

@main
enum appFlowCheck {
    static func main() async {
        let code = await runOnMain()
        exit(code)
    }

    @MainActor
    private static func runOnMain() async -> Int32 {
        let options: checkOptions
        do {
            options = try checkOptions.parse(CommandLine.arguments)
        } catch {
            FileHandle.standardError.write(Data(("参数错误：\(error.localizedDescription)\n").utf8))
            return 2
        }
        let run: checkRun
        do {
            run = try checkRun(options: options)
        } catch {
            FileHandle.standardError.write(Data(("初始化失败：\(error.localizedDescription)\n").utf8))
            return 2
        }
        do {
            try await execute(run)
        } catch {
            run.write("运行失败：\(error.localizedDescription)")
            try? run.writeResults()
            return 2
        }
        return run.hasFailure ? 1 : 0
    }

    @MainActor
    private static func execute(_ run: checkRun) async throws {
        let options = run.options
        run.write("appFlowCheck · 应用 \(run.app.path) · 输入 \(run.input.path) · 输出 \(run.output.path)")
        try writeEnvironment(run)

        let before = try await checkRun.snapshot(run.input)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(before).write(to: run.output.appendingPathComponent("inputBefore.json"), options: .withoutOverwriting)
        run.write("输入图库文件数：\(before.count)")

        let report = try checkFixtures.prepare(checkFixtures.options(
            library: run.input, resources: run.samplesRoot, output: run.fixturesRoot,
            timeZone: .current, groups: options.fixtureGroups,
            loadPhotoCount: 136, thousandCount: 1000, workerCount: 6))
        run.setFixtures(report)
        run.write("样本组：\(report.groups.map(\.group).joined(separator: "、"))")
        for note in report.notExecuted { run.write("样本未执行：\(note)") }

        let scenarios: [checkScenario] = [
            checkScenario(id: "E01", title: "界面尺寸与截图") { run, log in try await flowScenarios.e01(run, log) },
            checkScenario(id: "E02", title: "导入、变化与资源错误") { run, log in try await flowScenarios.e02(run, log) },
            checkScenario(id: "E03", title: "预览定位与图像") { run, log in try await flowScenarios.e03(run, log) },
            checkScenario(id: "E04", title: "时间、顺序与清单快照拒绝") { run, log in try await flowScenarios.e04(run, log) },
            checkScenario(id: "E05", title: "正常组决策与进度") { run, log in try await flowScenarios.e05(run, log) },
            checkScenario(id: "E06", title: "相似组模板与自动保留") { run, log in try await flowScenarios.e06(run, log) },
            checkScenario(id: "E07", title: "撤回与两张组") { run, log in try await flowScenarios.e07(run, log) },
            checkScenario(id: "E08", title: "喜欢修订与撤回") { run, log in try await flowScenarios.e08(run, log) },
            checkScenario(id: "E09", title: "输入去重与手势阈值") { run, log in try await flowScenarios.e09(run, log) },
            checkScenario(id: "E10", title: "弹窗、取消与窗口生命周期") { run, log in try await flowScenarios.e10(run, log) },
            checkScenario(id: "E11", title: "负载、峰值与队列") { run, log in try await flowScenarios.e11(run, log) },
            checkScenario(id: "E12", title: "原片不变与示例图库") { run, log in try await flowScenarios.e12(run, log) },
            checkScenario(id: "S01", title: "请求数据映射") { run, log in try await similarityScenarios.s01(run, log) },
            checkScenario(id: "S02", title: "元数据、日期与未知日") { run, log in try await similarityScenarios.s02(run, log) },
            checkScenario(id: "S03", title: "同一输入的原生与发布对照") { run, log in try await similarityScenarios.s03(run, log) },
            checkScenario(id: "S04", title: "来源、摘要与配置标识") { run, log in try await similarityScenarios.s04(run, log) },
            checkScenario(id: "S05", title: "取消、排队与预算") { run, log in try await similarityScenarios.s05(run, log) },
            checkScenario(id: "S06", title: "结果拒绝与输入变化") { run, log in try await similarityScenarios.s06(run, log) },
            checkScenario(id: "S07", title: "同一清单重新分析") { run, log in try await similarityScenarios.s07(run, log) },
            checkScenario(id: "S08", title: "对数与超限") { run, log in try await similarityScenarios.s08(run, log) },
            checkScenario(id: "S09", title: "显示操作不影响分组") { run, log in try await similarityScenarios.s09(run, log) },
            checkScenario(id: "S10", title: "构建、链接与运行时") { run, log in try await similarityScenarios.s10(run, log) },
        ]
        for scenario in scenarios where options.only.contains(scenario.id) {
            run.bridge.reset()
            let recorder = try run.begin(scenario.id, scenario.title)
            do {
                try await scenario.body(run, recorder)
            } catch {
                recorder.fail("场景中断：\(error.localizedDescription)")
            }
            run.finish(recorder)
        }

        let after = try await checkRun.snapshot(run.input)
        try encoder.encode(after).write(to: run.output.appendingPathComponent("inputAfter.json"), options: .withoutOverwriting)
        let changes = compareFacts(before, after)
        let items = [checkItem(status: changes.isEmpty ? .passed : .failed,
                               message: changes.isEmpty
                               ? "只读图库 \(after.count) 个文件的大小、修改时间与 SHA-256 前后一致"
                               : "只读图库发生变化：\(changes.prefix(5).joined(separator: "；"))")]
        if run.record("E12") != nil {
            run.amend("E12", items: items)
        } else {
            let recorder = try run.begin("E12", "原片不变与示例图库")
            recorder.note("E12 场景未在本次运行中执行，仅补充原片核对")
            for item in items {
                if item.status == .passed { recorder.pass(item.message) } else { recorder.fail(item.message) }
            }
            run.finish(recorder)
        }
        try run.writeResults()
        run.write("结果：\(run.allRecords().filter { $0.status == .failed }.count) 个场景失败，"
                  + "\(run.allRecords().filter { $0.status == .notExecuted }.count) 个场景未执行")
    }

    private static func compareFacts(_ before: [String: fileFact], _ after: [String: fileFact]) -> [String] {
        var messages: [String] = []
        for (name, fact) in before.sorted(by: { $0.key < $1.key }) {
            guard let current = after[name] else {
                messages.append("\(name) 缺失")
                continue
            }
            if current != fact {
                messages.append("\(name) 由 \(fact.size)/\(fact.modifiedSeconds) 变为 \(current.size)/\(current.modifiedSeconds)")
            }
        }
        for name in after.keys.sorted() where before[name] == nil {
            messages.append("新增 \(name)")
        }
        return messages
    }

    @MainActor
    private static func writeEnvironment(_ run: checkRun) throws {
        let process = ProcessInfo.processInfo
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let payload = checkEnvironment(
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            host: process.hostName,
            operatingSystem: process.operatingSystemVersionString,
            processorCount: process.processorCount,
            physicalMemory: process.physicalMemory,
            timeZone: TimeZone.current.identifier,
            arguments: run.options.arguments,
            app: run.app.path,
            samples: run.samplesRoot.path,
            input: run.input.path,
            output: run.output.path,
            peakResidentBytes: UInt64(usage.ru_maxrss),
            heavy: run.options.heavy,
            changes: run.options.changes,
            resourceErrors: run.options.resourceErrors,
            fixtureGroups: run.options.fixtureGroups.map(\.rawValue).sorted())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(payload).write(to: run.output.appendingPathComponent("environment.json"))
    }
}

struct checkEnvironment: Codable, Sendable {
    let generatedAt: String
    let host: String
    let operatingSystem: String
    let processorCount: Int
    let physicalMemory: UInt64
    let timeZone: String
    let arguments: [String]
    let app: String
    let samples: String
    let input: String
    let output: String
    let peakResidentBytes: UInt64
    let heavy: Bool
    let changes: Bool
    let resourceErrors: Bool
    let fixtureGroups: [String]
}

enum checkSupport {
    static func peakResidentBytes() -> UInt64 {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return UInt64(usage.ru_maxrss)
    }

    static func fileNames(_ url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path)
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    static func loadNativeDump(_ url: URL) throws -> nativeDump {
        try JSONDecoder().decode(nativeDump.self, from: Data(contentsOf: url))
    }

    static func nativeURL(_ output: URL, _ requestId: UUID) -> URL {
        output.appendingPathComponent("native", isDirectory: true)
            .appendingPathComponent("\(requestId.uuidString).json")
    }

    static func command(_ path: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw checkError.step("命令失败 \(path) \(arguments.joined(separator: " "))："
                                  + String(decoding: data, as: UTF8.self))
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func analysisTraces(_ text: String) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for line in text.split(separator: "\n") where line.hasPrefix("analysis request=") {
            let fields = line.split(separator: " ")
            guard fields.count >= 3, let id = fields[1].split(separator: "=").last else { continue }
            result[String(id), default: []].append(String(line))
        }
        return result
    }

    static func verificationTraces(_ text: String) -> [String] {
        text.split(separator: "\n").filter { $0.hasPrefix("swiftVerification request=") }.map(String.init)
    }
}
