// version: 1.1
// author: wilbur
// decription: 进程内唯一的执行位、等待队列与字节额度协调器

import Foundation

enum workKind: String, Sendable {
    case scan, metadata, verification, decode, rawDecode
}

struct resourceBudget: Equatable, Sendable {
    var scanSlots = 1
    var metadataSlots = 1
    var verificationSlots = 1
    var decodeSlots = 2
    var rawDecodeSlots = 1
    var decodeWaitKeys = 32
    // 原图模式下单次全尺寸 RAW 显影的预留量按实测重算为约 1035 MiB，
    // 1280 MiB 在保留一张完整 JPG 原图并发额度的同时覆盖该峰值。
    var decodeBytes: UInt64 = 1280 << 20
    var analysisBytes: UInt64 = 1536 << 20

    static let initial = resourceBudget()
}

struct resourceUsage: Equatable, Sendable {
    struct lane: Equatable, Sendable {
        let running: Int
        let waiting: Int
        let peakRunning: Int
        let peakWaiting: Int
    }

    let scan: lane
    let metadata: lane
    let verification: lane
    let decode: lane
    let rawDecode: lane
    let analysis: lane
    let decodeWaitKeys: Int
    let peakDecodeWaitKeys: Int
    let decodeBytes: UInt64
    let peakDecodeBytes: UInt64
    let analysisBytes: UInt64
    let peakAnalysisBytes: UInt64
    let callbackBytes: UInt64
    let peakCallbackBytes: UInt64
}

private enum waiterOutcome {
    case granted(UUID)
    case cancelled
    case rejected(libraryFailure)
}

private final class leaseWaiter: @unchecked Sendable {
    let id = UUID()
    let requestId: UUID
    let kind: workKind
    let key: String?
    let bytes: UInt64
    let semaphore = DispatchSemaphore(value: 0)
    var continuation: CheckedContinuation<UUID, Error>?
    var outcome: waiterOutcome?

    var resolved: Bool { outcome != nil }

    init(requestId: UUID, kind: workKind, key: String?, bytes: UInt64) {
        self.requestId = requestId
        self.kind = kind
        self.key = key
        self.bytes = bytes
    }
}

private struct leaseRecord {
    let kind: workKind
    let bytes: UInt64
}

private final class analysisReservation {
    enum state { case reserved, claimed, taken, callbacks }

    let id = UUID()
    let requestId: UUID
    let reservedBytes: UInt64
    var executionBytes: UInt64 = 0
    var state: state = .reserved
    var holdsExecution = false
    var queued = false
    var invalid = false
    var task: similarityBridgeTask?

    init(requestId: UUID, reservedBytes: UInt64) {
        self.requestId = requestId
        self.reservedBytes = reservedBytes
    }
}

private struct pendingEffects {
    var resumed: [(CheckedContinuation<UUID, Error>, waiterOutcome)] = []
    var signalled: [DispatchSemaphore] = []
}

final class resourceCoordinator: NSObject, similarityBridgeResources, @unchecked Sendable {
    static let shared = resourceCoordinator()

    private static let invalidHistoryLimit = 1024

    private let lock = NSCondition()
    private var budget = resourceBudget.initial
    private var invalidOrder: [UUID] = []
    private var invalidRequests: Set<UUID> = []

    private struct singleLane {
        var running = 0
        var waiting: leaseWaiter?
        var peakRunning = 0
        var peakWaiting = 0
    }

    private var singleLanes = [singleLane](repeating: singleLane(), count: 3)
    private var leases: [UUID: leaseRecord] = [:]

    private var decodeRunning = 0
    private var rawRunning = 0
    private var decodeWaiters: [leaseWaiter] = []
    private var decodeBytes: UInt64 = 0
    private var peakDecodeRunning = 0
    private var peakRawRunning = 0
    private var peakDecodeWaiting = 0
    private var peakRawWaiting = 0
    private var peakDecodeWaitKeys = 0
    private var peakDecodeBytes: UInt64 = 0

