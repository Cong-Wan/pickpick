// version: 1.0
// author: wilbur
// decription: 预览与选片图像的来源选择、降采样、缓存、可见图租约与失效

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct imageBudget: Equatable, Sendable {
    var thumbnailCacheBytes: UInt64 = 64 << 20
    var mainCacheBytes: UInt64 = 256 << 20
    var visibleBytes: UInt64 = 256 << 20

    static let initial = imageBudget()
}

struct imageUsage: Equatable, Sendable {
    let thumbnailCacheBytes: UInt64
    let peakThumbnailCacheBytes: UInt64
    let thumbnailCacheCount: Int
    let mainCacheBytes: UInt64
    let peakMainCacheBytes: UInt64
    let mainCacheCount: Int
    let visibleBytes: UInt64
    let peakVisibleBytes: UInt64
    let visibleCount: Int
    let inFlightKeys: Int
    let peakInFlightKeys: Int
    let coalescedRequests: UInt64
    let cancelledJobs: UInt64
    let evictedEntries: UInt64
    let rawFullDecodes: UInt64
}

enum imageServiceError: LocalizedError, Sendable {
    case invalidRequest(String)
    case unavailable(photoId: String, relativeName: String, reason: String)
    case displayBudget(photoId: String, relativeName: String)
    case resolutionLimited(photoId: String, relativeName: String, currentLongEdge: Int, requestedLongEdge: Int)
    case invalidated(photoId: String, relativeName: String)

    var errorDescription: String? {
        switch self {
        case .invalidRequest(let text):
            return text
        case .unavailable(_, let name, let reason):
            return "\(name)：\(reason)"
        case .displayBudget(_, let name):
            return "\(name)：可见图额度不足，没有可用的显示尺寸"
        case .resolutionLimited(_, let name, let current, let requested):
            return "\(name)：分辨率受限，保留当前 \(current) 像素图像，未升级到 \(requested) 像素"
        case .invalidated(_, let name):
            return "\(name)：输入已变化，图像已失效"
        }
    }
}

enum imageReadPath: String, Sendable { case cache, primaryImage, embeddedPreview, systemRawDecode, sample }

struct imageDecodeRecord: Equatable, Sendable {
    let revision: UUID
    let libraryId: String
    let photoId: String
    let relativeName: String
    let contentVersion: UInt64
    let role: displayRole
    let requestedSource: displaySource
    let targetLongEdge: Int
    let path: imageReadPath
    let actualSource: sourceKind
    let container: rawContainerKind?
    let entryTag: UInt16
    let entryType: UInt16
    let embeddedOffset: UInt64
    let embeddedLength: UInt64
    let sourceWidth: Int
    let sourceHeight: Int
    let orientation: Int
    let orientationBasis: String
    let effectiveWidth: Int
    let effectiveHeight: Int
    let deliveredWidth: Int
    let deliveredHeight: Int
    let bytes: UInt64
    let notice: String?
    let rawFullDecode: Bool
    let frame: Int
    let upgradeNote: String?
}

enum imageSizeLadder {
    static let steps = [160, 240, 320, 480, 640, 960, 1280, 1920, 2560, 3200, 3840, 5120, 6400, 8192, 12288]

    static func bucket(for longEdge: Int) -> Int {
        let value = max(1, longEdge)
        guard let last = steps.last, value < last else { return value }
        return steps.first { $0 >= value } ?? value
    }

    static func lower(than bucket: Int) -> Int? {
        steps.last { $0 < bucket }
    }
}

struct sampleFrameTransform: Equatable, Sendable {
    let scale: Double
    let translateX: Double
    let translateY: Double
    let brightness: Double
    let saturation: Double
    let contrast: Double

    static func forFrame(_ frame: Int) -> sampleFrameTransform {
        switch frame {
        case 1: return sampleFrameTransform(scale: 1.14, translateX: -0.03, translateY: -0.01,
                                            brightness: 1.06, saturation: 0.95, contrast: 1)
        case 2: return sampleFrameTransform(scale: 1.08, translateX: 0.02, translateY: -0.03,
                                            brightness: 0.90, saturation: 1.10, contrast: 1)
        case 3: return sampleFrameTransform(scale: 1.22, translateX: 0.05, translateY: 0.04,
                                            brightness: 1.04, saturation: 1, contrast: 1.07)
        default: return sampleFrameTransform(scale: 1, translateX: 0, translateY: 0,
                                             brightness: 1, saturation: 1, contrast: 1)
        }
    }

    var isIdentity: Bool { scale == 1 && translateX == 0 && translateY == 0 }
    var hasFilter: Bool { brightness != 1 || saturation != 1 || contrast != 1 }
}

private struct pixelSize: Equatable, Sendable {
    let width: Int
    let height: Int
    var longEdge: Int { max(width, height) }
}

private struct sourceGeometry: Equatable, Sendable {
    let index: Int
    let width: Int
    let height: Int
    let orientation: Int
    let basis: String
    let effective: pixelSize
}

private struct sourceProbe: Sendable {
    let index: Int
    let geometry: sourceGeometry
}

private struct decodeQuota: Sendable {
    let rowBytes: Int
    let outputBytes: UInt64
    let reserved: UInt64
}

private struct imageCacheKey: Hashable, Sendable {
    let revision: UUID
    let photoId: String
    let relativeName: String
    let contentVersion: UInt64
    let kind: fileKind
    let bucket: Int
    let frame: Int

    var text: String {
        "\(revision.uuidString)|\(photoId)|\(relativeName)|\(contentVersion)|\(kind.rawValue)|\(bucket)|\(frame)"
    }
}

private struct cachedEntry: Sendable {
    let pixels: CGImage
    let actualSource: sourceKind
    let notice: String?
    let delivered: pixelSize
    let maxLongEdge: Int
    let bytes: UInt64
    let record: imageDecodeRecord

    func with(notice newNotice: String?, upgradeNote: String?) -> cachedEntry {
        cachedEntry(pixels: pixels, actualSource: actualSource, notice: newNotice, delivered: delivered,
                    maxLongEdge: maxLongEdge, bytes: bytes,
                    record: record.with(notice: newNotice, upgradeNote: upgradeNote))
    }
}

private extension imageDecodeRecord {
    func with(path newPath: imageReadPath) -> imageDecodeRecord {
        imageDecodeRecord(revision: revision, libraryId: libraryId, photoId: photoId, relativeName: relativeName,
                          contentVersion: contentVersion, role: role, requestedSource: requestedSource,
                          targetLongEdge: targetLongEdge, path: newPath, actualSource: actualSource,
                          container: container, entryTag: entryTag, entryType: entryType,
                          embeddedOffset: embeddedOffset, embeddedLength: embeddedLength,
                          sourceWidth: sourceWidth, sourceHeight: sourceHeight, orientation: orientation,
                          orientationBasis: orientationBasis, effectiveWidth: effectiveWidth,
                          effectiveHeight: effectiveHeight, deliveredWidth: deliveredWidth,
                          deliveredHeight: deliveredHeight, bytes: bytes, notice: notice,
                          rawFullDecode: rawFullDecode, frame: frame, upgradeNote: upgradeNote)
    }

