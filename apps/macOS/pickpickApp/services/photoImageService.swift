// version: 1.2
// author: wilbur
// decription: 原图 JPG/RAW 解码、导航小图并发闸门、缓存、可见图租约与失效

import CoreGraphics
import CoreImage
import Darwin
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

struct imageBudget: Equatable, Sendable {
    var thumbnailCacheBytes: UInt64 = 64 << 20
    var mainCacheBytes: UInt64 = 1 << 30
    // 双图原图约 183.1 MiB，切换页面时允许旧画布缓冲短暂重叠，保留缩略图与重试余量。
    var visibleBytes: UInt64 = 1 << 30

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
    let cacheHits: UInt64
    let peakProcessFootprintBytes: UInt64
    let peakMetalAllocatedBytes: UInt64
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
            return "\(name)：完整原图超过可用显示额度或额度正被其他预览占用，请关闭其他预览后重试"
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
    let cacheHit: Bool
    let decodePolicy: String
    let colorPolicy: String
    let outputBitsPerComponent: Int
    let rawDraftMode: Bool?
    let rawScaleFactor: Double?
    let rawNativeWidth: Int?
    let rawNativeHeight: Int?
    let rawDecoderVersion: String?
    let reservedBytes: UInt64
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

private struct rawSourceProbe: Sendable {
    let geometry: sourceGeometry
    let identifier: String?
}

private struct decodeQuota: Sendable {
    let rowBytes: Int
    let outputBytes: UInt64
    let inputBytes: UInt64
    let mainBytes: UInt64
    let rawWorkspaceBytes: UInt64
    let rawColorBytes: UInt64
    let gpuTempBytes: UInt64
    let reserved: UInt64
}

private struct imageCacheKey: Hashable, Sendable {
    let revision: UUID
    let photoId: String
    let relativeName: String
    let contentVersion: UInt64
    let kind: fileKind
    let decodeMode: displayDecodeMode
    let colorPolicy: String
    let bucket: Int
    let frame: Int

    var text: String {
        "\(revision.uuidString)|\(photoId)|\(relativeName)|\(contentVersion)|\(kind.rawValue)|"
            + "\(decodeMode.rawValue)|\(colorPolicy)|\(bucket)|\(frame)"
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
                          rawFullDecode: rawFullDecode, frame: frame, upgradeNote: upgradeNote,
                          cacheHit: cacheHit, decodePolicy: decodePolicy, colorPolicy: colorPolicy,
                          outputBitsPerComponent: outputBitsPerComponent, rawDraftMode: rawDraftMode,
                          rawScaleFactor: rawScaleFactor, rawNativeWidth: rawNativeWidth,
                          rawNativeHeight: rawNativeHeight, rawDecoderVersion: rawDecoderVersion,
                          reservedBytes: reservedBytes)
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
                          rawFullDecode: rawFullDecode, frame: frame, upgradeNote: newNote,
                          cacheHit: cacheHit, decodePolicy: decodePolicy, colorPolicy: colorPolicy,
                          outputBitsPerComponent: outputBitsPerComponent, rawDraftMode: rawDraftMode,
                          rawScaleFactor: rawScaleFactor, rawNativeWidth: rawNativeWidth,
                          rawNativeHeight: rawNativeHeight, rawDecoderVersion: rawDecoderVersion,
                          reservedBytes: reservedBytes)
    }

    func with(cacheHit newValue: Bool) -> imageDecodeRecord {
        imageDecodeRecord(revision: revision, libraryId: libraryId, photoId: photoId, relativeName: relativeName,
                          contentVersion: contentVersion, role: role, requestedSource: requestedSource,
                          targetLongEdge: targetLongEdge, path: path, actualSource: actualSource,
                          container: container, entryTag: entryTag, entryType: entryType,
                          embeddedOffset: embeddedOffset, embeddedLength: embeddedLength,
                          sourceWidth: sourceWidth, sourceHeight: sourceHeight, orientation: orientation,
                          orientationBasis: orientationBasis, effectiveWidth: effectiveWidth,
                          effectiveHeight: effectiveHeight, deliveredWidth: deliveredWidth,
                          deliveredHeight: deliveredHeight, bytes: bytes, notice: notice,
                          rawFullDecode: rawFullDecode, frame: frame, upgradeNote: upgradeNote,
                          cacheHit: newValue, decodePolicy: decodePolicy, colorPolicy: colorPolicy,
                          outputBitsPerComponent: outputBitsPerComponent, rawDraftMode: rawDraftMode,
                          rawScaleFactor: rawScaleFactor, rawNativeWidth: rawNativeWidth,
                          rawNativeHeight: rawNativeHeight, rawDecoderVersion: rawDecoderVersion,
                          reservedBytes: reservedBytes)
    }
}

private struct imagePlan: Sendable {
    let revision: UUID
    let libraryId: String
    let photoId: String
    let role: displayRole
    let requestedSource: displaySource
    let source: displaySource
    let decodeMode: displayDecodeMode
    let requestedLongEdge: Int
    let root: rootIdentity?
    let file: sourceFile?
    let sample: sampleFrame?
    let frame: Int
    let activityToken: UUID

    var relativeName: String { file?.relativeName ?? sample?.url.lastPathComponent ?? "" }
    var contentVersion: UInt64 { file?.contentVersion ?? 0 }
    var kind: fileKind { file?.kind ?? .jpeg }
    var isOriginal: Bool { decodeMode.isOriginal }
    var slotKey: displaySlotKey {
        displaySlotKey(revision: revision, photoId: photoId, role: role, source: source)
    }