    private var analysisById: [UUID: analysisReservation] = [:]
    private var analysisExecuting: analysisReservation?
    private var analysisWaiting: analysisReservation?
    private var analysisBytes: UInt64 = 0
    private var callbackBytes: UInt64 = 0
    private var peakAnalysisRunning = 0
    private var peakAnalysisWaiting = 0
    private var peakAnalysisBytes: UInt64 = 0
    private var peakCallbackBytes: UInt64 = 0

    private override init() {
        super.init()
    }

    var currentBudget: resourceBudget {
        lock.lock()
        defer { lock.unlock() }
        return budget
    }

    func setBudget(_ newValue: resourceBudget) {
        var effects = pendingEffects()
        lock.lock()
        budget = resourceBudget(scanSlots: max(0, newValue.scanSlots),
                                metadataSlots: max(0, newValue.metadataSlots),
                                verificationSlots: max(0, newValue.verificationSlots),
                                decodeSlots: max(0, newValue.decodeSlots),
                                rawDecodeSlots: max(0, newValue.rawDecodeSlots),
                                decodeWaitKeys: max(0, newValue.decodeWaitKeys),
                                decodeBytes: newValue.decodeBytes,
                                analysisBytes: newValue.analysisBytes)
        rejectImpossibleWaitersLocked(effects: &effects)
        drainLocked(effects: &effects)
        lock.unlock()
        flush(effects)
    }

    func usage() -> resourceUsage {
        lock.lock()
        defer { lock.unlock() }
        let rawWaiting = decodeWaiters.filter { $0.kind == .rawDecode }.count
        return resourceUsage(
            scan: laneUsage(0),
            metadata: laneUsage(1),
            verification: laneUsage(2),
            decode: resourceUsage.lane(running: decodeRunning, waiting: decodeWaiters.count,
                                      peakRunning: peakDecodeRunning, peakWaiting: peakDecodeWaiting),
            rawDecode: resourceUsage.lane(running: rawRunning, waiting: rawWaiting,
                                          peakRunning: peakRawRunning, peakWaiting: peakRawWaiting),
            analysis: resourceUsage.lane(running: analysisExecuting == nil ? 0 : 1,
                                         waiting: analysisWaiting == nil ? 0 : 1,
                                         peakRunning: peakAnalysisRunning, peakWaiting: peakAnalysisWaiting),
            decodeWaitKeys: decodeWaitKeyCountLocked(),
            peakDecodeWaitKeys: peakDecodeWaitKeys,
            decodeBytes: decodeBytes,
            peakDecodeBytes: peakDecodeBytes,
            analysisBytes: analysisBytes,
            peakAnalysisBytes: peakAnalysisBytes,
            callbackBytes: callbackBytes,
            peakCallbackBytes: peakCallbackBytes)
    }

    func resetPeaks() {
        lock.lock()
        defer { lock.unlock() }
        for index in singleLanes.indices {
            singleLanes[index].peakRunning = singleLanes[index].running
            singleLanes[index].peakWaiting = singleLanes[index].waiting == nil ? 0 : 1
        }
        peakDecodeRunning = decodeRunning
        peakRawRunning = rawRunning
        peakDecodeWaiting = decodeWaiters.count
        peakRawWaiting = decodeWaiters.filter { $0.kind == .rawDecode }.count
        peakDecodeWaitKeys = decodeWaitKeyCountLocked()
        peakDecodeBytes = decodeBytes
        peakAnalysisRunning = analysisExecuting == nil ? 0 : 1
        peakAnalysisWaiting = analysisWaiting == nil ? 0 : 1
        peakAnalysisBytes = analysisBytes
        peakCallbackBytes = callbackBytes
    }

