// version: 1.0
// author: wilbur
// decription: 拍摄日期分区与按日逐张挑选的分组提供者

import Foundation

enum photoDayPartition {
    struct batch: Sendable {
        let dayKey: String
        let photos: [photoAsset]
        let timeFallbackCount: Int
    }

    static func dayKey(_ captured: captureTime) -> String {
        guard captured.source != .missing, captured.year > 0, captured.month > 0, captured.day > 0 else { return "" }
        return captured.dayKey
    }

    static func precedes(_ left: photoAsset, _ right: photoAsset) -> Bool {
        let leftTime = left.captured
        let rightTime = right.captured
        if leftTime.secondsWithinDay != rightTime.secondsWithinDay {
            return leftTime.secondsWithinDay < rightTime.secondsWithinDay
        }
        if leftTime.nanosecond != rightTime.nanosecond {
            return leftTime.nanosecond < rightTime.nanosecond
        }
        return left.id.utf8.lexicographicallyPrecedes(right.id.utf8)
    }

    static func batches(_ photos: [photoAsset]) throws -> [batch] {
        var seen = Set<String>()
        for photo in photos {
            guard !photo.id.isEmpty else {
                throw libraryFailure(code: .invalid, message: "清单存在空的照片 ID", inputChanges: [])
            }
            guard seen.insert(photo.id).inserted else {
                throw libraryFailure(code: .invalid, message: "清单存在重复的照片 ID：\(photo.id)", inputChanges: [])
            }
        }
        var dated: [String: [photoAsset]] = [:]
        var undated: [photoAsset] = []
        for photo in photos {
            let key = dayKey(photo.captured)
            if key.isEmpty {
                undated.append(photo)
            } else {
                dated[key, default: []].append(photo)
            }
        }
        var result: [batch] = []
        for key in dated.keys.sorted(by: { $1.utf8.lexicographicallyPrecedes($0.utf8) }) {
            result.append(makeBatch(dayKey: key, photos: dated[key] ?? []))
        }
        if !undated.isEmpty {
            result.append(makeBatch(dayKey: "", photos: undated))
        }
        return result
    }

    private static func makeBatch(dayKey: String, photos: [photoAsset]) -> batch {
        let ordered = dayKey.isEmpty
            ? photos.sorted { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) }
            : photos.sorted(by: precedes)
        let fallback = ordered.reduce(0) { $0 + ($1.captured.source == .fileModified ? 1 : 0) }
        return batch(dayKey: dayKey, photos: ordered, timeFallbackCount: fallback)
    }
}

struct dateOnlyGroupingProvider: groupingProvider {
    func analyze(request: groupingRequest,
                 onProgress: @escaping @Sendable (groupingProgress) -> Void) async throws -> groupingSnapshot {
        guard !request.photos.isEmpty else {
            throw libraryFailure(code: .invalid, message: "分组请求没有照片", inputChanges: [])
        }
        let batches = try photoDayPartition.batches(request.photos)
        var sequence: UInt64 = 0
        var days: [dayGrouping] = []
        var photosDone = 0
        func report() {
            sequence += 1
            onProgress(groupingProgress(requestId: request.requestId, libraryId: request.libraryId,
                                        manifestRevision: request.manifestRevision, stage: .analysis,
                                        sequence: sequence, daysTotal: UInt64(batches.count),
                                        daysDone: UInt64(days.count), photosTotal: UInt64(request.photos.count),
                                        photosDone: UInt64(photosDone), pairsTotal: 0, pairsDone: 0))
        }
        report()
        for batch in batches {
            try Task.checkCancellation()
            let orderedIds = batch.photos.map(\.id)
            let normal = reviewGroup(
                groupId: stableGroupId(kind: .normal, libraryId: request.libraryId, dayKey: batch.dayKey,
                                       memberIds: orderedIds),
                kind: .normal, memberIds: orderedIds, minPairScore: nil, minPairFirst: nil, minPairSecond: nil)
            days.append(dayGrouping(dayKey: batch.dayKey, orderedIds: orderedIds, normalGroup: normal,
                                    similarGroups: [], timeFallbackCount: batch.timeFallbackCount,
                                    failures: [], photoSummaries: nil, pairSummary: nil))
            photosDone += batch.photos.count
            report()
        }
        return groupingSnapshot(requestId: request.requestId, libraryId: request.libraryId,
                                manifestRevision: request.manifestRevision, source: .dateOnly, days: days,
                                algorithmVersion: nil, featureFingerprint: nil, evidenceFingerprint: nil,
                                configFingerprint: nil)
    }
}