    func key(bucket: Int) -> imageCacheKey {
        imageCacheKey(revision: revision, photoId: photoId, relativeName: relativeName,
                      contentVersion: contentVersion, kind: kind, decodeMode: decodeMode,
                      colorPolicy: displayColorPolicy.sRGB8RGBA.rawValue,
                      bucket: isOriginal ? 0 : bucket, frame: frame)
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
    let rawDecoderVersion: String?
}

private struct resolvedImage: Sendable {
    let entry: cachedEntry
    let record: imageDecodeRecord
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

private func currentProcessFootprintBytes() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { valuePointer in
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), valuePointer, &count)
        }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : 0
}

private final class decodeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var available: Int
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) {
        available = max(1, limit)
    }

    func acquire() async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(returning: false)
                    return
                }
                if available > 0 {
                    available -= 1
                    lock.unlock()
                    continuation.resume(returning: true)
                } else {
                    waiters.append((id, continuation))
                    lock.unlock()
                }
            }
        } onCancel: {
            cancel(id)
        }
    }

    private func cancel(_ id: UUID) {
        lock.lock()
        guard let index = waiters.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return
        }
        let waiter = waiters.remove(at: index)
        lock.unlock()
        waiter.continuation.resume(returning: false)
    }

    func release() {
        lock.lock()
        if !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            lock.unlock()
            waiter.continuation.resume(returning: true)
        } else {
            available += 1
            lock.unlock()
        }
    }
}

final class photoImageService: @unchecked Sendable {
    static let shared = photoImageService()

    private let lock = NSLock()
    private let ledger = visibleLedger()
    private let thumbnailGate = decodeGate(limit: 8)
    private let rawContext: CIContext
    private let metalDevice: MTLDevice?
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

    private struct readHold {
        let photoIds: Set<String>
        var waiting: CheckedContinuation<Void, Never>?
    }

    private var activeReads: [UUID: [String: Int]] = [:]
    private var readHolds: [UUID: readHold] = [:]

    private var records: [imageDecodeRecord] = []
    private var coalescedRequests: UInt64 = 0
    private var cancelledJobs: UInt64 = 0
    private var evictedEntries: UInt64 = 0
    private var rawFullDecodes: UInt64 = 0
    private var cacheHits: UInt64 = 0
    private var peakProcessFootprintBytes: UInt64 = 0
    private var peakMetalAllocatedBytes: UInt64 = 0

    private init() {
        metalDevice = MTLCreateSystemDefaultDevice()
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let options: [CIContextOption: Any] = [
            .workingColorSpace: colorSpace,
            .outputColorSpace: colorSpace,
            .workingFormat: CIFormat.RGBA8.rawValue,
            .cacheIntermediates: false,
            .useSoftwareRenderer: false,
            .name: "pickpick.raw.develop"
        ]
        rawContext = CIContext(options: options)
        peakProcessFootprintBytes = currentProcessFootprintBytes()
        peakMetalAllocatedBytes = UInt64(max(0, metalDevice?.currentAllocatedSize ?? 0))
    }

    func pauseReads(revision: UUID, photoIds: Set<String>) async throws {
        let tasks: [Task<Void, Never>] = try lock.withLock {
            guard readHolds[revision] == nil else { throw imageServiceError.invalidRequest("正在处理此图库的文件操作") }
            readHolds[revision] = readHold(photoIds: photoIds)
            return inFlight.values.compactMap { job in
                job.key.revision == revision && photoIds.contains(job.key.photoId) ? job.task : nil
            }
        }
        for task in tasks { task.cancel() }
        await withCheckedContinuation { continuation in
            let waiting = lock.withLock {
                guard !readsFinishedLocked(revision) else { return false }
                readHolds[revision]?.waiting = continuation
                return true
            }
            if !waiting { continuation.resume() }
        }
    }

    func resumeReads(revision: UUID) {
        let waiting = lock.withLock { readHolds.removeValue(forKey: revision)?.waiting }
        waiting?.resume()
    }

    private func readsFinishedLocked(_ revision: UUID) -> Bool {
        guard let hold = readHolds[revision], let counts = activeReads[revision] else { return true }
        return hold.photoIds.isDisjoint(with: counts.keys)
    }

    private func beginRead(revision: UUID, photoId: String) throws {
        try lock.withLock {
            guard readHolds[revision]?.photoIds.contains(photoId) != true else { throw CancellationError() }
            activeReads[revision, default: [:]][photoId, default: 0] += 1
        }
    }