    func withLease<T: Sendable>(requestId: UUID, kind: workKind, key: String?, bytes: UInt64,
                                operation: @Sendable () async throws -> T) async throws -> T {
        let lease = try await acquireLease(requestId: requestId, kind: kind, key: key, bytes: bytes)
        defer { releaseLease(lease) }
        if Task.isCancelled { throw CancellationError() }
        return try await operation()
    }

    private func acquireLease(requestId: UUID, kind: workKind, key: String?, bytes: UInt64) async throws -> UUID {
        if Task.isCancelled { throw CancellationError() }
        let waiter = leaseWaiter(requestId: requestId, kind: kind, key: key, bytes: bytes)
        if enqueue(waiter) { return try lease(from: waiter) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UUID, Error>) in
                attach(waiter, continuation: continuation)
            }
        } onCancel: {
            cancel(waiter)
        }
    }

    private func enqueue(_ waiter: leaseWaiter) -> Bool {
        var effects = pendingEffects()
        lock.lock()
        enqueueLocked(waiter, effects: &effects)
        let resolved = waiter.resolved
        lock.unlock()
        flush(effects)
        return resolved
    }

    private func attach(_ waiter: leaseWaiter, continuation: CheckedContinuation<UUID, Error>) {
        lock.lock()
        if let outcome = waiter.outcome {
            lock.unlock()
            resume(continuation, outcome)
        } else {
            waiter.continuation = continuation
            lock.unlock()
        }
    }

    private func cancel(_ waiter: leaseWaiter) {
        var effects = pendingEffects()
        lock.lock()
        if waiter.outcome == nil {
            removeWaiterLocked(waiter)
            resolveLocked(waiter, .cancelled, effects: &effects)
        }
        lock.unlock()
        flush(effects)
    }

    func reserveAnalysis(requestId: UUID, bytes: UInt64) throws -> UUID {
        var granted: UUID?
        var failure: Error?
        lock.lock()
        if invalidRequests.contains(requestId) {
            failure = CancellationError()
        } else if bytes > budget.analysisBytes {
            failure = resourceFailure("分析预留 \(bytes) 字节超过上限 \(budget.analysisBytes)")
        } else {
            revokeInvalidAnalysisLocked()
            promoteAnalysisLocked()
            if analysisExecuting != nil, analysisWaiting != nil {
                failure = resourceFailure("分析执行位与等待位均被有效请求占用")
            } else if analysisBytes > budget.analysisBytes || bytes > budget.analysisBytes - analysisBytes {
                failure = resourceFailure("分析字节额度不足，已占用 \(analysisBytes)，申请 \(bytes)")
            } else {
                let reservation = analysisReservation(requestId: requestId, reservedBytes: bytes)
                reservation.holdsExecution = analysisExecuting == nil
                analysisById[reservation.id] = reservation
                if reservation.holdsExecution {
                    analysisExecuting = reservation
                } else {
                    analysisWaiting = reservation
                }
                analysisBytes += bytes
                updateAnalysisPeaksLocked()
                granted = reservation.id
            }
        }
        lock.unlock()
        if let granted { return granted }
        throw failure ?? resourceFailure("分析预留失败")
    }

    func releaseReservation(_ id: UUID) {
        var effects = pendingEffects()
        lock.lock()
        if let reservation = analysisById[id], reservation.state == .reserved {
            revokeAnalysisLocked(reservation)
            drainLocked(effects: &effects)
        }
        lock.unlock()
        flush(effects)
    }

    func claimAnalysis(_ reservationId: UUID, request: UUID, task: similarityBridgeTask) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let reservation = analysisById[reservationId], reservation.state == .reserved,
              reservation.requestId == request, !reservation.invalid else { return false }
        reservation.state = .claimed
        reservation.task = task
        reservation.queued = true
        if reservation.holdsExecution { lock.signal() }
        return true
    }

    func takeReadyAnalysis() -> similarityBridgeTask? {
        lock.lock()
        defer { lock.unlock() }
        // 第二项可能先完成桥接接管，须等待首项交接或撤销。空队列立即放行工作线程。
        while analysisExecuting?.queued != true && analysisWaiting?.queued == true {
            lock.wait()
        }
        return takeReadyLocked()
    }

    func cancelQueuedAnalysis(_ reservationId: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let reservation = analysisById[reservationId],
              reservation.state == .claimed, reservation.queued else { return false }
        reservation.queued = false
        reservation.task = nil
        lock.signal()
        return true
    }

    func reserveExecutionBytes(_ bytes: UInt64, reservationId: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let reservation = analysisById[reservationId],
              reservation.state == .claimed || reservation.state == .taken else { return false }
        guard analysisBytes <= budget.analysisBytes, bytes <= budget.analysisBytes - analysisBytes else {
            return false
        }
        reservation.executionBytes += bytes
        analysisBytes += bytes
        updateAnalysisPeaksLocked()
        return true
    }

    func finishAnalysis(_ reservationId: UUID) {
        lock.lock()
        if let reservation = analysisById[reservationId],
           reservation.state == .claimed || reservation.state == .taken {
            reservation.state = .callbacks
            reservation.queued = false
            reservation.task = nil
            analysisBytes -= reservation.executionBytes
            reservation.executionBytes = 0
            callbackBytes += reservation.reservedBytes
            updateAnalysisPeaksLocked()
            if reservation.holdsExecution {
                analysisExecuting = nil
                reservation.holdsExecution = false
            }
            if analysisWaiting === reservation { analysisWaiting = nil }
            promoteAnalysisLocked()
        }
        lock.unlock()
    }

    func finishCallbacks(_ reservationId: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard let reservation = analysisById[reservationId], reservation.state == .callbacks else { return }
        analysisBytes -= reservation.reservedBytes
        callbackBytes -= reservation.reservedBytes
        analysisById.removeValue(forKey: reservationId)
    }

    func acquire(forRequest requestId: UUID, resource: similarityBridgeResource,
                 decodeKey: String?, bytes: UInt64) -> UUID? {
        let kind: workKind
        switch resource {
        case .batchVerification: kind = .verification
        case .imageDecode: kind = .decode
        case .rawFullDecode: kind = .rawDecode
        @unknown default: return nil
        }
        let waiter = leaseWaiter(requestId: requestId, kind: kind, key: decodeKey, bytes: bytes)
        var effects = pendingEffects()
        lock.lock()
        enqueueLocked(waiter, effects: &effects)
        let resolved = waiter.resolved
        lock.unlock()
        flush(effects)
        if !resolved { waiter.semaphore.wait() }
        lock.lock()
        let outcome = waiter.outcome
        lock.unlock()
        if case .granted(let id) = outcome { return id }
        return nil
    }

    func cancelWaits(forRequest requestId: UUID) {
        var effects = pendingEffects()
        lock.lock()
        rememberInvalidLocked(requestId)
        for index in singleLanes.indices {
            if let waiter = singleLanes[index].waiting, waiter.requestId == requestId {
                singleLanes[index].waiting = nil
                resolveLocked(waiter, .cancelled, effects: &effects)
            }
        }
        decodeWaiters.removeAll { waiter in
            guard waiter.requestId == requestId else { return false }
            resolveLocked(waiter, .cancelled, effects: &effects)
            return true
        }
        for reservation in analysisById.values.filter({ $0.requestId == requestId }) {
            reservation.invalid = true
        }
        for reservation in analysisById.values.filter({ $0.requestId == requestId && $0.state == .reserved }) {
            revokeAnalysisLocked(reservation)
        }
        drainLocked(effects: &effects)
        lock.unlock()
        flush(effects)
    }

    func releaseLease(_ leaseId: UUID) {
        var effects = pendingEffects()
        lock.lock()
        if let record = leases.removeValue(forKey: leaseId) {
            if let index = singleLaneIndex(record.kind) {
                singleLanes[index].running -= 1
            } else {
                decodeRunning -= 1
                if record.kind == .rawDecode { rawRunning -= 1 }
                decodeBytes -= record.bytes
            }
            drainLocked(effects: &effects)
        }
        lock.unlock()
        flush(effects)
    }

    private func singleLaneIndex(_ kind: workKind) -> Int? {
        switch kind {
        case .scan: return 0
        case .metadata: return 1
        case .verification: return 2
        case .decode, .rawDecode: return nil
        }
    }

    private func slots(of kind: workKind) -> Int {
        switch kind {
        case .scan: return budget.scanSlots
        case .metadata: return budget.metadataSlots
        case .verification: return budget.verificationSlots
        case .decode, .rawDecode: return budget.decodeSlots
        }
    }

    private func enqueueLocked(_ waiter: leaseWaiter, effects: inout pendingEffects) {
        guard !invalidRequests.contains(waiter.requestId) else {
            resolveLocked(waiter, .cancelled, effects: &effects)
            return
        }
        if let index = singleLaneIndex(waiter.kind) {
            enqueueSingleLocked(waiter, lane: index, effects: &effects)
        } else {
            enqueueDecodeLocked(waiter, effects: &effects)
        }
    }

    private func enqueueSingleLocked(_ waiter: leaseWaiter, lane index: Int, effects: inout pendingEffects) {
        if singleLanes[index].running < slots(of: waiter.kind) {
            grantSingleLocked(waiter, lane: index)
            resolveLocked(waiter, .granted(waiter.id), effects: &effects)
            return
        }
        if let previous = singleLanes[index].waiting {
            resolveLocked(previous, .cancelled, effects: &effects)
        }
        singleLanes[index].waiting = waiter
        updateSinglePeaksLocked(index)
    }

    private func enqueueDecodeLocked(_ waiter: leaseWaiter, effects: inout pendingEffects) {
        guard budget.decodeSlots > 0 else {
            resolveLocked(waiter, .rejected(resourceFailure("解码执行位已禁用")), effects: &effects)
            return
        }
        if waiter.kind == .rawDecode, budget.rawDecodeSlots <= 0 {
            resolveLocked(waiter, .rejected(resourceFailure("RAW 显影位已禁用")), effects: &effects)
            return
        }
        guard waiter.bytes <= budget.decodeBytes else {
            resolveLocked(waiter, .rejected(resourceFailure("解码申请 \(waiter.bytes) 字节超过在途额度 \(budget.decodeBytes)")),
                          effects: &effects)
            return
        }
        if canGrantDecodeLocked(waiter) {
            grantDecodeLocked(waiter)
            resolveLocked(waiter, .granted(waiter.id), effects: &effects)
            return
        }
        if decodeWaitKeyCountLocked(including: waiter) > budget.decodeWaitKeys {
            decodeWaiters.removeAll { queued in
                guard invalidRequests.contains(queued.requestId) else { return false }
                resolveLocked(queued, .cancelled, effects: &effects)
                return true
            }
            guard decodeWaitKeyCountLocked(including: waiter) <= budget.decodeWaitKeys else {
                resolveLocked(waiter, .rejected(resourceFailure("解码等待队列已满 \(budget.decodeWaitKeys) 个不同键")),
                              effects: &effects)
                return
            }
        }
        decodeWaiters.append(waiter)
        updateDecodePeaksLocked()
    }

    private func canGrantDecodeLocked(_ waiter: leaseWaiter) -> Bool {
        guard decodeRunning < budget.decodeSlots else { return false }
        if waiter.kind == .rawDecode, rawRunning >= budget.rawDecodeSlots { return false }
        guard decodeBytes <= budget.decodeBytes, waiter.bytes <= budget.decodeBytes - decodeBytes else { return false }
        return true
    }

    private func grantSingleLocked(_ waiter: leaseWaiter, lane index: Int) {
        singleLanes[index].running += 1
        leases[waiter.id] = leaseRecord(kind: waiter.kind, bytes: 0)
        updateSinglePeaksLocked(index)
    }

    private func grantDecodeLocked(_ waiter: leaseWaiter) {
        decodeRunning += 1
        if waiter.kind == .rawDecode { rawRunning += 1 }
        decodeBytes += waiter.bytes
        leases[waiter.id] = leaseRecord(kind: waiter.kind, bytes: waiter.bytes)
        updateDecodePeaksLocked()
    }

    private func rejectImpossibleWaitersLocked(effects: inout pendingEffects) {
        guard !decodeWaiters.isEmpty else { return }
        var remaining: [leaseWaiter] = []
        remaining.reserveCapacity(decodeWaiters.count)
        for waiter in decodeWaiters {
            let reason: String?
            if budget.decodeSlots <= 0 {
                reason = "解码执行位已禁用"
            } else if waiter.kind == .rawDecode, budget.rawDecodeSlots <= 0 {
                reason = "RAW 显影位已禁用"
            } else if waiter.bytes > budget.decodeBytes {
                reason = "解码申请 \(waiter.bytes) 字节超过在途额度 \(budget.decodeBytes)"
            } else {
                reason = nil
            }
            if let reason {
                resolveLocked(waiter, .rejected(resourceFailure(reason)), effects: &effects)
            } else {
                remaining.append(waiter)
            }
        }
        decodeWaiters = remaining
        updateDecodePeaksLocked()
    }

    private func drainLocked(effects: inout pendingEffects) {
        for index in singleLanes.indices {
            guard let waiter = singleLanes[index].waiting,
                  singleLanes[index].running < slots(of: waiter.kind) else { continue }
            singleLanes[index].waiting = nil
            grantSingleLocked(waiter, lane: index)
            resolveLocked(waiter, .granted(waiter.id), effects: &effects)
        }
        if !decodeWaiters.isEmpty {
            var remaining: [leaseWaiter] = []
            remaining.reserveCapacity(decodeWaiters.count)
            for waiter in decodeWaiters {
                if canGrantDecodeLocked(waiter) {
                    grantDecodeLocked(waiter)
                    resolveLocked(waiter, .granted(waiter.id), effects: &effects)
                } else {
                    remaining.append(waiter)
                }
            }
            decodeWaiters = remaining
            updateDecodePeaksLocked()
        }
        promoteAnalysisLocked()
    }

    private func removeWaiterLocked(_ waiter: leaseWaiter) {
        if let index = singleLaneIndex(waiter.kind) {
            if singleLanes[index].waiting === waiter { singleLanes[index].waiting = nil }
            return
        }
        decodeWaiters.removeAll { $0 === waiter }
    }

    private func resolveLocked(_ waiter: leaseWaiter, _ outcome: waiterOutcome,
                               effects: inout pendingEffects) {
        guard waiter.outcome == nil else { return }
        waiter.outcome = outcome
        if let continuation = waiter.continuation {
            waiter.continuation = nil
            effects.resumed.append((continuation, outcome))
        }
        effects.signalled.append(waiter.semaphore)
    }

    private func revokeInvalidAnalysisLocked() {
        let stale = analysisById.values.filter { $0.invalid && $0.state == .reserved }
        for reservation in stale {
            revokeAnalysisLocked(reservation)
        }
    }

    private func revokeAnalysisLocked(_ reservation: analysisReservation) {
        guard reservation.state == .reserved else { return }
        analysisById.removeValue(forKey: reservation.id)
        analysisBytes -= reservation.reservedBytes + reservation.executionBytes
        if analysisExecuting === reservation { analysisExecuting = nil }
        if analysisWaiting === reservation { analysisWaiting = nil }
    }

    private func promoteAnalysisLocked() {
        guard analysisExecuting == nil, let waiting = analysisWaiting else { return }
        if waiting.invalid, waiting.state == .reserved {
            revokeAnalysisLocked(waiting)
            return
        }
        analysisWaiting = nil
        analysisExecuting = waiting
        waiting.holdsExecution = true
        if waiting.queued { lock.signal() }
    }

    private func takeReadyLocked() -> similarityBridgeTask? {
        guard let reservation = analysisExecuting,
              reservation.state == .claimed, reservation.queued,
              let task = reservation.task else { return nil }
        reservation.state = .taken
        reservation.queued = false
        reservation.task = nil
        return task
    }

    private func rememberInvalidLocked(_ requestId: UUID) {
        guard !invalidRequests.contains(requestId) else { return }
        invalidRequests.insert(requestId)
        invalidOrder.append(requestId)
        while invalidOrder.count > resourceCoordinator.invalidHistoryLimit {
            invalidRequests.remove(invalidOrder.removeFirst())
        }
    }

    private func decodeWaitKeyCountLocked(including extra: leaseWaiter? = nil) -> Int {
        var keys = Set<String>()
        var anonymous = 0
        for waiter in decodeWaiters + (extra.map { [$0] } ?? []) {
            if let key = waiter.key { keys.insert(key) } else { anonymous += 1 }
        }
        return keys.count + anonymous
    }

    private func updateSinglePeaksLocked(_ index: Int) {
        singleLanes[index].peakRunning = max(singleLanes[index].peakRunning, singleLanes[index].running)
        singleLanes[index].peakWaiting = max(singleLanes[index].peakWaiting,
                                             singleLanes[index].waiting == nil ? 0 : 1)
    }

    private func updateDecodePeaksLocked() {
        peakDecodeRunning = max(peakDecodeRunning, decodeRunning)
        peakRawRunning = max(peakRawRunning, rawRunning)
        peakDecodeWaiting = max(peakDecodeWaiting, decodeWaiters.count)
        peakRawWaiting = max(peakRawWaiting, decodeWaiters.filter { $0.kind == .rawDecode }.count)
        peakDecodeWaitKeys = max(peakDecodeWaitKeys, decodeWaitKeyCountLocked())
        peakDecodeBytes = max(peakDecodeBytes, decodeBytes)
    }

    private func updateAnalysisPeaksLocked() {
        peakAnalysisRunning = max(peakAnalysisRunning, analysisExecuting == nil ? 0 : 1)
        peakAnalysisWaiting = max(peakAnalysisWaiting, analysisWaiting == nil ? 0 : 1)
        peakAnalysisBytes = max(peakAnalysisBytes, analysisBytes)
        peakCallbackBytes = max(peakCallbackBytes, callbackBytes)
    }

    private func laneUsage(_ index: Int) -> resourceUsage.lane {
        resourceUsage.lane(running: singleLanes[index].running,
                           waiting: singleLanes[index].waiting == nil ? 0 : 1,
                           peakRunning: singleLanes[index].peakRunning,
                           peakWaiting: singleLanes[index].peakWaiting)
    }

    private func resourceFailure(_ message: String) -> libraryFailure {
        libraryFailure(code: .resources, message: message, inputChanges: [])
    }

    private func lease(from waiter: leaseWaiter) throws -> UUID {
        switch waiter.outcome {
        case .granted(let id): return id
        case .cancelled, nil: throw CancellationError()
        case .rejected(let failure): throw failure
        }
    }

    private func resume(_ continuation: CheckedContinuation<UUID, Error>, _ outcome: waiterOutcome) {
        switch outcome {
        case .granted(let id): continuation.resume(returning: id)
        case .cancelled: continuation.resume(throwing: CancellationError())
        case .rejected(let failure): continuation.resume(throwing: failure)
        }
    }

    private func flush(_ effects: pendingEffects) {
        for (continuation, outcome) in effects.resumed {
            resume(continuation, outcome)
        }
        for semaphore in effects.signalled {
            semaphore.signal()
        }
    }
}