    func with(notice newNotice: String?, upgradeNote newNote: String?) -> imageDecodeRecord {
        imageDecodeRecord(revision: revision, libraryId: libraryId, photoId: photoId, relativeName: relativeName,
                          contentVersion: contentVersion, role: role, requestedSource: requestedSource,
                          targetLongEdge: targetLongEdge, path: path, actualSource: actualSource,
                          container: container, entryTag: entryTag, entryType: entryType,
                          embeddedOffset: embeddedOffset, embeddedLength: embeddedLength,
                          sourceWidth: sourceWidth, sourceHeight: sourceHeight, orientation: orientation,
                          orientationBasis: orientationBasis, effectiveWidth: effectiveWidth,
                          effectiveHeight: effectiveHeight, deliveredWidth: deliveredWidth,
                          deliveredHeight: deliveredHeight, bytes: bytes, notice: newNotice,
                          rawFullDecode: rawFullDecode, frame: frame, upgradeNote: newNote)
    }
}

private struct imagePlan: Sendable {
    let revision: UUID
    let libraryId: String
    let photoId: String
    let role: displayRole
    let requestedSource: displaySource
    let requestedLongEdge: Int
    let root: rootIdentity?
    let file: sourceFile?
    let sample: sampleFrame?
    let frame: Int

    var relativeName: String { file?.relativeName ?? sample?.url.lastPathComponent ?? "" }
    var contentVersion: UInt64 { file?.contentVersion ?? 0 }
    var kind: fileKind { file?.kind ?? .jpeg }

    func key(bucket: Int) -> imageCacheKey {
        imageCacheKey(revision: revision, photoId: photoId, relativeName: relativeName,
                      contentVersion: contentVersion, kind: kind, bucket: bucket, frame: frame)
    }

    func replacing(file newFile: sourceFile) -> imagePlan {
        imagePlan(revision: revision, libraryId: libraryId, photoId: photoId, role: role,
                  requestedSource: requestedSource, requestedLongEdge: requestedLongEdge,
                  root: root, file: newFile, sample: nil, frame: frame)
    }
}

private struct visibleSlot: Hashable, Sendable {
    let revision: UUID
    let photoId: String
    let role: displayRole
    let source: displaySource
}

private struct visibleLease: Sendable {
    let id: UUID
    let slot: visibleSlot
    let buffer: ObjectIdentifier
    let bytes: UInt64
    let longEdge: Int
    let sourceSize: pixelSize
}

private final class visibleLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var leases: [UUID: visibleLease] = [:]
    private var total: UInt64 = 0
    private var peak: UInt64 = 0

    func reserve(_ lease: visibleLease, limit: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let shared = leases.values.contains { $0.buffer == lease.buffer }
        if !shared {
            guard lease.bytes <= availableLocked(for: lease.slot, limit: limit) else { return false }
            total += lease.bytes
            peak = max(peak, total)
        }
        leases[lease.id] = lease
        return true
    }

    private func availableLocked(for slot: visibleSlot, limit: UInt64) -> UInt64 {
        guard total < limit else { return 0 }
        let free = limit - total
        guard slot.role != .thumbnail else { return free }
        var fixed: UInt64 = 0
        var occupied: UInt64 = 0
        var buffers = Set<ObjectIdentifier>()
        for lease in leases.values where lease.slot.role == .thumbnail || lease.slot == slot {
            guard buffers.insert(lease.buffer).inserted else { continue }
            if lease.slot.role == .thumbnail { fixed += lease.bytes } else { occupied += lease.bytes }
        }
        let allocation = (limit - fixed) / (slot.role == .comparison ? 2 : 1)
        return occupied < allocation ? min(free, allocation - occupied) : 0
    }

    func release(_ id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard let lease = leases.removeValue(forKey: id),
              !leases.values.contains(where: { $0.buffer == lease.buffer }) else { return }
        total -= lease.bytes
    }

    func upgrade(for slot: visibleSlot, limit: UInt64) -> (current: Int, source: pixelSize, free: UInt64)? {
        lock.lock()
        defer { lock.unlock() }
        guard let old = leases.values.filter({ $0.slot == slot }).max(by: { $0.longEdge < $1.longEdge }) else { return nil }
        return (old.longEdge, old.sourceSize, availableLocked(for: slot, limit: limit))
    }

    func snapshot() -> (bytes: UInt64, peak: UInt64, count: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (total, peak, leases.count)
    }
}

private final class pixelBufferBox {
    let pointer: UnsafeMutableRawPointer
    let byteCount: Int

    init(byteCount: Int) {
        pointer = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
        self.byteCount = byteCount
    }

    deinit { pointer.deallocate() }
}

private struct renderedImage: Sendable {
    let pixels: CGImage
    let width: Int
    let height: Int
    let bytes: UInt64
    let intermediateBytes: UInt64
}

private final class decodeJob: @unchecked Sendable {
    let key: imageCacheKey
    let plan: imagePlan
    let bucket: Int
    var waiters: [UUID: CheckedContinuation<cachedEntry, Error>] = [:]
    var task: Task<Void, Never>?
    var settled = false

    init(key: imageCacheKey, plan: imagePlan, bucket: Int) {
        self.key = key
        self.plan = plan
        self.bucket = bucket
    }
}

private final class jobTicket: @unchecked Sendable {
    var job: decodeJob?
    var cancelled = false
}

final class photoImageService: @unchecked Sendable {
    static let shared = photoImageService()

    private let lock = NSLock()
    private let ledger = visibleLedger()
    private var budget = imageBudget.initial

    private var thumbnailEntries: [imageCacheKey: cachedEntry] = [:]
    private var thumbnailOrder: [imageCacheKey] = []
    private var thumbnailBytes: UInt64 = 0
    private var peakThumbnailBytes: UInt64 = 0

    private var mainEntries: [imageCacheKey: cachedEntry] = [:]
    private var mainOrder: [imageCacheKey] = []
    private var mainBytes: UInt64 = 0
    private var peakMainBytes: UInt64 = 0

    private var inFlight: [imageCacheKey: decodeJob] = [:]
    private var peakInFlightKeys = 0
    private var invalidScopes: [UUID: Set<inputScope>] = [:]

    private var records: [imageDecodeRecord] = []
    private var coalescedRequests: UInt64 = 0
    private var cancelledJobs: UInt64 = 0
    private var evictedEntries: UInt64 = 0
    private var rawFullDecodes: UInt64 = 0

    private init() {}

    func image(for request: displayRequest, photo: photoAsset, library: acceptedLibrary) async throws -> displayImage {
        let base = try makePlan(request: request, photo: photo, library: library)
        var plans = [base]
        if base.role == .thumbnail, let file = base.file,
           let alternate = photo.files.first(where: { $0.relativeName != file.relativeName }) {
            plans.append(base.replacing(file: alternate))
        }
        var last: Error?
        for plan in plans {
            do {
                return try await deliver(plan: plan)
            } catch let error as imageServiceError {
                switch error {
                case .unavailable, .invalidated: last = error
                default: throw error
                }
            }
        }
        throw last ?? imageServiceError.invalidRequest("照片没有可读取的图像来源")
    }

    func invalidate(_ change: inputChange) {
        invalidate([change])
    }