    private func endRead(revision: UUID, photoId: String) {
        let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
            activeReads[revision]?[photoId]? -= 1
            if activeReads[revision]?[photoId] == 0 { activeReads[revision]?[photoId] = nil }
            if activeReads[revision]?.isEmpty == true { activeReads[revision] = nil }
            guard let pending = readHolds[revision]?.waiting, readsFinishedLocked(revision) else { return nil }
            readHolds[revision]?.waiting = nil
            return pending
        }
        waiting?.resume()
    }

    func image(for request: displayRequest, photo: photoAsset, library: acceptedLibrary) async throws -> displayImage {
        try beginRead(revision: request.revision, photoId: request.photoId)
        defer { endRead(revision: request.revision, photoId: request.photoId) }
        let plan = try makePlan(request: request, photo: photo, library: library)
        return try await deliver(plan: plan)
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
                          evictedEntries: evictedEntries, rawFullDecodes: rawFullDecodes,
                          cacheHits: cacheHits, peakProcessFootprintBytes: peakProcessFootprintBytes,
                          peakMetalAllocatedBytes: peakMetalAllocatedBytes)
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
        if request.role == .thumbnail, request.longEdge <= 0 {
            throw imageServiceError.invalidRequest("缩略图目标长边必须为正")
        }
        if let sample = photo.sample {
            let mode: displayDecodeMode = request.role == .thumbnail ? .imageIOThumbnail : .imageIOPrimary
            return imagePlan(revision: request.revision, libraryId: library.manifest.libraryId, photoId: photo.id,
                             role: request.role, requestedSource: request.source, source: .jpeg,
                             decodeMode: mode, requestedLongEdge: request.longEdge, root: nil, file: nil,
                             sample: sample, frame: sample.frame, activityToken: UUID())
        }
        guard !photo.files.isEmpty else {
            throw imageServiceError.invalidRequest("照片没有可读取的源文件")
        }
        let selected: sourceFile
        let source: displaySource
        if request.role == .thumbnail {
            // 导航小图优先从独立的 JPG 主图生成，只有 RAW 时从原始数据显影后缩放。
            if let preferred = photo.files.first(where: { $0.kind == .jpeg })
                ?? photo.files.first(where: { $0.kind != .raw }) {
                selected = preferred
                source = .jpeg
            } else if let raw = photo.files.first(where: { $0.kind == .raw }) {
                selected = raw
                source = .raw
            } else {
                throw imageServiceError.invalidRequest("照片没有可读取的源文件")
            }
        } else if photo.files.count == 1 {
            let only = photo.files[0]
            selected = only
            source = only.kind == .raw ? .raw : .jpeg
        } else {
            let wanted: fileKind = request.source == .raw ? .raw : .jpeg
            guard let matched = photo.files.first(where: { $0.kind == wanted }) else {
                let reason = request.source == .raw ? "缺少 RAW 原文件，无法显影此 RAW 原图" : "缺少 JPG 原文件，无法读取原图"
                throw imageServiceError.unavailable(photoId: photo.id, relativeName: photo.displayName, reason: reason)
            }
            selected = matched
            source = request.source
        }
        let mode: displayDecodeMode
        if request.role == .thumbnail {
            mode = selected.kind == .raw ? .rawThumbnail : .imageIOThumbnail
        } else {
            mode = selected.kind == .raw ? .rawDevelop : .imageIOPrimary
        }
        return imagePlan(revision: request.revision, libraryId: library.manifest.libraryId, photoId: photo.id,
                         role: request.role, requestedSource: request.source, source: source,
                         decodeMode: mode, requestedLongEdge: request.longEdge,
                         root: library.manifest.root, file: selected, sample: nil, frame: -1,
                         activityToken: UUID())
    }

    private func deliver(plan: imagePlan) async throws -> displayImage {
        if plan.isOriginal {
            try taskBoundary.check()
            let resolved = try await resolve(plan: plan, bucket: 0)
            guard let image = try reserve(entry: resolved.entry, record: resolved.record, plan: plan) else {
                throw imageServiceError.displayBudget(photoId: plan.photoId, relativeName: plan.relativeName)
            }
            return image
        }
        let slot = visibleSlot(revision: plan.revision, photoId: plan.photoId, role: plan.role, source: plan.source)
        var bucket = imageSizeLadder.bucket(for: plan.requestedLongEdge)
        while true {
            try taskBoundary.check()
            let upgrade = ledger.upgrade(for: slot, limit: currentBudget.visibleBytes)
            let resolved = try await resolve(plan: plan, bucket: bucket)
            if let image = try reserve(entry: resolved.entry, record: resolved.record, plan: plan) { return image }
            guard let lower = imageSizeLadder.lower(than: bucket) else {
                throw imageServiceError.displayBudget(photoId: plan.photoId, relativeName: plan.relativeName)
            }
            if let current = upgrade?.current, lower <= current {
                throw imageServiceError.resolutionLimited(photoId: plan.photoId, relativeName: plan.relativeName,
                                                          currentLongEdge: current, requestedLongEdge: bucket)
            }
            bucket = lower
        }
    }

    private func verifySource(_ plan: imagePlan) throws {
        do {
            if let file = plan.file {
                let handle = try verifiedFile.open(file, root: plan.root)
                defer { handle.close() }
                try handle.revalidate(root: plan.root)
            } else if let sample = plan.sample {
                let handle = try verifiedFile.open(sample.url, relativeName: plan.relativeName)
                defer { handle.close() }
                try handle.revalidate()
            }
        } catch let error as verifiedFileError {
            let failure = classify(error, plan: plan)
            if let failure = failure as? libraryFailure { invalidate(failure.inputChanges) }
            throw failure
        }
    }

    private func resolve(plan: imagePlan, bucket: Int) async throws -> resolvedImage {
        let key = plan.key(bucket: bucket)
        if let hit = lookup(key: key, role: plan.role, bucket: bucket) {
            try verifySource(plan)
            try taskBoundary.check()
            let record = hit.record.with(cacheHit: true)
            recordCacheHit(record)
            return resolvedImage(entry: hit, record: record)
        }
        let entry = try await decode(plan: plan, key: key, bucket: bucket)
        return resolvedImage(entry: entry, record: entry.record)
    }

    private func recordCacheHit(_ record: imageDecodeRecord) {
        lock.lock()
        cacheHits += 1
        appendRecordLocked(record)
        lock.unlock()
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
        guard !isInvalidLocked(revision: key.revision, photoId: key.photoId, relativeName: key.relativeName,
                               contentVersion: key.contentVersion) else { return nil }
        if role == .thumbnail {
            guard entry.delivered.longEdge >= min(bucket, entry.maxLongEdge) else { return nil }
        } else {
            guard key.decodeMode.isOriginal,
                  entry.record.deliveredWidth == entry.record.effectiveWidth,
                  entry.record.deliveredHeight == entry.record.effectiveHeight,
                  entry.record.deliveredWidth == entry.delivered.width,
                  entry.record.deliveredHeight == entry.delivered.height else { return nil }
        }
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
                // 最后一位等待者可在显影结束前取消，后台任务要单独计入读取数。
                try beginRead(revision: plan.revision, photoId: plan.photoId)
                var holdingThumbnailGate = false
                defer {
                    if holdingThumbnailGate { thumbnailGate.release() }
                    endRead(revision: plan.revision, photoId: plan.photoId)
                }
                if plan.role == .thumbnail {
                    guard await thumbnailGate.acquire() else { throw CancellationError() }
                    holdingThumbnailGate = true
                }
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

    private func reserve(entry: cachedEntry, record: imageDecodeRecord, plan: imagePlan) throws -> displayImage? {
        let slot = visibleSlot(revision: plan.revision, photoId: plan.photoId, role: plan.role, source: plan.source)
        let sourceSize = pixelSize(width: record.effectiveWidth, height: record.effectiveHeight)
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
        return displayImage(pixels: entry.pixels, source: entry.actualSource, notice: entry.notice,
                            relativeName: record.relativeName, decodePath: record.path,
                            nativeWidth: record.effectiveWidth, nativeHeight: record.effectiveHeight,
                            deliveredWidth: record.deliveredWidth, deliveredHeight: record.deliveredHeight,
                            cacheHit: record.cacheHit) { [ledger] in
            ledger.release(lease.id)
        }
    }

    private func produce(plan: imagePlan, bucket: Int) async throws -> cachedEntry {
        try taskBoundary.check()
        captureMemoryPeaks()
        let entry: cachedEntry
        if let sample = plan.sample {
            entry = try await produceSample(sample: sample, plan: plan, bucket: bucket)
        } else if let file = plan.file {
            entry = try await produceFile(file: file, plan: plan, bucket: bucket)
        } else {
            throw imageServiceError.invalidRequest("照片没有可读取的图像来源")
        }
        try taskBoundary.check()
        captureMemoryPeaks()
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
            if plan.decodeMode.isRaw {
                return try await produceRaw(handle: handle, file: file, plan: plan, bucket: bucket)
            }
            return try await produceImageIO(handle: handle, file: file, inputBytes: file.version.byteSize,
                                            plan: plan, bucket: bucket, path: .primaryImage)
        } catch let failure as imageServiceError {
            try verifyRead(handle, plan: plan)
            throw failure
        } catch let failure as libraryFailure {
            throw failure
        } catch let error as verifiedFileError {
            throw classify(error, plan: plan)
        }
    }

    private func produceSample(sample: sampleFrame, plan: imagePlan, bucket: Int) async throws -> cachedEntry {
        let handle: verifiedFile
        do {
            handle = try verifiedFile.open(sample.url, relativeName: plan.relativeName)
        } catch let error as verifiedFileError {
            throw classify(error, plan: plan)
        } catch {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "示例资源无法读取")
        }
        defer { handle.close() }
        do {
            return try await produceImageIO(handle: handle, file: nil, inputBytes: handle.byteSize,
                                            plan: plan, bucket: bucket, path: .sample)
        } catch let failure as imageServiceError {
            try verifyRead(handle, plan: plan)
            throw failure
        } catch let error as verifiedFileError {
            throw classify(error, plan: plan)
        }
    }

    private func verifyRead(_ handle: verifiedFile, plan: imagePlan) throws {
        do { try handle.revalidate(root: plan.root) }
        catch let error as verifiedFileError { throw classify(error, plan: plan) }
    }

    private func probeImageIO(handle: verifiedFile, plan: imagePlan, file: sourceFile?) throws -> sourceProbe {
        guard let source = handle.imageSource() else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "无法建立图像源")
        }
        guard let type = CGImageSourceGetType(source) as String?, !type.isEmpty else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "无法识别图像类型")
        }
        if let file {
            if file.kind == .jpeg, type != UTType.jpeg.identifier, type != "public.mpo-image" {
                throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                    reason: "原文件类型为 \(type)，不是 JPEG")
            }
            if file.kind == .other, type.lowercased().contains("raw") {
                throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                    reason: "普通图像实际为 RAW 容器（\(type)）")
            }
        }
        let count = CGImageSourceGetCount(source)
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard count > 0, index >= 0, index < count else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "图像主图索引无效")
        }
        guard let geometry = geometry(of: source, index: index, containerOrientation: 0, allowDefault: true) else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "无法读取图像原始尺寸与方向")
        }
        return sourceProbe(index: index, geometry: geometry)
    }

    private func probeRaw(handle: verifiedFile, file: sourceFile, plan: imagePlan) throws -> rawSourceProbe {
        guard let source = handle.imageSource() else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "无法显影此 RAW 原图：无法建立图像源")
        }
        let type = CGImageSourceGetType(source) as String?
        let count = CGImageSourceGetCount(source)
        let index = CGImageSourceGetPrimaryImageIndex(source)
        if count > 0, index >= 0, index < count,
           let geometry = geometry(of: source, index: index, containerOrientation: 0, allowDefault: true) {
            return rawSourceProbe(geometry: geometry, identifier: type)
        }
        if file.pixelWidth > 0, file.pixelHeight > 0 {
            let orientation = (1...8).contains(file.exifOrientation) ? file.exifOrientation : 1
            let effective = (5...8).contains(orientation)
                ? pixelSize(width: file.pixelHeight, height: file.pixelWidth)
                : pixelSize(width: file.pixelWidth, height: file.pixelHeight)
            let geometry = sourceGeometry(index: 0, width: file.pixelWidth, height: file.pixelHeight,
                                          orientation: orientation, basis: "扫描记录的尺寸与方向", effective: effective)
            return rawSourceProbe(geometry: geometry, identifier: type ?? URL(fileURLWithPath: file.relativeName).pathExtension)
        }
        throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                            reason: "无法显影此 RAW 原图：无法确认原始尺寸与方向")
    }

    private func produceImageIO(handle: verifiedFile, file: sourceFile?, inputBytes: UInt64,
                                plan: imagePlan, bucket: Int, path: imageReadPath) async throws -> cachedEntry {
        let probe = try probeImageIO(handle: handle, plan: plan, file: file)
        let probeGeometry = probe.geometry
        let output = plan.isOriginal
            ? probeGeometry.effective
            : outputSize(effective: probeGeometry.effective, target: bucket)
        let quota = try makeImageIOQuota(plan: plan, inputBytes: inputBytes,
                                         geometry: probeGeometry, output: output)
        let frame = plan.sample.map { _ in sampleFrameTransform.forFrame(plan.frame) }
        let rendered = try await decodeWithLease(plan: plan, handle: handle, kind: .decode, quota: quota,
                                                 index: probe.index, geometry: probeGeometry,
                                                 output: output, bucket: bucket, frame: frame,
                                                 closesHandle: false, rawHint: nil)
        guard rendered.width == output.width, rendered.height == output.height, rendered.width > 0,
              rendered.height > 0 else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "原图输出位图尺寸异常")
        }
        let record = makeRecord(plan: plan, bucket: bucket, path: path, source: .jpeg,
                                container: nil, segment: nil, geometry: probeGeometry,
                                rendered: rendered, notice: nil, rawFullDecode: false,
                                upgradeNote: nil, quota: quota)
        return cachedEntry(pixels: rendered.pixels, actualSource: .jpeg, notice: nil,
                           delivered: pixelSize(width: rendered.width, height: rendered.height),
                           maxLongEdge: probeGeometry.effective.longEdge, bytes: rendered.bytes, record: record)
    }

    private func produceRaw(handle: verifiedFile, file: sourceFile, plan: imagePlan,
                            bucket: Int) async throws -> cachedEntry {
        let probe = try probeRaw(handle: handle, file: file, plan: plan)
        let geometry = probe.geometry
        let output = plan.isOriginal
            ? geometry.effective
            : outputSize(effective: geometry.effective, target: bucket)
        let quota = try makeRawQuota(plan: plan, inputBytes: file.version.byteSize,
                                     geometry: geometry, output: output)
        let hint = probe.identifier ?? URL(fileURLWithPath: file.relativeName).pathExtension
        let rendered = try await decodeWithLease(plan: plan, handle: handle, kind: .rawDecode, quota: quota,
                                                 index: geometry.index, geometry: geometry,
                                                 output: output, bucket: bucket, frame: nil,
                                                 closesHandle: false, rawHint: hint)
        guard rendered.width == output.width, rendered.height == output.height,
              rendered.width > 0, rendered.height > 0 else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "无法显影此 RAW 原图：输出位图尺寸异常")
        }
        countRawFullDecode()
        let record = makeRecord(plan: plan, bucket: bucket, path: .systemRawDecode, source: .rawDecode,
                                container: nil, segment: nil, geometry: geometry,
                                rendered: rendered, notice: nil, rawFullDecode: true,
                                upgradeNote: nil, quota: quota, rawDraftMode: false,
                                rawScaleFactor: 1, rawDecoderVersion: rendered.rawDecoderVersion)
        return cachedEntry(pixels: rendered.pixels, actualSource: .rawDecode, notice: nil,
                           delivered: pixelSize(width: rendered.width, height: rendered.height),
                           maxLongEdge: geometry.effective.longEdge, bytes: rendered.bytes, record: record)
    }

    private func countRawFullDecode() {
        lock.lock()
        rawFullDecodes += 1
        lock.unlock()
    }

    private func outputSize(effective: pixelSize, target: Int) -> pixelSize {
        let longEdge = effective.longEdge
        guard longEdge > target, longEdge > 0 else { return effective }
        let scale = Double(target) / Double(longEdge)
        let width = min(target, max(1, Int((Double(effective.width) * scale).rounded())))
        let height = min(target, max(1, Int((Double(effective.height) * scale).rounded())))
        return pixelSize(width: width, height: height)
    }

    private func alignedRowBytes(width: Int, alignment: Int, plan: imagePlan) throws -> Int {
        let (product, productOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !productOverflow else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "图像行字节溢出")
        }
        let (sum, sumOverflow) = product.addingReportingOverflow(alignment - 1)
        guard !sumOverflow else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "图像行字节溢出")
        }
        return sum & ~(alignment - 1)
    }

    private func checkedMultiply(_ left: UInt64, _ right: UInt64, plan: imagePlan, what: String) throws -> UInt64 {
        let (value, overflow) = left.multipliedReportingOverflow(by: right)
        guard !overflow else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "\(what)字节溢出")
        }
        return value
    }

    private func checkedAdd(_ values: [UInt64], plan: imagePlan) throws -> UInt64 {
        var total: UInt64 = 0
        for value in values {
            let (next, overflow) = total.addingReportingOverflow(value)
            guard !overflow else {
                throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                    reason: "图像字节溢出")
            }
            total = next
        }
        return total
    }

    private func validateOutput(_ output: pixelSize, plan: imagePlan) throws {
        guard output.width > 0, output.height > 0, output.width <= 1_000_000, output.height <= 1_000_000 else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "图像尺寸异常")
        }
    }

    private func makeImageIOQuota(plan: imagePlan, inputBytes: UInt64, geometry: sourceGeometry,
                                  output: pixelSize) throws -> decodeQuota {
        try validateOutput(output, plan: plan)
        let rowBytes = try alignedRowBytes(width: output.width, alignment: 16, plan: plan)
        let outputBytes = try checkedMultiply(UInt64(rowBytes), UInt64(output.height), plan: plan, what: "输出")
        guard outputBytes <= UInt64(Int.max) else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "输出缓冲过大")
        }
        let mainRowBytes = try alignedRowBytes(width: geometry.width, alignment: 64, plan: plan)
        let mainBytes = try checkedMultiply(UInt64(mainRowBytes), UInt64(geometry.height),
                                            plan: plan, what: "主图")
        let reserved = try checkedAdd([inputBytes, mainBytes, outputBytes], plan: plan)
        return decodeQuota(rowBytes: rowBytes, outputBytes: outputBytes, inputBytes: inputBytes,
                           mainBytes: mainBytes, rawWorkspaceBytes: 0, rawColorBytes: 0,
                           gpuTempBytes: 0, reserved: reserved)
    }

    private func makeRawQuota(plan: imagePlan, inputBytes: UInt64, geometry: sourceGeometry,
                              output: pixelSize) throws -> decodeQuota {
        try validateOutput(output, plan: plan)
        try validateOutput(geometry.effective, plan: plan)
        let fullRowBytes = try alignedRowBytes(width: geometry.effective.width, alignment: 16, plan: plan)
        let fullOutputBytes = try checkedMultiply(UInt64(fullRowBytes), UInt64(geometry.effective.height),
                                                  plan: plan, what: "RAW 显影输出")
        let rowBytes = try alignedRowBytes(width: output.width, alignment: 16, plan: plan)
        let outputBytes = try checkedMultiply(UInt64(rowBytes), UInt64(output.height), plan: plan, what: "RAW 输出")
        guard outputBytes <= UInt64(Int.max) else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "输出缓冲过大")
        }
        let nativePixels = try checkedMultiply(UInt64(geometry.width), UInt64(geometry.height),
                                               plan: plan, what: "RAW 原始像素")
        let workspace = try checkedMultiply(nativePixels, 8, plan: plan, what: "RAW 显影工作区")
        let colorConversion = fullOutputBytes
        // 本机 CIRAWFilter 全幅渲染实测 Metal 分配约 972 MiB，按最终像素 7 倍预留 GPU 临时资源。
        let gpuTemp = try checkedMultiply(fullOutputBytes, 7, plan: plan, what: "RAW GPU 临时资源")
        let reserved = try checkedAdd([inputBytes, workspace, colorConversion, gpuTemp, outputBytes], plan: plan)
        return decodeQuota(rowBytes: rowBytes, outputBytes: outputBytes, inputBytes: inputBytes,
                           mainBytes: 0, rawWorkspaceBytes: workspace, rawColorBytes: colorConversion,
                           gpuTempBytes: gpuTemp, reserved: reserved)
    }

    private func requireAffordable(plan: imagePlan, kind: workKind, quota: decodeQuota) throws {
        let budget = resourceCoordinator.shared.currentBudget
        let raw = kind == .rawDecode
        if budget.decodeSlots <= 0 {
            throw libraryFailure(code: .resources,
                                 message: raw ? "无法显影此 RAW 原图：解码执行位已禁用" : "原图解码执行位已禁用",
                                 inputChanges: [])
        }
        if raw, budget.rawDecodeSlots <= 0 {
            throw libraryFailure(code: .resources,
                                 message: "无法显影此 RAW 原图：RAW 显影位已禁用（rawDecodeSlots = 0）",
                                 inputChanges: [])
        }
        guard quota.reserved <= budget.decodeBytes else {
            let prefix = raw ? "无法显影此 RAW 原图：" : "\(plan.relativeName)："
            throw libraryFailure(code: .resources,
                                 message: prefix + "单次预留 \(quota.reserved) 字节超过在途上限 \(budget.decodeBytes) 字节",
                                 inputChanges: [])
        }
    }

    private func decodeWithLease(plan: imagePlan, handle: verifiedFile, kind: workKind, quota: decodeQuota,
                                 index: Int, geometry: sourceGeometry, output: pixelSize, bucket: Int,
                                 frame: sampleFrameTransform?, closesHandle: Bool,
                                 rawHint: String?) async throws -> renderedImage {
        try requireAffordable(plan: plan, kind: kind, quota: quota)
        let requestId = UUID()
        let key = plan.key(bucket: bucket).text
        let slot = plan.slotKey
        if plan.isOriginal {
            displayStatusCenter.publish(slot: slot, token: plan.activityToken,
                                        state: .queued(kind == .rawDecode ? "等待 RAW 显影位" : "等待原图解码位"))
        }
        do {
            let rendered = try await resourceCoordinator.shared.withLease(
                requestId: requestId, kind: kind, key: key, bytes: quota.reserved) {
                if plan.isOriginal {
                    displayStatusCenter.publish(slot: slot, token: plan.activityToken,
                                                state: .rendering(kind == .rawDecode ? "正在显影 RAW 原图" : "正在解码原图"))
                }
                if kind == .rawDecode {
                    return try decodeRawAndRender(plan: plan, handle: handle, geometry: geometry,
                                                  output: output, quota: quota, hint: rawHint)
                }
                return try decodeImageIOAndRender(plan: plan, handle: handle, index: index,
                                                  geometry: geometry, output: output, quota: quota, frame: frame)
            }
            try verifyQuota(plan: plan, quota: quota, rendered: rendered)
            if closesHandle { handle.close() }
            return rendered
        } catch let error as verifiedFileError {
            throw classify(error, plan: plan)
        } catch let failure as libraryFailure {
            if plan.decodeMode.isRaw, !failure.message.contains("无法显影此 RAW 原图") {
                throw libraryFailure(code: failure.code, message: "无法显影此 RAW 原图：\(failure.message)",
                                     inputChanges: failure.inputChanges)
            }
            throw failure
        }
    }

    private func verifyQuota(plan: imagePlan, quota: decodeQuota, rendered: renderedImage) throws {
        guard rendered.bytes <= quota.outputBytes, rendered.bytes > 0 else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "解码输出字节与预留不符")
        }
        let (actual, overflow) = rendered.bytes.addingReportingOverflow(rendered.intermediateBytes)
        guard !overflow, actual <= quota.reserved else {
            throw libraryFailure(code: .resources,
                                 message: "解码实际占用 \(actual) 字节超过预留额度 \(quota.reserved)",
                                 inputChanges: [])
        }
    }

    private func decodeImageIOAndRender(plan: imagePlan, handle: verifiedFile, index: Int,
                                        geometry: sourceGeometry, output: pixelSize, quota: decodeQuota,
                                        frame: sampleFrameTransform?) throws -> renderedImage {
        let original = plan.decodeMode == .imageIOPrimary
        let rendered: renderedImage = try autoreleasepool {
            guard let source = handle.imageSource() else {
                throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                    reason: "无法建立图像源")
            }
            let count = CGImageSourceGetCount(source)
            guard index >= 0, index < count else {
                throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                    reason: "图像主图索引无效")
            }
            if original {
                guard let image = fullImage(source: source, index: index) else {
                    throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                        reason: "原图主图无法解码")
                }
                let stored = image.width == geometry.width && image.height == geometry.height
                let effective = image.width == geometry.effective.width && image.height == geometry.effective.height
                guard stored || effective else {
                    throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                        reason: "主图实际尺寸 \(image.width)×\(image.height) 与属性 \(geometry.width)×\(geometry.height) 不一致")
                }
                let orientation = effective && !stored ? 1 : geometry.orientation
                return try render(plan: plan, intermediate: image, orientation: orientation, output: output,
                                  quota: quota, frame: frame)
            }
            var transformed = true
            var candidate = thumbnailImage(source: source, index: index, maxPixel: max(output.width, output.height))
            if candidate == nil {
                candidate = fullImage(source: source, index: index)
                transformed = false
            }
            guard let image = candidate else {
                throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                    reason: "图像内容无法解码")
            }
            let orientation = transformed && !needsManualOrientation(image, geometry: geometry) ? 1 : geometry.orientation
            return try render(plan: plan, intermediate: image, orientation: orientation, output: output,
                              quota: quota, frame: frame)
        }
        try handle.revalidate(root: plan.root)
        return rendered
    }

    private func decodeRawAndRender(plan: imagePlan, handle: verifiedFile, geometry: sourceGeometry,
                                    output: pixelSize, quota: decodeQuota, hint: String?) throws -> renderedImage {
        var input: Data? = try handle.readAll()
        let readCount = input?.count ?? 0
        guard UInt64(readCount) == handle.byteSize, UInt64(readCount) == quota.inputBytes else {
            input = nil
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                reason: "无法显影此 RAW 原图：读取长度 \(readCount) 与文件大小 \(handle.byteSize) 不一致")
        }
        captureMemoryPeaks()
        let rendered: renderedImage
        do {
            rendered = try autoreleasepool {
                guard let rawData = input else {
                    throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                        reason: "无法显影此 RAW 原图：读取数据已释放")
                }
                guard let filter = CIRAWFilter(imageData: rawData, identifierHint: hint) else {
                    throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                        reason: "无法显影此 RAW 原图：显影器创建失败")
                }
                filter.isDraftModeEnabled = false
                filter.scaleFactor = 1
                let orientation = CGImagePropertyOrientation(rawValue: UInt32(geometry.orientation)) ?? .up
                filter.orientation = orientation
                let native = filter.nativeSize
                guard native.width.isFinite, native.height.isFinite,
                      abs(native.width - CGFloat(geometry.width)) < 0.5,
                      abs(native.height - CGFloat(geometry.height)) < 0.5 else {
                    throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                        reason: "无法显影此 RAW 原图：显影器原始尺寸 \(Int(native.width))×\(Int(native.height)) 与文件记录 \(geometry.width)×\(geometry.height) 不一致")
                }
                guard let outputImage = filter.outputImage else {
                    throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                        reason: "无法显影此 RAW 原图：显影器未返回输出")
                }
                let extent = outputImage.extent
                guard extent.origin.x == 0, extent.origin.y == 0,
                      abs(extent.width - CGFloat(geometry.effective.width)) < 0.5,
                      abs(extent.height - CGFloat(geometry.effective.height)) < 0.5 else {
                    throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                        reason: "无法显影此 RAW 原图：输出范围 \(extent) 与方向校正后的 \(geometry.effective.width)×\(geometry.effective.height) 不一致")
                }
                let box = pixelBufferBox(byteCount: Int(quota.outputBytes))
                let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
                let drawImage: CIImage
                let drawBounds: CGRect
                if output.width == geometry.effective.width && output.height == geometry.effective.height {
                    drawImage = outputImage
                    drawBounds = extent
                } else {
                    let scaleX = CGFloat(output.width) / extent.width
                    let scaleY = CGFloat(output.height) / extent.height
                    drawImage = outputImage.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
                    drawBounds = CGRect(x: 0, y: 0, width: output.width, height: output.height)
                }
                rawContext.render(drawImage, toBitmap: box.pointer, rowBytes: quota.rowBytes,
                                  bounds: drawBounds, format: .RGBA8, colorSpace: colorSpace)
                captureMemoryPeaks()
                let pixels = try makeCGImage(plan: plan, box: box, quota: quota, width: output.width,
                                             height: output.height, colorSpace: colorSpace)
                let version = filter.decoderVersion.rawValue
                return renderedImage(pixels: pixels, width: output.width, height: output.height,
                                     bytes: quota.outputBytes, intermediateBytes: 0,
                                     rawDecoderVersion: version)
            }
        } catch {
            input = nil
            throw error
        }
        input = nil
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

    private func makeCGImage(plan: imagePlan, box: pixelBufferBox, quota: decodeQuota, width: Int, height: Int,
                             colorSpace: CGColorSpace) throws -> CGImage {
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue).union(.byteOrder32Big)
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
        guard let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: quota.rowBytes, space: colorSpace, bitmapInfo: bitmapInfo,
                                  provider: provider, decode: nil, shouldInterpolate: true,
                                  intent: .defaultIntent) else {
            throw imageServiceError.unavailable(photoId: plan.photoId, relativeName: plan.relativeName,
                                                reason: "无法建立输出图像")
        }
        return image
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
        let image = try makeCGImage(plan: plan, box: box, quota: quota, width: output.width,
                                    height: output.height, colorSpace: colorSpace)
        var intermediateBytes = intermediate.bytesPerRow * intermediate.height
        if intermediateBytes <= 0 {
            intermediateBytes = intermediate.width * max(1, intermediate.bitsPerPixel / 8) * intermediate.height
        }
        captureMemoryPeaks()
        return renderedImage(pixels: image, width: output.width, height: output.height,
                             bytes: quota.outputBytes, intermediateBytes: UInt64(max(0, intermediateBytes)),
                             rawDecoderVersion: nil)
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
        return sourceGeometry(index: index, width: width, height: height, orientation: orientation,
                              basis: basis, effective: effective)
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
                            upgradeNote: String?, quota: decodeQuota, rawDraftMode: Bool? = nil,
                            rawScaleFactor: Double? = nil, rawDecoderVersion: String? = nil) -> imageDecodeRecord {
        imageDecodeRecord(revision: plan.revision, libraryId: plan.libraryId, photoId: plan.photoId,
                          relativeName: plan.relativeName, contentVersion: plan.contentVersion,
                          role: plan.role, requestedSource: plan.requestedSource,
                          targetLongEdge: plan.isOriginal ? geometry.effective.longEdge : bucket,
                          path: path, actualSource: source, container: container,
                          entryTag: segment?.entryTag ?? 0, entryType: segment?.entryType ?? 0,
                          embeddedOffset: segment?.offset ?? 0, embeddedLength: segment?.length ?? 0,
                          sourceWidth: geometry.width, sourceHeight: geometry.height,
                          orientation: geometry.orientation, orientationBasis: geometry.basis,
                          effectiveWidth: geometry.effective.width, effectiveHeight: geometry.effective.height,
                          deliveredWidth: rendered.width, deliveredHeight: rendered.height,
                          bytes: rendered.bytes, notice: notice, rawFullDecode: rawFullDecode,
                          frame: plan.sample?.frame ?? geometry.index, upgradeNote: upgradeNote,
                          cacheHit: false, decodePolicy: plan.decodeMode.rawValue,
                          colorPolicy: displayColorPolicy.sRGB8RGBA.rawValue,
                          outputBitsPerComponent: 8, rawDraftMode: rawDraftMode,
                          rawScaleFactor: rawScaleFactor, rawNativeWidth: rawDraftMode == nil ? nil : geometry.width,
                          rawNativeHeight: rawDraftMode == nil ? nil : geometry.height,
                          rawDecoderVersion: rawDecoderVersion, reservedBytes: quota.reserved)
    }

    private func captureMemoryPeaks() {
        let footprint = currentProcessFootprintBytes()
        let metal = UInt64(max(0, metalDevice?.currentAllocatedSize ?? 0))
        lock.lock()
        peakProcessFootprintBytes = max(peakProcessFootprintBytes, footprint)
        peakMetalAllocatedBytes = max(peakMetalAllocatedBytes, metal)
        lock.unlock()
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
