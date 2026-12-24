// version: 1.2
// author: wilbur
// decription: 真实图库的相似度分组提供者：经 Objective-C++ 桥接调用 similarityCore，按资源协调器预留与归还

import Foundation

private struct similarityGroupValue: Sendable {
    let groupId: String
    let memberIds: [String]
    let minPairScore: Double
    let minPairFirst: String
    let minPairSecond: String
}

private struct similarityDayValue: Sendable {
    let dayKey: String
    let normalMembers: [String]
    let similarGroups: [similarityGroupValue]
    let failures: [photoFailure]
    let summaries: [photoAnalysisSummary]
    let timeFallbackCount: UInt64
    let pairSummary: pairSummary
    let issues: [String]
}

private struct similarityResultValue: Sendable {
    let requestId: UUID
    let libraryId: String
    let manifestRevision: UUID
    let days: [similarityDayValue]
    let algorithmVersion: String
    let featureFingerprint: String
    let evidenceFingerprint: String
    let configFingerprint: String
}

private struct similarityPairFailureValue: Sendable {
    let dayKey: String
    let pairSummary: pairSummary
}

private struct similarityFailureValue: Sendable {
    let code: Int
    let message: String
    let inputChanges: [inputChange]
    let pairFailures: [similarityPairFailureValue]
    let peakEstimate: UInt64?
    let rejected: Bool
}

private enum similarityTerminal: Sendable {
    case result(similarityResultValue)
    case failure(similarityFailureValue)
}

private enum similarityStartOutcome {
    case started(similarityBridgeTask)
    case local(similarityFailureValue)
}

private func cancelledFailureValue() -> similarityFailureValue {
    similarityFailureValue(code: 1, message: "相似度分析已取消", inputChanges: [], pairFailures: [],
                           peakEstimate: nil, rejected: false)
}

private func localFailureValue(code: Int, message: String) -> similarityFailureValue {
    similarityFailureValue(code: code, message: message, inputChanges: [], pairFailures: [],
                           peakEstimate: nil, rejected: false)
}

private func invalidResultFailure(_ message: String) -> libraryFailure {
    libraryFailure(code: .unreadable, message: message, inputChanges: [])
}