    func invalidate(_ changes: [inputChange]) {
        guard !changes.isEmpty else { return }
        var cancelled: [decodeJob] = []
        var pending: [(CheckedContinuation<cachedEntry, Error>, imageServiceError)] = []
        lock.lock()
        for change in changes {
            invalidScopes[change.manifestRevision, default: []].insert(change.scope)
            evictLocked(revision: change.manifestRevision, scope: change.scope)
            for (key, job) in inFlight where key.revision == change.manifestRevision
                && scopeMatches(change.scope, key) && !job.settled {
                job.settled = true
                let failure = imageServiceError.invalidated(photoId: key.photoId, relativeName: key.relativeName)
                pending.append(contentsOf: job.waiters.values.map { ($0, failure) })
                job.waiters.removeAll()
                cancelled.append(job)
            }
        }
        for job in cancelled { inFlight.removeValue(forKey: job.key) }
        cancelledJobs += UInt64(cancelled.count)
        lock.unlock()
        for (continuation, failure) in pending { continuation.resume(throwing: failure) }
        for job in cancelled { job.task?.cancel() }
    }

    func retire(revision: UUID) {
        var cancelled: [decodeJob] = []
        var pending: [(CheckedContinuation<cachedEntry, Error>, imageServiceError)] = []
        lock.lock()
        evictLocked(revision: revision, scope: .root)
        invalidScopes.removeValue(forKey: revision)
        for (key, job) in inFlight where key.revision == revision && !job.settled {
            job.settled = true
            let failure = imageServiceError.invalidated(photoId: key.photoId, relativeName: key.relativeName)
            pending.append(contentsOf: job.waiters.values.map { ($0, failure) })
            job.waiters.removeAll()
            cancelled.append(job)
        }
        for job in cancelled { inFlight.removeValue(forKey: job.key) }
        cancelledJobs += UInt64(cancelled.count)
        lock.unlock()
        for (continuation, failure) in pending { continuation.resume(throwing: failure) }
        for job in cancelled { job.task?.cancel() }
    }

    func isInvalid(revision: UUID, photoId: String, relativeName: String, contentVersion: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isInvalidLocked(revision: revision, photoId: photoId, relativeName: relativeName,
                               contentVersion: contentVersion)
    }

    func setBudget(_ newValue: imageBudget) {
        lock.lock()
        budget = imageBudget(thumbnailCacheBytes: newValue.thumbnailCacheBytes,
                             mainCacheBytes: newValue.mainCacheBytes,
                             visibleBytes: newValue.visibleBytes)
        lock.unlock()
    }

    var currentBudget: imageBudget {
        lock.lock()
        defer { lock.unlock() }
        return budget
    }

    func usage() -> imageUsage {
        let visible = ledger.snapshot()
        lock.lock()
        defer { lock.unlock() }
        return imageUsage(thumbnailCacheBytes: thumbnailBytes, peakThumbnailCacheBytes: peakThumbnailBytes,
                          thumbnailCacheCount: thumbnailEntries.count,
                          mainCacheBytes: mainBytes, peakMainCacheBytes: peakMainBytes,
                          mainCacheCount: mainEntries.count,
                          visibleBytes: visible.bytes, peakVisibleBytes: visible.peak, visibleCount: visible.count,
                          inFlightKeys: inFlight.count, peakInFlightKeys: peakInFlightKeys,
                          coalescedRequests: coalescedRequests, cancelledJobs: cancelledJobs,
                          evictedEntries: evictedEntries, rawFullDecodes: rawFullDecodes)
    }

    func recentRecords(limit: Int) -> [imageDecodeRecord] {
        lock.lock()
        defer { lock.unlock() }
        guard limit > 0 else { return [] }
        return Array(records.suffix(limit))
    }

    private func makePlan(request: displayRequest, photo: photoAsset, library: acceptedLibrary) throws -> imagePlan {
        guard request.revision == library.revision else {
            throw imageServiceError.invalidRequest("请求的清单版本与已接受图库不一致")
        }
        guard request.photoId == photo.id, photo.libraryId == library.manifest.libraryId else {
            throw imageServiceError.invalidRequest("请求的照片不属于当前图库")
        }
        guard request.longEdge > 0 else {
            throw imageServiceError.invalidRequest("目标长边必须为正")
        }
        if let sample = photo.sample {
            return imagePlan(revision: request.revision, libraryId: library.manifest.libraryId, photoId: photo.id,
                             role: request.role, requestedSource: request.source, requestedLongEdge: request.longEdge,
                             root: nil, file: nil, sample: sample, frame: sample.frame)
        }
        guard !photo.files.isEmpty else {
            throw imageServiceError.invalidRequest("照片没有可读取的源文件")
        }
        let wanted: fileKind = request.source == .raw ? .raw : .jpeg
        let selected = photo.files.first { $0.kind == wanted } ?? photo.files[0]
        return imagePlan(revision: request.revision, libraryId: library.manifest.libraryId, photoId: photo.id,
                         role: request.role, requestedSource: request.source, requestedLongEdge: request.longEdge,
                         root: library.manifest.root, file: selected, sample: nil, frame: -1)
    }

    private func deliver(plan: imagePlan) async throws -> displayImage {
        let slot = visibleSlot(revision: plan.revision, photoId: plan.photoId, role: plan.role,
                               source: plan.requestedSource)
        var bucket = imageSizeLadder.bucket(for: plan.requestedLongEdge)
        while true {
            try taskBoundary.check()
            let upgrade = plan.role == .thumbnail ? nil : ledger.upgrade(for: slot, limit: currentBudget.visibleBytes)
            var skip = false
            if let upgrade, bucket > upgrade.current, upgrade.source.longEdge > upgrade.current {
                let output = outputSize(effective: upgrade.source, target: bucket)
                let quota = try makeQuota(plan: plan, output: output, embedded: 0, rawIntermediate: 0)
                skip = quota.outputBytes > upgrade.free
            }
            if !skip {
                let entry = try await resolve(plan: plan, bucket: bucket)
                if let image = try reserve(entry: entry, plan: plan) { return image }
            }
            guard let lower = imageSizeLadder.lower(than: bucket) else {
                throw imageServiceError.displayBudget(photoId: plan.photoId, relativeName: plan.relativeName)
            }
            if let current = upgrade?.current, lower <= current {
                if skip { try verifySource(plan) }
                throw imageServiceError.resolutionLimited(photoId: plan.photoId, relativeName: plan.relativeName,
                                                          currentLongEdge: current, requestedLongEdge: bucket)
            }
            bucket = lower
        }
    }

    private func verifySource(_ plan: imagePlan) throws {
        guard let file = plan.file else { return }
        do {
            let handle = try verifiedFile.open(file, root: plan.root)
            defer { handle.close() }
            try handle.revalidate(root: plan.root)
        } catch let error as verifiedFileError {
            let failure = classify(error, plan: plan)
            if let failure = failure as? libraryFailure { invalidate(failure.inputChanges) }
            throw failure
        }
    }

    private func resolve(plan: imagePlan, bucket: Int) async throws -> cachedEntry {
        let key = plan.key(bucket: bucket)
        if let hit = lookup(key: key, role: plan.role, bucket: bucket) {
            try verifySource(plan)
            try taskBoundary.check()
            appendRecord(hit.record.with(path: .cache))
            return hit
        }
        return try await decode(plan: plan, key: key, bucket: bucket)
    }

