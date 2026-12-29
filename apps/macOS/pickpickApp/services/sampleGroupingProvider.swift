// version: 1.0
// author: wilbur
// decription: 示例图库的预置场景分组提供者

import Foundation

struct sampleGroupingProvider: groupingProvider {
    struct presetDay: Sendable {
        let dayKey: String
        let orderedIds: [String]
        let normalIds: [String]
        let similarMembers: [[String]]
        let timeFallbackCount: Int
    }

    static func presetDays(_ photos: [photoAsset]) throws -> [presetDay] {
        var result: [presetDay] = []
        for batch in try photoDayPartition.batches(photos) {
            var orderedIds: [String] = []
            var normalIds: [String] = []
            var similarMembers: [[String]] = []
            var current: [String] = []
            var currentScene: String?
            var lastFrame = -1
            func closeRun() {
                guard !current.isEmpty else { return }
                if current.count == 1 {
                    normalIds.append(contentsOf: current)
                } else {
                    similarMembers.append(current)
                }
                current = []
                currentScene = nil
                lastFrame = -1
            }
            for photo in batch.photos {
                guard let frame = photo.sample else {
                    throw libraryFailure(code: .invalid, message: "示例照片缺少场景帧：\(photo.displayName)",
                                        inputChanges: [])
                }
                if frame.scene != currentScene {
                    closeRun()
                    currentScene = frame.scene
                } else if frame.frame <= lastFrame {
                    throw libraryFailure(code: .invalid, message: "示例场景帧号未递增：\(photo.displayName)",
                                        inputChanges: [])
                }
                lastFrame = frame.frame
                current.append(photo.id)
                orderedIds.append(photo.id)
            }
            closeRun()
            result.append(presetDay(dayKey: batch.dayKey, orderedIds: orderedIds, normalIds: normalIds,
                                    similarMembers: similarMembers, timeFallbackCount: batch.timeFallbackCount))
        }
        return result
    }

    func analyze(request: groupingRequest,
                 onProgress: @escaping @Sendable (groupingProgress) -> Void) async throws -> groupingSnapshot {
        guard !request.photos.isEmpty else {
            throw libraryFailure(code: .invalid, message: "分组请求没有照片", inputChanges: [])
        }
        let presets = try Self.presetDays(request.photos)
        var sequence: UInt64 = 0
        var days: [dayGrouping] = []
        var photosDone = 0
        func report() {
            sequence += 1
            onProgress(groupingProgress(requestId: request.requestId, libraryId: request.libraryId,
                                        manifestRevision: request.manifestRevision, stage: .analysis,
                                        sequence: sequence, daysTotal: UInt64(presets.count),
                                        daysDone: UInt64(days.count), photosTotal: UInt64(request.photos.count),
                                        photosDone: UInt64(photosDone), pairsTotal: 0, pairsDone: 0))
        }
        report()
        for preset in presets {
            try Task.checkCancellation()
            let normal = preset.normalIds.isEmpty ? nil : reviewGroup(
                groupId: stableGroupId(kind: .normal, libraryId: request.libraryId, dayKey: preset.dayKey,
                                       memberIds: preset.normalIds),
                kind: .normal, memberIds: preset.normalIds, minPairScore: nil, minPairFirst: nil,
                minPairSecond: nil)
            let similar = preset.similarMembers.map { members in
                reviewGroup(groupId: stableGroupId(kind: .similar, libraryId: request.libraryId,
                                                   dayKey: preset.dayKey, memberIds: members),
                            kind: .similar, memberIds: members, minPairScore: nil, minPairFirst: nil,
                            minPairSecond: nil)
            }
            days.append(dayGrouping(dayKey: preset.dayKey, orderedIds: preset.orderedIds, normalGroup: normal,
                                    similarGroups: similar, timeFallbackCount: preset.timeFallbackCount,
                                    failures: [], photoSummaries: nil, pairSummary: nil))
            photosDone += preset.orderedIds.count
            report()
        }
        return groupingSnapshot(requestId: request.requestId, libraryId: request.libraryId,
                                manifestRevision: request.manifestRevision, source: .sample, days: days,
                                algorithmVersion: nil, featureFingerprint: nil, evidenceFingerprint: nil,
                                configFingerprint: nil)
    }
}