private final class similarityTaskSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: similarityBridgeTask?
    private var continuation: CheckedContinuation<similarityTerminal, Never>?
    private var cancelled = false
    private var finished = false
    private var lastSequence: UInt64 = 0

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func attach(_ continuation: CheckedContinuation<similarityTerminal, Never>) -> Bool {
        lock.lock()
        if cancelled || finished {
            let terminal = similarityTerminal.failure(cancelledFailureValue())
            lock.unlock()
            continuation.resume(returning: terminal)
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func requestCancel() {
        var pending: similarityBridgeTask?
        lock.lock()
        if !finished {
            cancelled = true
            pending = handle
            handle = nil
        }
        lock.unlock()
        pending?.cancel()
    }

    func register(_ task: similarityBridgeTask) {
        var pending: similarityBridgeTask?
        lock.lock()
        if !finished {
            if cancelled {
                pending = task
            } else {
                handle = task
            }
        }
        lock.unlock()
        pending?.cancel()
    }

    func finish(_ terminal: similarityTerminal) {
        var pending: CheckedContinuation<similarityTerminal, Never>?
        lock.lock()
        if !finished {
            finished = true
            pending = continuation
            continuation = nil
            handle = nil
        }
        lock.unlock()
        pending?.resume(returning: terminal)
    }

    func admitProgress(sequence: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, !finished, sequence > lastSequence else { return false }
        lastSequence = sequence
        return true
    }
}

private enum similarityRequestEstimate {
    static let fixedBytes: UInt64 = 96 << 10
    static let photoBytes: UInt64 = 512
    static let sourceBytes: UInt64 = 640
    static let captureBytes: UInt64 = 128
    static let resultBytesPerPhoto: UInt64 = 3072

    static func bytes(photos: [photoAsset]) -> UInt64? {
        var total = fixedBytes
        for photo in photos {
            guard add(&total, photoBytes), add(&total, captureBytes), add(&total, resultBytesPerPhoto),
                  add(&total, UInt64(photo.id.utf8.count)), add(&total, UInt64(photo.libraryId.utf8.count)) else {
                return nil
            }
            for file in photo.files {
                guard add(&total, sourceBytes), add(&total, UInt64(file.url.path.utf8.count)),
                      add(&total, UInt64(file.relativeName.utf8.count)) else {
                    return nil
                }
            }
        }
        return total
    }

    private static func add(_ total: inout UInt64, _ value: UInt64) -> Bool {
        let (sum, overflow) = total.addingReportingOverflow(value)
        if overflow { return false }
        total = sum
        return true
    }
}

struct similarityGroupingProvider: groupingProvider {
    func analyze(request: groupingRequest,
                 onProgress: @escaping @Sendable (groupingProgress) -> Void) async throws -> groupingSnapshot {
        try Task.checkCancellation()
        guard !request.photos.isEmpty else {
            throw libraryFailure(code: .invalid, message: "分组请求没有照片", inputChanges: [])
        }
        guard let root = request.rootIdentity else {
            throw libraryFailure(code: .invalid, message: "相似度分析请求缺少根目录身份", inputChanges: [])
        }
        let batches = try photoDayPartition.batches(request.photos)
        let knownBatches = batches.filter { !$0.dayKey.isEmpty }
        let submitted = request.photos.filter { !photoDayPartition.dayKey($0.captured).isEmpty }
        var sourcesByPhoto: [String: [sourceFile]] = [:]
        for photo in submitted {
            sourcesByPhoto[photo.id] = photo.files
        }

        if knownBatches.isEmpty {
            guard let unknownBatch = batches.first(where: { $0.dayKey.isEmpty }) else {
                throw libraryFailure(code: .invalid, message: "分组请求没有照片", inputChanges: [])
            }
            try Task.checkCancellation()
            onProgress(groupingProgress(requestId: request.requestId, libraryId: request.libraryId,
                                        manifestRevision: request.manifestRevision, stage: .analysis, sequence: 1,
                                        daysTotal: 0, daysDone: 0, photosTotal: 0, photosDone: 0,
                                        pairsTotal: 0, pairsDone: 0))
            return groupingSnapshot(requestId: request.requestId, libraryId: request.libraryId,
                                    manifestRevision: request.manifestRevision, source: .similarity,
                                    days: [Self.makeUnknownDay(unknownBatch, libraryId: request.libraryId)],
                                    algorithmVersion: nil, featureFingerprint: nil, evidenceFingerprint: nil,
                                    configFingerprint: nil)
        }

        guard submitted.count == knownBatches.reduce(0, { $0 + $1.photos.count }) else {
            throw libraryFailure(code: .invalid, message: "已知日期照片数与日期分区不一致", inputChanges: [])
        }
        guard let residentBytes = similarityRequestEstimate.bytes(photos: submitted) else {
            throw libraryFailure(code: .resources, message: "相似度请求的常驻量估算溢出", inputChanges: [])
        }

        let coordinator = resourceCoordinator.shared
        let slot = similarityTaskSlot()
        let terminal = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<similarityTerminal, Never>) in
                guard slot.attach(continuation) else { return }
                Self.start(request: request, root: root, submitted: submitted, sourcesByPhoto: sourcesByPhoto,
                           residentBytes: residentBytes, coordinator: coordinator, slot: slot, onProgress: onProgress)
            }
        } onCancel: {
            slot.requestCancel()
        }

        switch terminal {
        case .result(let value):
            if slot.isCancelled || Task.isCancelled { throw CancellationError() }
            return try Self.makeSnapshot(value, request: request, batches: batches)
        case .failure(let failure):
            let mapped = Self.makeLibraryFailure(failure)
            // 已确认的输入变化先于取消交付，不能因抛出 CancellationError 而丢失记录
            if !mapped.inputChanges.isEmpty { throw mapped }
            if failure.code == 1 || slot.isCancelled || Task.isCancelled { throw CancellationError() }
            throw mapped
        }
    }

    private static func start(request: groupingRequest, root: rootIdentity, submitted: [photoAsset],
                              sourcesByPhoto: [String: [sourceFile]], residentBytes: UInt64,
                              coordinator: resourceCoordinator, slot: similarityTaskSlot,
                              onProgress: @escaping @Sendable (groupingProgress) -> Void) {
        guard !slot.isCancelled, !Task.isCancelled else {
            slot.finish(.failure(cancelledFailureValue()))
            return
        }
        let reservationId: UUID
        do {
            reservationId = try coordinator.reserveAnalysis(requestId: request.requestId, bytes: residentBytes)
        } catch let failure as libraryFailure {
            slot.finish(.failure(localFailureValue(code: failure.code.rawValue, message: failure.message)))
            return
        } catch {
            slot.finish(.failure(cancelledFailureValue()))
            return
        }

        let outcome: similarityStartOutcome = autoreleasepool {
            if slot.isCancelled || Task.isCancelled {
                return .local(cancelledFailureValue())
            }
            let bridgeRequest: similarityBridgeRequest
            do {
                bridgeRequest = try makeBridgeRequest(request, root: root, photos: submitted)
                #if appFlowCheck
                try inspectRequest?(request, bridgeRequest)
                #endif
            } catch let failure as libraryFailure {
                return .local(localFailureValue(code: failure.code.rawValue, message: failure.message))
            } catch {
                return .local(localFailureValue(code: 2, message: "相似度请求 DTO 构造失败"))
            }
            if slot.isCancelled || Task.isCancelled {
                return .local(cancelledFailureValue())
            }
            let progressBlock: @Sendable (similarityBridgeProgress) -> Void = { event in
                guard event.requestId == request.requestId,
                      event.manifestRevision == request.manifestRevision,
                      event.libraryId == request.libraryId,
                      event.stage == similarityBridgeStage.analysis,
                      slot.admitProgress(sequence: event.sequence) else { return }
                onProgress(groupingProgress(requestId: request.requestId, libraryId: request.libraryId,
                                            manifestRevision: request.manifestRevision, stage: .analysis,
                                            sequence: event.sequence, daysTotal: event.daysTotal,
                                            daysDone: event.daysDone, photosTotal: event.photosTotal,
                                            photosDone: event.photosDone, pairsTotal: event.pairsTotal,
                                            pairsDone: event.pairsDone, comparedPairsTotal: event.comparedPairsTotal,
                                            comparedPairsDone: event.comparedPairsDone,
                                            skippedPairs: event.skippedPairs))
            }
            let completionBlock: @Sendable (similarityBridgeResult?, (any Error)?) -> Void = { result, error in
                slot.finish(makeTerminal(result: result, error: error, request: request, root: root,
                                         sourcesByPhoto: sourcesByPhoto))
            }
            guard let task = similarityBridge.start(request: bridgeRequest, resources: coordinator,
                                                    reservationId: reservationId,
                                                    progress: progressBlock, completion: completionBlock) else {
                return .local(localFailureValue(code: 2, message: "原生桥接未接管本次分析请求"))
            }
            return .started(task)
        }

        switch outcome {
        case .started(let task):
            #if appFlowCheck
            beforeHandleRegistration?()
            #endif
            slot.register(task)
        case .local(let failure):
            // 未接管：临时对象已释放，按凭据归还预留后本地完成一次
            coordinator.releaseReservation(reservationId)
            slot.finish(.failure(failure))
        }
    }

    private static func makeBridgeRequest(_ request: groupingRequest, root: rootIdentity,
                                          photos: [photoAsset]) throws -> similarityBridgeRequest {
        var bridgePhotos: [similarityBridgePhoto] = []
        bridgePhotos.reserveCapacity(photos.count)
        for photo in photos {
            guard photo.libraryId == request.libraryId else {
                throw libraryFailure(code: .invalid, message: "照片 \(photo.id) 的图库标识与请求不一致", inputChanges: [])
            }
            guard !photo.files.isEmpty else {
                throw libraryFailure(code: .invalid, message: "照片 \(photo.id) 没有源文件", inputChanges: [])
            }
            let files = photo.files.sorted { $0.url.path.utf8.lexicographicallyPrecedes($1.url.path.utf8) }
            var bridgeFiles: [similarityBridgeSourceFile] = []
            bridgeFiles.reserveCapacity(files.count)
            for file in files {
                let path = file.url.path
                guard path.hasPrefix("/"), path != root.path else {
                    throw libraryFailure(code: .invalid,
                                         message: "照片 \(photo.id) 的源文件路径无效：\(file.relativeName)", inputChanges: [])
                }
                guard !file.relativeName.isEmpty else {
                    throw libraryFailure(code: .invalid,
                                         message: "照片 \(photo.id) 的源文件缺少相对文件名", inputChanges: [])
                }
                bridgeFiles.append(similarityBridgeSourceFile(
                    path: path, relativeName: file.relativeName, raw: file.kind == .raw,
                    byteSize: file.version.byteSize, contentVersion: file.contentVersion,
                    pixelWidth: file.pixelWidth, pixelHeight: file.pixelHeight,
                    exifOrientation: file.exifOrientation, device: file.version.device, inode: file.version.inode,
                    fileType: file.version.fileType, hasModified: file.version.modified != nil,
                    modifiedSeconds: file.version.modified?.seconds ?? 0,
                    modifiedNanoseconds: file.version.modified?.nanoseconds ?? 0,
                    hasChanged: file.version.changed != nil,
                    changedSeconds: file.version.changed?.seconds ?? 0,
                    changedNanoseconds: file.version.changed?.nanoseconds ?? 0))
            }
            bridgePhotos.append(similarityBridgePhoto(photoId: photo.id, libraryId: photo.libraryId,
                                                      files: bridgeFiles, captured: makeCaptureTime(photo.captured)))
        }
        return similarityBridgeRequest(
            requestId: request.requestId, libraryId: request.libraryId,
            manifestRevision: request.manifestRevision,
            rootIdentity: similarityBridgeRootIdentity(path: root.path, device: root.device, inode: root.inode),
            photos: bridgePhotos, configIdentifier: .coreDefault)
    }

    private static func makeCaptureTime(_ captured: captureTime) -> similarityBridgeCaptureTime {
        let source: similarityBridgeTimeSource
        switch captured.source {
        case .rawCapture: source = .rawCapture
        case .jpegCapture: source = .jpegCapture
        case .otherMetadata: source = .otherMetadata
        case .fileModified: source = .fileModified
        case .missing: source = .missing
        }
        return similarityBridgeCaptureTime(source: source, year: captured.year, month: captured.month, day: captured.day,
                                           hour: captured.hour, minute: captured.minute, second: captured.second,
                                           nanosecond: captured.nanosecond,
                                           hasUtcOffset: captured.utcOffsetMinutes != nil,
                                           utcOffsetMinutes: captured.utcOffsetMinutes ?? 0)
    }

    private static func makeTerminal(result: similarityBridgeResult?, error: (any Error)?, request: groupingRequest,
                                     root: rootIdentity,
                                     sourcesByPhoto: [String: [sourceFile]]) -> similarityTerminal {
        if result != nil, error != nil {
            return .failure(localFailureValue(code: 6, message: "原生分析同时返回结果与错误"))
        }
        if let result {
            return .result(makeResultValue(result))
        }
        if let error {
            return .failure(makeFailureValue(error as NSError, request: request, root: root,
                                             sourcesByPhoto: sourcesByPhoto))
        }
        return .failure(localFailureValue(code: 6, message: "原生分析未返回结果或错误"))
    }

    private static func makeResultValue(_ result: similarityBridgeResult) -> similarityResultValue {
        var days: [similarityDayValue] = []
        days.reserveCapacity(result.days.count)
        for day in result.days {
            var issues: [String] = []
            let groups = day.similarGroups.map { raw -> similarityGroupValue in
                if raw.groupId.isEmpty {
                    issues.append("日期 \(day.dayKey) 存在空组 ID")
                }
                if raw.members.count < 2 {
                    issues.append("相似组 \(raw.groupId) 成员不足两张")
                }
                if !(raw.minPairScore.isFinite && raw.minPairScore >= 0 && raw.minPairScore <= 1) {
                    issues.append("相似组 \(raw.groupId) 的最低分非法")
                }
                if raw.minPairFirst.isEmpty || raw.minPairSecond.isEmpty
                    || raw.minPairFirst == raw.minPairSecond
                    || !raw.members.contains(raw.minPairFirst) || !raw.members.contains(raw.minPairSecond) {
                    issues.append("相似组 \(raw.groupId) 的最低分照片对不在组内")
                }
                return similarityGroupValue(groupId: raw.groupId, memberIds: raw.members,
                                            minPairScore: raw.minPairScore, minPairFirst: raw.minPairFirst,
                                            minPairSecond: raw.minPairSecond)
            }
            let failures = day.failures.map { photoFailure(photoId: $0.photoId, reason: $0.reason) }
            let summaries = day.photoSummaries.map { raw -> photoAnalysisSummary in
                var used: sourceKind?
                if raw.analyzed {
                    switch raw.usedSource?.intValue {
                    case 0: used = .jpeg
                    case 1: used = .rawPreview
                    case 2: used = .rawDecode
                    default: issues.append("照片 \(raw.photoId) 的实际来源枚举无效")
                    }
                } else if raw.usedSource != nil {
                    issues.append("失败项 \(raw.photoId) 带有实际来源")
                }
                return photoAnalysisSummary(
                    photoId: raw.photoId, analyzed: raw.analyzed, usedSource: used,
                    sourceWidth: raw.sourceWidth, sourceHeight: raw.sourceHeight, keypoints: raw.keypoints,
                    weakKeypoints: raw.weakKeypoints,
                    quality: photoQuality(exposureGood: raw.quality.exposureGood, medianLuma: raw.quality.medianLuma,
                                          activeCells: raw.quality.activeCells, sharpness: raw.quality.sharpness))
            }
            let pairs = makePairSummary(day.pairSummary)
            issues.append(contentsOf: pairs.issues)
            days.append(similarityDayValue(dayKey: day.dayKey, normalMembers: day.normalMembers,
                                           similarGroups: groups, failures: failures, summaries: summaries,
                                           timeFallbackCount: day.timeFallbackCount, pairSummary: pairs.value,
                                           issues: issues))
        }
        return similarityResultValue(requestId: result.requestId, libraryId: result.libraryId,
                                     manifestRevision: result.manifestRevision, days: days,
                                     algorithmVersion: result.algorithmVersion,
                                     featureFingerprint: result.featureFingerprint,
                                     evidenceFingerprint: result.evidenceFingerprint,
                                     configFingerprint: result.configFingerprint)
    }

    private static func makePairSummary(_ raw: similarityBridgePairSummary) -> (value: pairSummary, issues: [String]) {
        var issues: [String] = []
        let diagnostics = raw.diagnostics.map { item -> pairDiagnostic in
            let reason: String
            switch item.reason.rawValue {
            case 0: reason = "sourceUnavailable"
            case 1: reason = "computeFailed"
            default:
                reason = ""
                issues.append("照片对诊断 \(item.first)/\(item.second) 的原因枚举无效")
            }
            return pairDiagnostic(first: item.first, second: item.second, reason: reason, details: item.details)
        }
        let value = pairSummary(totalPairs: raw.totalPairs, sourceUnavailableCount: raw.sourceUnavailableCount,
                               computeFailedCount: raw.computeFailedCount, diagnostics: diagnostics,
                               comparedPairs: raw.comparedPairs, skippedPairs: raw.skippedPairs)
        if raw.comparedPairs + raw.skippedPairs != raw.totalPairs {
            issues.append("照片对汇总的已比较与跳过计数之和不等于总数")
        }
        return (value, issues)
    }

    private static func makeFailureValue(_ error: NSError, request: groupingRequest, root: rootIdentity,
                                         sourcesByPhoto: [String: [sourceFile]]) -> similarityFailureValue {
        let code = error.domain == similarityBridgeErrorDomain ? error.code : 6
        let message = (error.userInfo[NSLocalizedDescriptionKey] as? String) ?? ""
        var rejected = error.domain != similarityBridgeErrorDomain
        var changes: [inputChange] = []
        var seen = Set<inputChange>()
        let rawChanges = error.userInfo[similarityBridgeInputChangesKey] as? [similarityBridgeInputChange] ?? []
        for raw in rawChanges {
            guard let change = attributeChange(raw, request: request, root: root, sourcesByPhoto: sourcesByPhoto) else {
                rejected = true
                continue
            }
            if seen.insert(change).inserted { changes.append(change) }
        }
        var pairFailures: [similarityPairFailureValue] = []
        let rawFailures = error.userInfo[similarityBridgePairFailuresKey] as? [similarityBridgePairFailure] ?? []
        for raw in rawFailures {
            let summary = makePairSummary(raw.pairSummary)
            if !summary.issues.isEmpty { rejected = true }
            pairFailures.append(similarityPairFailureValue(dayKey: raw.dayKey, pairSummary: summary.value))
        }
        let estimate = (error.userInfo[similarityBridgePeakEstimateKey] as? NSNumber)?.uint64Value
        return similarityFailureValue(code: code, message: message, inputChanges: changes, pairFailures: pairFailures,
                                      peakEstimate: estimate, rejected: rejected)
    }

    private static func attributeChange(_ raw: similarityBridgeInputChange, request: groupingRequest,
                                        root: rootIdentity,
                                        sourcesByPhoto: [String: [sourceFile]]) -> inputChange? {
        guard raw.requestId == request.requestId,
              raw.libraryId == request.libraryId,
              raw.manifestRevision == request.manifestRevision,
              raw.rootIdentity.path == root.path, raw.rootIdentity.device == root.device,
              raw.rootIdentity.inode == root.inode else {
            return nil
        }
        if raw.scope == similarityBridgeInputChangeScope.source {
            guard let photoId = raw.photoId, let relativeName = raw.relativeName,
                  !photoId.isEmpty, !relativeName.isEmpty,
                  let files = sourcesByPhoto[photoId],
                  files.contains(where: { $0.relativeName == relativeName
                                          && $0.contentVersion == raw.contentVersion }) else {
                return nil
            }
            return inputChange(libraryId: request.libraryId, manifestRevision: request.manifestRevision, root: root,
                               scope: .source(photoId: photoId, relativeName: relativeName,
                                              contentVersion: raw.contentVersion))
        }
        if raw.scope == similarityBridgeInputChangeScope.root {
            return inputChange(libraryId: request.libraryId, manifestRevision: request.manifestRevision, root: root,
                               scope: .root)
        }
        return nil
    }

    private static func makeLibraryFailure(_ failure: similarityFailureValue) -> libraryFailure {
        var message = failure.message
        if failure.code == 5, !failure.pairFailures.isEmpty {
            let total = failure.pairFailures.reduce(UInt64(0)) { $0 + $1.pairSummary.computeFailedCount }
            message = "相似度计算失败，\(total) 对未能完成计算"
        } else if failure.code == 4, message.isEmpty, let estimate = failure.peakEstimate {
            message = "分析预算不足，估算峰值 \(estimate) 字节"
        }
        if message.isEmpty { message = "相似度分析失败" }
        if failure.rejected {
            return libraryFailure(code: .unreadable,
                                  message: "原生输入变化或错误明细无法归属到本次请求：\(message)",
                                  inputChanges: failure.inputChanges)
        }
        var reason = libraryFailure.reason(rawValue: failure.code) ?? (failure.inputChanges.isEmpty ? .unreadable
                                                                                                    : .changed)
        if reason == .changed, failure.inputChanges.isEmpty { reason = .unreadable }
        return libraryFailure(code: reason, message: message, inputChanges: failure.inputChanges)
    }

    private static func makeSnapshot(_ value: similarityResultValue, request: groupingRequest,
                                     batches: [photoDayPartition.batch]) throws -> groupingSnapshot {
        guard value.requestId == request.requestId else {
            throw invalidResultFailure("原生结果的请求 ID 与当前请求不一致")
        }
        guard value.libraryId == request.libraryId else {
            throw invalidResultFailure("原生结果的图库 ID 与当前请求不一致")
        }
        guard value.manifestRevision == request.manifestRevision else {
            throw invalidResultFailure("原生结果的清单版本与当前请求不一致")
        }
        for field in [value.algorithmVersion, value.featureFingerprint, value.evidenceFingerprint,
                      value.configFingerprint] where field.isEmpty {
            throw invalidResultFailure("原生结果缺少算法版本或指纹")
        }
        let ascending = Array(batches.filter { !$0.dayKey.isEmpty }.reversed())
        guard value.days.count == ascending.count else {
            throw invalidResultFailure("原生日期数 \(value.days.count) 与提交的已知日期数 \(ascending.count) 不一致")
        }
        var daysByKey: [String: similarityDayValue] = [:]
        for (index, day) in value.days.enumerated() {
            guard day.dayKey == ascending[index].dayKey else {
                throw invalidResultFailure("原生日期未按升序覆盖提交的已知日期：\(day.dayKey)")
            }
            daysByKey[day.dayKey] = day
        }
        var days: [dayGrouping] = []
        days.reserveCapacity(batches.count)
        for batch in batches {
            if batch.dayKey.isEmpty {
                days.append(makeUnknownDay(batch, libraryId: request.libraryId))
                continue
            }
            guard let day = daysByKey[batch.dayKey] else {
                throw invalidResultFailure("原生结果缺少日期 \(batch.dayKey)")
            }
            days.append(try makeKnownDay(day, batch: batch, libraryId: request.libraryId))
        }
        return groupingSnapshot(requestId: request.requestId, libraryId: request.libraryId,
                                manifestRevision: request.manifestRevision, source: .similarity, days: days,
                                algorithmVersion: value.algorithmVersion,
                                featureFingerprint: value.featureFingerprint,
                                evidenceFingerprint: value.evidenceFingerprint,
                                configFingerprint: value.configFingerprint)
    }

    private static func makeKnownDay(_ day: similarityDayValue, batch: photoDayPartition.batch,
                                     libraryId: String) throws -> dayGrouping {
        guard let expectedFallback = UInt64(exactly: batch.timeFallbackCount) else {
            throw invalidResultFailure("日期 \(day.dayKey) 的时间回退数无效")
        }
        guard day.issues.isEmpty else {
            throw invalidResultFailure("日期 \(day.dayKey) 的原生结果无效：\(day.issues[0])")
        }
        let orderedIds = batch.photos.map(\.id)
        guard day.summaries.map(\.photoId) == orderedIds else {
            throw invalidResultFailure("日期 \(day.dayKey) 的首次摘要顺序与日内有序 ID 不一致")
        }
        guard day.timeFallbackCount == expectedFallback else {
            throw invalidResultFailure("日期 \(day.dayKey) 的时间回退数与输入不一致")
        }
        let normal = day.normalMembers.isEmpty ? nil : reviewGroup(
            groupId: stableGroupId(kind: .normal, libraryId: libraryId, dayKey: day.dayKey,
                                   memberIds: day.normalMembers),
            kind: .normal, memberIds: day.normalMembers, minPairScore: nil, minPairFirst: nil, minPairSecond: nil)
        let similar = day.similarGroups.map { group in
            reviewGroup(groupId: group.groupId, kind: .similar, memberIds: group.memberIds,
                        minPairScore: group.minPairScore, minPairFirst: group.minPairFirst,
                        minPairSecond: group.minPairSecond)
        }
        return dayGrouping(dayKey: day.dayKey, orderedIds: orderedIds, normalGroup: normal, similarGroups: similar,
                           timeFallbackCount: batch.timeFallbackCount, failures: day.failures,
                           photoSummaries: day.summaries, pairSummary: day.pairSummary)
    }

    private static func makeUnknownDay(_ batch: photoDayPartition.batch, libraryId: String) -> dayGrouping {
        let orderedIds = batch.photos.map(\.id)
        let normal = reviewGroup(groupId: stableGroupId(kind: .normal, libraryId: libraryId, dayKey: batch.dayKey,
                                                         memberIds: orderedIds),
                                 kind: .normal, memberIds: orderedIds, minPairScore: nil, minPairFirst: nil,
                                 minPairSecond: nil)
        return dayGrouping(dayKey: batch.dayKey, orderedIds: orderedIds, normalGroup: normal, similarGroups: [],
                           timeFallbackCount: batch.timeFallbackCount, failures: [], photoSummaries: nil,
                           pairSummary: nil)
    }
}

#if appFlowCheck
extension similarityGroupingProvider {
    @TaskLocal static var beforeHandleRegistration: (@Sendable () -> Void)?
    @TaskLocal static var inspectRequest: (@Sendable (groupingRequest, similarityBridgeRequest) throws -> Void)?

    static func requestForCheck(_ request: groupingRequest, root: rootIdentity) throws -> similarityBridgeRequest {
        try makeBridgeRequest(request, root: root, photos: request.photos)
    }

    static func registerCheckRequest(requestId: UUID, outputDirectory: URL,
                                     config: similarityBridgeConfig = .coreDefault,
                                     derivation: similarityBridgeCheckDerivation = .none) {
        similarityBridge.registerCheckRequest(requestId, outputDirectory: outputDirectory.path,
                                              config: config, derivation: derivation)
    }
}
#endif