    private func lookup(key: imageCacheKey, role: displayRole, bucket: Int) -> cachedEntry? {
        lock.lock()
        defer { lock.unlock() }
        let entry: cachedEntry?
        if role == .thumbnail {
            entry = thumbnailEntries[key]
            if entry != nil { touchThumbnailLocked(key) }
        } else {
            entry = mainEntries[key]
            if entry != nil { touchMainLocked(key) }
        }
        guard let entry else { return nil }
        guard entry.delivered.longEdge >= min(bucket, entry.maxLongEdge) else { return nil }
        guard !isInvalidLocked(revision: key.revision, photoId: key.photoId, relativeName: key.relativeName,
                               contentVersion: key.contentVersion) else { return nil }
        return entry
    }

    private func touchThumbnailLocked(_ key: imageCacheKey) {
        if let index = thumbnailOrder.firstIndex(of: key) { thumbnailOrder.remove(at: index) }
        thumbnailOrder.append(key)
    }

    private func touchMainLocked(_ key: imageCacheKey) {
        if let index = mainOrder.firstIndex(of: key) { mainOrder.remove(at: index) }
        mainOrder.append(key)
    }

    private func commitLocked(entry: cachedEntry, key: imageCacheKey, role: displayRole) {
        if role == .thumbnail {
            insertThumbnailLocked(entry, key: key)
        } else {
            insertMainLocked(entry, key: key)
        }
        appendRecordLocked(entry.record)
    }

    private func insertThumbnailLocked(_ entry: cachedEntry, key: imageCacheKey) {
        if let previous = thumbnailEntries.removeValue(forKey: key) {
            thumbnailBytes -= previous.bytes
            if let index = thumbnailOrder.firstIndex(of: key) { thumbnailOrder.remove(at: index) }
        }
        guard entry.bytes <= budget.thumbnailCacheBytes else { return }
        while !thumbnailOrder.isEmpty, thumbnailBytes + entry.bytes > budget.thumbnailCacheBytes {
            let oldest = thumbnailOrder.removeFirst()
            if let removed = thumbnailEntries.removeValue(forKey: oldest) {
                thumbnailBytes -= removed.bytes
                evictedEntries += 1
            }
        }
        guard thumbnailBytes + entry.bytes <= budget.thumbnailCacheBytes else { return }
        thumbnailEntries[key] = entry
        thumbnailOrder.append(key)
        thumbnailBytes += entry.bytes
        peakThumbnailBytes = max(peakThumbnailBytes, thumbnailBytes)
    }

    private func insertMainLocked(_ entry: cachedEntry, key: imageCacheKey) {
        if let previous = mainEntries.removeValue(forKey: key) {
            mainBytes -= previous.bytes
            if let index = mainOrder.firstIndex(of: key) { mainOrder.remove(at: index) }
        }
        guard entry.bytes <= budget.mainCacheBytes else { return }
        while !mainOrder.isEmpty, mainBytes + entry.bytes > budget.mainCacheBytes {
            let oldest = mainOrder.removeFirst()
            if let removed = mainEntries.removeValue(forKey: oldest) {
                mainBytes -= removed.bytes
                evictedEntries += 1
            }
        }
        guard mainBytes + entry.bytes <= budget.mainCacheBytes else { return }
        mainEntries[key] = entry
        mainOrder.append(key)
        mainBytes += entry.bytes
        peakMainBytes = max(peakMainBytes, mainBytes)
    }

    private func evictLocked(revision: UUID, scope: inputScope) {
        func matches(_ key: imageCacheKey) -> Bool {
            key.revision == revision && scopeMatches(scope, key)
        }
        for key in thumbnailOrder.filter(matches) {
            if let removed = thumbnailEntries.removeValue(forKey: key) {
                thumbnailBytes -= removed.bytes
                evictedEntries += 1
            }
        }
        thumbnailOrder.removeAll(where: matches)
        for key in mainOrder.filter(matches) {
            if let removed = mainEntries.removeValue(forKey: key) {
                mainBytes -= removed.bytes
                evictedEntries += 1
            }
        }
        mainOrder.removeAll(where: matches)
    }

    private func scopeMatches(_ scope: inputScope, _ key: imageCacheKey) -> Bool {
        switch scope {
        case .root:
            return true
        case .source(let photoId, let relativeName, let contentVersion):
            return key.photoId == photoId && key.relativeName == relativeName && key.contentVersion == contentVersion
        }
    }

    private func isInvalidLocked(revision: UUID, photoId: String, relativeName: String, contentVersion: UInt64) -> Bool {
        guard let scopes = invalidScopes[revision] else { return false }
        if scopes.contains(.root) { return true }
        return scopes.contains(.source(photoId: photoId, relativeName: relativeName, contentVersion: contentVersion))
    }

    private func appendRecordLocked(_ record: imageDecodeRecord) {
        records.append(record)
        if records.count > 512 { records.removeFirst(records.count - 512) }
    }

    private func appendRecord(_ record: imageDecodeRecord) {
        lock.lock()
        appendRecordLocked(record)
        lock.unlock()
    }

    private func decode(plan: imagePlan, key: imageCacheKey, bucket: Int) async throws -> cachedEntry {
        let token = UUID()
        let ticket = jobTicket()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<cachedEntry, Error>) in
                lock.lock()
                if ticket.cancelled || Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if isInvalidLocked(revision: key.revision, photoId: key.photoId, relativeName: key.relativeName,
                                   contentVersion: key.contentVersion) {
                    lock.unlock()
                    continuation.resume(throwing: imageServiceError.invalidated(photoId: key.photoId, relativeName: key.relativeName))
                    return
                }
                let job: decodeJob
                if let existing = inFlight[key], !existing.settled {
                    coalescedRequests += 1
                    job = existing
                } else {
                    job = decodeJob(key: key, plan: plan, bucket: bucket)
                    inFlight[key] = job
                    peakInFlightKeys = max(peakInFlightKeys, inFlight.count)
                    job.task = makeTask(job: job)
                }
                job.waiters[token] = continuation
                ticket.job = job
                lock.unlock()
            }
        } onCancel: {
            cancel(token: token, ticket: ticket)
        }
    }

    private func makeTask(job: decodeJob) -> Task<Void, Never> {
        let plan = job.plan
        let bucket = job.bucket
        return Task { [self] in
            var outcome: Result<cachedEntry, Error>
            do {
                outcome = .success(try await produce(plan: plan, bucket: bucket))
            } catch {
                outcome = .failure(error)
            }
            finish(job: job, outcome: outcome)
        }
    }

    private func finish(job: decodeJob, outcome: Result<cachedEntry, Error>) {
        lock.lock()
        guard inFlight[job.key] === job, !job.settled else {
            lock.unlock()
            return
        }
        if case .success(let entry) = outcome {
            commitLocked(entry: entry, key: job.key, role: job.plan.role)
        }
        job.settled = true
        inFlight.removeValue(forKey: job.key)
        let waiters = job.waiters
        job.waiters.removeAll()
        lock.unlock()
        for continuation in waiters.values { continuation.resume(with: outcome) }
    }

    private func cancel(token: UUID, ticket: jobTicket) {
        var task: Task<Void, Never>?
        var continuation: CheckedContinuation<cachedEntry, Error>?
        lock.lock()
        ticket.cancelled = true
        if let job = ticket.job, !job.settled {
            continuation = job.waiters.removeValue(forKey: token)
            if job.waiters.isEmpty {
                job.settled = true
                if inFlight[job.key] === job { inFlight.removeValue(forKey: job.key) }
                task = job.task
                cancelledJobs += 1
            }
        }
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
        task?.cancel()
    }

    private func reserve(entry: cachedEntry, plan: imagePlan) throws -> displayImage? {
        let slot = visibleSlot(revision: plan.revision, photoId: plan.photoId, role: plan.role,
                               source: plan.requestedSource)
        let sourceSize = pixelSize(width: entry.record.effectiveWidth, height: entry.record.effectiveHeight)
        let lease = visibleLease(id: UUID(), slot: slot, buffer: ObjectIdentifier(entry.pixels), bytes: entry.bytes,
                                 longEdge: entry.delivered.longEdge, sourceSize: sourceSize)
        lock.lock()
        if isInvalidLocked(revision: plan.revision, photoId: plan.photoId, relativeName: plan.relativeName,
                           contentVersion: plan.contentVersion) {
            lock.unlock()
            throw imageServiceError.invalidated(photoId: plan.photoId, relativeName: plan.relativeName)
        }
        let granted = ledger.reserve(lease, limit: budget.visibleBytes)
        lock.unlock()
        guard granted else { return nil }
        return displayImage(pixels: entry.pixels, source: entry.actualSource, notice: entry.notice) { [ledger] in
            ledger.release(lease.id)
        }
    }

    private func produce(plan: imagePlan, bucket: Int) async throws -> cachedEntry {
        try taskBoundary.check()
        let entry: cachedEntry
        if let sample = plan.sample {
            entry = try await produceSample(sample: sample, plan: plan, bucket: bucket)
        } else if let file = plan.file {
            entry = try await produceFile(file: file, plan: plan, bucket: bucket)
        } else {
            throw imageServiceError.invalidRequest("照片没有可读取的图像来源")
        }
        try taskBoundary.check()
        return entry
    }

    private func produceFile(file: sourceFile, plan: imagePlan, bucket: Int) async throws -> cachedEntry {
        let handle: verifiedFile
        do {
            handle = try verifiedFile.open(file, root: plan.root)
        } catch let error as verifiedFileError {
            throw classify(error, plan: plan)
        }
        defer { handle.close() }
        do {
            if file.kind == .raw {
                return try await produceRaw(handle: handle, file: file, plan: plan, bucket: bucket)
            }
            return try await producePrimary(handle: handle, file: file, plan: plan, bucket: bucket)
        } catch let failure as imageServiceError {
            try verifyRead(handle, plan: plan)
            throw failure
        }
    }

    private func verifyRead(_ handle: verifiedFile, plan: imagePlan) throws {
        do { try handle.revalidate(root: plan.root) }
        catch let error as verifiedFileError { throw classify(error, plan: plan) }
    }

    private func producePrimary(handle: verifiedFile, file: sourceFile, plan: imagePlan,
                                bucket: Int) async throws -> cachedEntry {
        guard let probe = probeSource(handle: handle) else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: file.relativeName,
                                                reason: "无法识别图像内容")
        }
        let output = outputSize(effective: probe.geometry.effective, target: bucket)
        let quota = try makeQuota(plan: plan, output: output, embedded: 0, rawIntermediate: 0)
        let rendered = try await decodeWithLease(plan: plan, handle: handle, kind: .decode, quota: quota,
                                                 index: probe.index, geometry: probe.geometry,
                                                 output: output, bucket: bucket, frame: nil,
                                                 closesHandle: true)
        let record = makeRecord(plan: plan, bucket: bucket, path: .primaryImage, source: .jpeg,
                                container: nil, segment: nil, geometry: probe.geometry, rendered: rendered,
                                notice: nil, rawFullDecode: false, upgradeNote: nil)
        return cachedEntry(pixels: rendered.pixels, actualSource: .jpeg, notice: nil,
                           delivered: pixelSize(width: rendered.width, height: rendered.height),
                           maxLongEdge: probe.geometry.effective.longEdge, bytes: rendered.bytes, record: record)
    }

    private func produceSample(sample: sampleFrame, plan: imagePlan, bucket: Int) async throws -> cachedEntry {
        let handle: verifiedFile
        do {
            handle = try verifiedFile.open(sample.url, relativeName: plan.relativeName)
        } catch {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "示例资源无法读取")
        }
        defer { handle.close() }
        guard let probe = probeSource(handle: handle) else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "示例资源无法识别")
        }
        let output = outputSize(effective: probe.geometry.effective, target: bucket)
        let quota = try makeQuota(plan: plan, output: output, embedded: 0, rawIntermediate: 0)
        let frame = sampleFrameTransform.forFrame(sample.frame)
        let rendered = try await decodeWithLease(plan: plan, handle: handle, kind: .decode, quota: quota,
                                                 index: probe.index, geometry: probe.geometry,
                                                 output: output, bucket: bucket, frame: frame,
                                                 closesHandle: true)
        let record = makeRecord(plan: plan, bucket: bucket, path: .sample, source: .jpeg,
                                container: nil, segment: nil, geometry: probe.geometry, rendered: rendered,
                                notice: nil, rawFullDecode: false, upgradeNote: nil)
        return cachedEntry(pixels: rendered.pixels, actualSource: .jpeg, notice: nil,
                           delivered: pixelSize(width: rendered.width, height: rendered.height),
                           maxLongEdge: probe.geometry.effective.longEdge, bytes: rendered.bytes, record: record)
    }

    private func produceRaw(handle: verifiedFile, file: sourceFile, plan: imagePlan,
                            bucket: Int) async throws -> cachedEntry {
        let rawProbe = probeSource(handle: handle)
        let segment = try locateSegment(handle: handle, plan: plan)
        let rawLongEdge = rawProbe?.geometry.effective.longEdge ?? 0
        let previewEntry = try await decodePreviewWithLease(plan: plan, handle: handle, segment: segment,
                                                            rawLongEdge: rawLongEdge, bucket: bucket)
        let maxLongEdge = max(rawLongEdge, previewEntry?.maxLongEdge ?? 0)
        let wanted = min(bucket, maxLongEdge)

        var upgradeNote: String?
        if (previewEntry?.delivered.longEdge ?? 0) < wanted, let rawProbe, rawLongEdge > 0 {
            let output = outputSize(effective: rawProbe.geometry.effective, target: bucket)
            let rawIntermediate = try rawIntermediateBytes(plan: plan, geometry: rawProbe.geometry)
            let quota = try makeQuota(plan: plan, output: output, embedded: previewEntry?.bytes ?? 0, rawIntermediate: rawIntermediate)
            guard affordable(kind: .rawDecode, bytes: quota.reserved) else {
                upgradeNote = "RAW 全解码额度不足，保留内嵌预览"
                guard let entry = previewEntry else {
                    throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: file.relativeName,
                                                        reason: "无法读取 RAW 预览")
                }
                return entry.with(notice: entry.delivered.longEdge < wanted ? "仅能显示低分辨率预览" : nil,
                                  upgradeNote: upgradeNote)
            }
            do {
                let rendered = try await decodeWithLease(plan: plan, handle: handle, kind: .rawDecode, quota: quota,
                                                         index: rawProbe.index, geometry: rawProbe.geometry,
                                                         output: output, bucket: bucket, frame: nil,
                                                         closesHandle: true)
                countRawFullDecode()
                let longEdge = max(rendered.width, rendered.height)
                let notice = longEdge < wanted ? "仅能显示低分辨率预览" : nil
                let record = makeRecord(plan: plan, bucket: bucket, path: .systemRawDecode, source: .rawDecode,
                                        container: segment?.container, segment: segment,
                                        geometry: rawProbe.geometry, rendered: rendered, notice: notice,
                                        rawFullDecode: true, upgradeNote: nil)
                return cachedEntry(pixels: rendered.pixels, actualSource: .rawDecode, notice: notice,
                                   delivered: pixelSize(width: rendered.width, height: rendered.height),
                                   maxLongEdge: maxLongEdge, bytes: rendered.bytes, record: record)
            } catch let failure as libraryFailure {
                throw failure
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try verifyRead(handle, plan: plan)
                upgradeNote = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            }
        }

        guard let entry = previewEntry else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: file.relativeName,
                                                reason: "无法读取 RAW 预览")
        }
        if entry.delivered.longEdge < wanted {
            return entry.with(notice: "仅能显示低分辨率预览", upgradeNote: upgradeNote)
        }
        return entry
    }

    private func countRawFullDecode() {
        lock.lock()
        rawFullDecodes += 1
        lock.unlock()
    }

    private func locateSegment(handle: verifiedFile, plan: imagePlan) throws -> rawPreviewSegment? {
        do {
            return try rawPreviewReader.locate(in: handle)
        } catch let error as verifiedFileError {
            throw classify(error, plan: plan)
        }
    }

    private func outputSize(effective: pixelSize, target: Int) -> pixelSize {
        let longEdge = effective.longEdge
        guard longEdge > target, longEdge > 0 else { return effective }
        let scale = Double(target) / Double(longEdge)
        let width = min(target, max(1, Int((Double(effective.width) * scale).rounded())))
        let height = min(target, max(1, Int((Double(effective.height) * scale).rounded())))
        return pixelSize(width: width, height: height)
    }

    private func makeQuota(plan: imagePlan, output: pixelSize, embedded: UInt64,
                           rawIntermediate: UInt64) throws -> decodeQuota {
        guard output.width > 0, output.height > 0, output.width <= 1_000_000, output.height <= 1_000_000 else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "图像尺寸异常")
        }
        let (rowProduct, rowOverflow) = output.width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "图像行字节溢出")
        }
        let rowBytes = (rowProduct + 15) & ~15
        let (total, totalOverflow) = rowBytes.multipliedReportingOverflow(by: output.height)
        guard !totalOverflow else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "图像字节溢出")
        }
        let outputBytes = UInt64(total)
        let (triple, tripleOverflow) = outputBytes.multipliedReportingOverflow(by: 3)
        guard !tripleOverflow else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "图像字节溢出")
        }
        let (withEmbedded, embeddedOverflow) = triple.addingReportingOverflow(embedded)
        guard !embeddedOverflow else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "图像字节溢出")
        }
        let (reserved, reservedOverflow) = withEmbedded.addingReportingOverflow(rawIntermediate)
        guard !reservedOverflow else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "图像字节溢出")
        }
        return decodeQuota(rowBytes: rowBytes, outputBytes: outputBytes, reserved: reserved)
    }

    private func rawIntermediateBytes(plan: imagePlan, geometry: sourceGeometry) throws -> UInt64 {
        let (pixels, overflow) = geometry.width.multipliedReportingOverflow(by: geometry.height)
        guard !overflow else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "RAW 尺寸溢出")
        }
        let (bytes, bytesOverflow) = pixels.multipliedReportingOverflow(by: 8)
        guard !bytesOverflow else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "RAW 尺寸溢出")
        }
        return UInt64(bytes)
    }

    private func affordable(kind: workKind, bytes: UInt64) -> Bool {
        let budget = resourceCoordinator.shared.currentBudget
        guard budget.decodeSlots > 0, bytes <= budget.decodeBytes else { return false }
        if kind == .rawDecode, budget.rawDecodeSlots <= 0 { return false }
        return true
    }

    private func decodeWithLease(plan: imagePlan, handle: verifiedFile, kind: workKind, quota: decodeQuota,
                                 index: Int, geometry: sourceGeometry, output: pixelSize, bucket: Int,
                                 frame: sampleFrameTransform?, closesHandle: Bool) async throws -> renderedImage {
        guard affordable(kind: kind, bytes: quota.reserved) else {
            throw libraryFailure(code: .resources,
                                 message: "解码额度不足：需要 \(quota.reserved) 字节，当前在途上限 "
                                     + "\(resourceCoordinator.shared.currentBudget.decodeBytes) 字节",
                                 inputChanges: [])
        }
        let requestId = UUID()
        let key = plan.key(bucket: bucket).text
        do {
            let rendered = try await resourceCoordinator.shared.withLease(
                requestId: requestId, kind: kind, key: key, bytes: quota.reserved) {
                try decodeAndRender(plan: plan, handle: handle, index: index, geometry: geometry,
                                    output: output, quota: quota, bucket: bucket, frame: frame,
                                    closesHandle: closesHandle)
            }
            try verifyQuota(plan: plan, quota: quota, rendered: rendered)
            return rendered
        } catch let error as verifiedFileError {
            throw classify(error, plan: plan)
        }
    }

    private func decodePreviewWithLease(plan: imagePlan, handle: verifiedFile, segment: rawPreviewSegment?,
                                        rawLongEdge: Int, bucket: Int) async throws -> cachedEntry? {
        guard let segment, segment.length <= resourceCoordinator.shared.currentBudget.decodeBytes else { return nil }
        // 读取 JPEG 区间之前还不知道宽高比，先按目标长边的正方形上限预留。
        var target = bucket
        while target > 0 {
            let edge = target
            let bound = try makeQuota(plan: plan, output: pixelSize(width: edge, height: edge),
                                      embedded: segment.length, rawIntermediate: 0)
            guard affordable(kind: .decode, bytes: bound.reserved) else {
                target = imageSizeLadder.lower(than: edge) ?? 0
                continue
            }
            do {
                return try await resourceCoordinator.shared.withLease(requestId: UUID(), kind: .decode,
                    key: plan.key(bucket: bucket).text, bytes: bound.reserved) {
                    guard let data = try rawPreviewReader.read(segment, from: handle),
                          let geometry = previewGeometry(of: data, containerOrientation: segment.containerOrientation) else { return nil }
                    let output = outputSize(effective: geometry.effective, target: edge)
                    let quota = try makeQuota(plan: plan, output: output, embedded: segment.length, rawIntermediate: 0)
                    let rendered = try decodePreviewAndRender(plan: plan, handle: handle, data: data, geometry: geometry,
                                                              output: output, quota: quota, bucket: edge)
                    try verifyQuota(plan: plan, quota: quota, rendered: rendered)
                    let record = makeRecord(plan: plan, bucket: bucket, path: .embeddedPreview, source: .rawPreview,
                                            container: segment.container, segment: segment, geometry: geometry,
                                            rendered: rendered, notice: nil, rawFullDecode: false, upgradeNote: nil)
                    return cachedEntry(pixels: rendered.pixels, actualSource: .rawPreview, notice: nil,
                                       delivered: output, maxLongEdge: max(rawLongEdge, geometry.effective.longEdge),
                                       bytes: rendered.bytes, record: record)
                }
            } catch let error as verifiedFileError {
                throw classify(error, plan: plan)
            } catch imageServiceError.unavailable {
                return nil
            }
        }
        return nil
    }

    private func verifyQuota(plan: imagePlan, quota: decodeQuota, rendered: renderedImage) throws {
        let (actual, overflow) = rendered.bytes.addingReportingOverflow(rendered.intermediateBytes)
        guard !overflow, actual <= quota.reserved else {
            throw libraryFailure(code: .resources,
                                 message: "解码实际占用 \(actual) 字节超过预留额度 \(quota.reserved)",
                                 inputChanges: [])
        }
    }

    private func decodeAndRender(plan: imagePlan, handle: verifiedFile, index: Int, geometry: sourceGeometry,
                                 output: pixelSize, quota: decodeQuota, bucket: Int,
                                 frame: sampleFrameTransform?, closesHandle: Bool) throws -> renderedImage {
        guard let source = handle.imageSource() else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "无法建立图像源")
        }
        let count = CGImageSourceGetCount(source)
        guard index >= 0, index < count else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "图像主图索引无效")
        }
        var transformed = true
        var intermediate = thumbnailImage(source: source, index: index, maxPixel: bucket)
        if intermediate == nil {
            intermediate = fullImage(source: source, index: index)
            transformed = false
        }
        guard let image = intermediate else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "图像内容无法解码")
        }
        let orientation = transformed && !needsManualOrientation(image, geometry: geometry) ? 1 : geometry.orientation
        let rendered = try render(plan: plan, intermediate: image, orientation: orientation, output: output,
                                  quota: quota, frame: frame)
        try handle.revalidate(root: plan.root)
        if closesHandle { handle.close() }
        return rendered
    }

    private func decodePreviewAndRender(plan: imagePlan, handle: verifiedFile, data: Data,
                                        geometry: sourceGeometry, output: pixelSize, quota: decodeQuota,
                                        bucket: Int) throws -> renderedImage {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "内嵌预览无法建立图像源")
        }
        guard let type = CGImageSourceGetType(source) as String?, type == UTType.jpeg.identifier else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "内嵌预览不是 JPEG")
        }
        let count = CGImageSourceGetCount(source)
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard count > 0, index >= 0, index < count else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "内嵌预览主图索引无效")
        }
        var transformed = true
        var intermediate = thumbnailImage(source: source, index: index, maxPixel: bucket)
        if intermediate == nil {
            intermediate = fullImage(source: source, index: index)
            transformed = false
        }
        guard let image = intermediate else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "内嵌预览无法解码")
        }
        let orientation = transformed && !needsManualOrientation(image, geometry: geometry) ? 1 : geometry.orientation
        let rendered = try render(plan: plan, intermediate: image, orientation: orientation, output: output,
                                  quota: quota, frame: nil)
        try handle.revalidate(root: plan.root)
        return rendered
    }

    private func thumbnailImage(source: CGImageSource, index: Int, maxPixel: Int) -> CGImage? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixel),
                                        kCGImageSourceCreateThumbnailWithTransform: true]
        return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
    }

    private func fullImage(source: CGImageSource, index: Int) -> CGImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateImageAtIndex(source, index, options as CFDictionary)
    }

    private func needsManualOrientation(_ image: CGImage, geometry: sourceGeometry) -> Bool {
        guard (5...8).contains(geometry.orientation) else { return false }
        let corrected = Double(geometry.effective.width) / Double(geometry.effective.height)
        let stored = Double(geometry.width) / Double(geometry.height)
        let got = Double(image.width) / Double(image.height)
        return abs(got - stored) < abs(got - corrected)
    }

    private func render(plan: imagePlan, intermediate: CGImage, orientation: Int, output: pixelSize,
                        quota: decodeQuota, frame: sampleFrameTransform?) throws -> renderedImage {
        let box = pixelBufferBox(byteCount: Int(quota.outputBytes))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue).union(.byteOrder32Big)
        do {
            guard let context = CGContext(data: box.pointer, width: output.width, height: output.height,
                                          bitsPerComponent: 8, bytesPerRow: quota.rowBytes, space: colorSpace,
                                          bitmapInfo: bitmapInfo) else {
                throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                    reason: "无法建立输出位图")
            }
            context.interpolationQuality = .high
            var destination = CGRect(x: 0, y: 0, width: output.width, height: output.height)
            if let frame, !frame.isIdentity {
                let width = Double(output.width)
                let height = Double(output.height)
                let rectWidth = frame.scale * width
                let rectHeight = frame.scale * height
                let cssX = (1 - frame.scale) * width / 2 + frame.translateX * rectWidth
                let cssY = (1 - frame.scale) * height / 2 + frame.translateY * rectHeight
                destination = CGRect(x: cssX, y: height - cssY - rectHeight, width: rectWidth, height: rectHeight)
            }
            context.saveGState()
            context.concatenate(orientationTransform(orientation, sourceWidth: intermediate.width,
                                                     sourceHeight: intermediate.height, destination: destination))
            context.draw(intermediate, in: CGRect(x: 0, y: 0, width: intermediate.width, height: intermediate.height))
            context.restoreGState()
        }
        if let frame, frame.hasFilter {
            applyFilter(frame, pointer: box.pointer, rowBytes: quota.rowBytes, width: output.width, height: output.height)
        }
        let info = Unmanaged.passRetained(box).toOpaque()
        guard let provider = CGDataProvider(dataInfo: info, data: box.pointer, size: Int(quota.outputBytes),
                                            releaseData: { info, _, _ in
            guard let info else { return }
            Unmanaged<pixelBufferBox>.fromOpaque(info).release()
        }) else {
            Unmanaged<pixelBufferBox>.fromOpaque(info).release()
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "无法建立输出数据提供者")
        }
        guard let image = CGImage(width: output.width, height: output.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: quota.rowBytes, space: colorSpace, bitmapInfo: bitmapInfo,
                                  provider: provider, decode: nil, shouldInterpolate: true,
                                  intent: .defaultIntent) else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "无法建立输出图像")
        }
        var intermediateBytes = intermediate.bytesPerRow * intermediate.height
        if intermediateBytes <= 0 {
            intermediateBytes = intermediate.width * max(1, intermediate.bitsPerPixel / 8) * intermediate.height
        }
        return renderedImage(pixels: image, width: output.width, height: output.height,
                             bytes: quota.outputBytes, intermediateBytes: UInt64(max(0, intermediateBytes)))
    }

    private func orientationTransform(_ orientation: Int, sourceWidth: Int, sourceHeight: Int,
                                      destination: CGRect) -> CGAffineTransform {
        let w = Double(sourceWidth)
        let h = Double(sourceHeight)
        let dx = destination.minX
        let dy = destination.minY
        let dw = destination.width
        let dh = destination.height
        switch orientation {
        case 2: return CGAffineTransform(a: -dw / w, b: 0, c: 0, d: dh / h, tx: dx + dw, ty: dy)
        case 3: return CGAffineTransform(a: -dw / w, b: 0, c: 0, d: -dh / h, tx: dx + dw, ty: dy + dh)
        case 4: return CGAffineTransform(a: dw / w, b: 0, c: 0, d: -dh / h, tx: dx, ty: dy + dh)
        case 5: return CGAffineTransform(a: 0, b: -dh / w, c: -dw / h, d: 0, tx: dx + dw, ty: dy + dh)
        case 6: return CGAffineTransform(a: 0, b: -dh / w, c: dw / h, d: 0, tx: dx, ty: dy + dh)
        case 7: return CGAffineTransform(a: 0, b: dh / w, c: dw / h, d: 0, tx: dx, ty: dy)
        case 8: return CGAffineTransform(a: 0, b: dh / w, c: -dw / h, d: 0, tx: dx + dw, ty: dy)
        default: return CGAffineTransform(a: dw / w, b: 0, c: 0, d: dh / h, tx: dx, ty: dy)
        }
    }

    private func applyFilter(_ frame: sampleFrameTransform, pointer: UnsafeMutableRawPointer, rowBytes: Int,
                             width: Int, height: Int) {
        let brightness = frame.brightness
        let saturation = frame.saturation
        let contrast = frame.contrast
        let sr = 0.213 + 0.787 * saturation
        let sg = 0.715 - 0.715 * saturation
        let sb = 0.072 - 0.072 * saturation
        let tr = 0.213 - 0.213 * saturation
        let tg = 0.715 + 0.285 * saturation
        let tb = 0.072 - 0.072 * saturation
        let ur = 0.213 - 0.213 * saturation
        let ug = 0.715 - 0.715 * saturation
        let ub = 0.072 + 0.928 * saturation
        let bytes = pointer.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            let row = bytes.advanced(by: y * rowBytes)
            for x in 0..<width {
                let pixel = row.advanced(by: x * 4)
                let r = Double(pixel[0]) / 255 * brightness
                let g = Double(pixel[1]) / 255 * brightness
                let b = Double(pixel[2]) / 255 * brightness
                let nr = (sr * r + sg * g + sb * b - 0.5) * contrast + 0.5
                let ng = (tr * r + tg * g + tb * b - 0.5) * contrast + 0.5
                let nb = (ur * r + ug * g + ub * b - 0.5) * contrast + 0.5
                pixel[0] = UInt8(clamping: Int((nr * 255).rounded()))
                pixel[1] = UInt8(clamping: Int((ng * 255).rounded()))
                pixel[2] = UInt8(clamping: Int((nb * 255).rounded()))
            }
        }
    }

    private func probeSource(handle: verifiedFile) -> sourceProbe? {
        guard let source = handle.imageSource() else { return nil }
        let count = CGImageSourceGetCount(source)
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard count > 0, index >= 0, index < count else { return nil }
        guard let geometry = geometry(of: source, index: index, containerOrientation: 0, allowDefault: true) else {
            return nil
        }
        return sourceProbe(index: index, geometry: geometry)
    }

    private func previewGeometry(of data: Data, containerOrientation: Int) -> sourceGeometry? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else { return nil }
        guard let type = CGImageSourceGetType(source) as String?, type == UTType.jpeg.identifier else { return nil }
        let count = CGImageSourceGetCount(source)
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard count > 0, index >= 0, index < count else { return nil }
        return geometry(of: source, index: index, containerOrientation: containerOrientation, allowDefault: false)
    }

    private func geometry(of source: CGImageSource, index: Int, containerOrientation: Int,
                          allowDefault: Bool) -> sourceGeometry? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let copied = CGImageSourceCopyPropertiesAtIndex(source, index, options as CFDictionary),
              let properties = copied as? [CFString: Any] else { return nil }
        guard let width = positiveInt(properties[kCGImagePropertyPixelWidth]),
              let height = positiveInt(properties[kCGImagePropertyPixelHeight]) else { return nil }
        let own = orientationValue(properties[kCGImagePropertyOrientation])
        let orientation: Int
        let basis: String
        if own != 0 {
            orientation = own
            basis = "图像自身的 EXIF 方向"
        } else if (1...8).contains(containerOrientation) {
            orientation = containerOrientation
            basis = "容器图像目录方向"
        } else if allowDefault {
            orientation = 1
            basis = "未标注方向，按正向处理"
        } else {
            return nil
        }
        let effective = (5...8).contains(orientation)
            ? pixelSize(width: height, height: width)
            : pixelSize(width: width, height: height)
        return sourceGeometry(index: index, width: width, height: height, orientation: orientation, basis: basis, effective: effective)
    }

    private func positiveInt(_ value: Any?) -> Int? {
        let parsed: Int
        if let number = value as? NSNumber {
            parsed = number.intValue
        } else if let text = value as? String, let number = Int(text) {
            parsed = number
        } else {
            return nil
        }
        return parsed > 0 ? parsed : nil
    }

    private func orientationValue(_ value: Any?) -> Int {
        guard let parsed = positiveInt(value) else { return 0 }
        return (1...8).contains(parsed) ? parsed : 0
    }

    private func makeRecord(plan: imagePlan, bucket: Int, path: imageReadPath, source: sourceKind,
                            container: rawContainerKind?, segment: rawPreviewSegment?, geometry: sourceGeometry,
                            rendered: renderedImage, notice: String?, rawFullDecode: Bool,
                            upgradeNote: String?) -> imageDecodeRecord {
        imageDecodeRecord(revision: plan.revision, libraryId: plan.libraryId, photoId: plan.photoId,
                          relativeName: plan.relativeName, contentVersion: plan.contentVersion,
                          role: plan.role, requestedSource: plan.requestedSource, targetLongEdge: bucket,
                          path: path, actualSource: source, container: container,
                          entryTag: segment?.entryTag ?? 0, entryType: segment?.entryType ?? 0,
                          embeddedOffset: segment?.offset ?? 0, embeddedLength: segment?.length ?? 0,
                          sourceWidth: geometry.width, sourceHeight: geometry.height,
                          orientation: geometry.orientation, orientationBasis: geometry.basis,
                          effectiveWidth: geometry.effective.width, effectiveHeight: geometry.effective.height,
                          deliveredWidth: rendered.width, deliveredHeight: rendered.height,
                          bytes: rendered.bytes, notice: notice, rawFullDecode: rawFullDecode,
                          frame: plan.sample?.frame ?? geometry.index, upgradeNote: upgradeNote)
    }

    private func classify(_ error: verifiedFileError, plan: imagePlan) -> Error {
        switch error {
        case .changed:
            guard let root = plan.root else { return error.failure() }
            let scope: inputScope = error.targets(root)
                ? .root
                : .source(photoId: plan.photoId, relativeName: plan.relativeName, contentVersion: plan.contentVersion)
            let change = inputChange(libraryId: plan.libraryId, manifestRevision: plan.revision, root: root, scope: scope)
            return libraryFailure(code: .changed, message: "输入已变化：\(error.reason)", inputChanges: [change])
        case .resources, .unreadable:
            return error.failure()
        }
    }
}
