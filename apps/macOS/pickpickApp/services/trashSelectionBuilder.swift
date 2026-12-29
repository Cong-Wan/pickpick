// version: 1.0
// author: wilbur
// decription: 移入废纸篓后的重新扫描核对、幸存照片映射与当前选片列表构造

import Foundation

struct trashPublishInput: Sendable {
    let operationId: UUID
    let manifestId: UUID
    let libraryId: String
    let oldRevision: UUID
    let oldRoot: rootIdentity
    let oldManifest: libraryManifest
    let oldPhotosById: [String: photoAsset]
    let oldSnapshot: groupingSnapshot?
    let oldReviews: reviewBook
    let scannedManifest: libraryManifest
    let movedRelativeNames: Set<String>
    let newRevision: UUID
}

struct trashPublishedState: Sendable {
    let manifest: libraryManifest
    let photosById: [String: photoAsset]
    let snapshot: groupingSnapshot
    let reviews: reviewBook
    let residualPhotoIds: Set<String>
    let requiresReview: Bool
    let note: String
    let inputChanges: [inputChange]
    let remainingPhotos: Int
    let emptyLibrary: Bool
}

enum trashPublishPlan: Sendable {
    case ready(trashPublishedState)
    case rootChanged(message: String, inputChanges: [inputChange])
    case invalid(message: String, inputChanges: [inputChange])
}

enum trashSelectionBuilder {
    static func build(_ input: trashPublishInput) -> trashPublishPlan {
        let scanned = input.scannedManifest
        if scanned.root != input.oldRoot || scanned.libraryId != input.libraryId {
            let change = inputChange(libraryId: input.libraryId, manifestRevision: input.oldRevision,
                                     root: input.oldRoot, scope: .root)
            return .rootChanged(message: "重新扫描发现根目录身份或图库标识已变化，已停止更新当前图库",
                                inputChanges: [change])
        }

        let oldPhotos = orderedOldPhotos(input)
        var oldById: [String: photoAsset] = [:]
        var oldFiles: [String: (photoId: String, file: sourceFile)] = [:]
        for photo in oldPhotos {
            oldById[photo.id] = photo
            for file in photo.files {
                oldFiles[file.relativeName] = (photo.id, file)
            }
        }
        var newFiles: [String: (photoId: String, file: sourceFile)] = [:]
        for photo in scanned.photos {
            for file in photo.files {
                newFiles[file.relativeName] = (photo.id, file)
            }
        }

        let moved = input.movedRelativeNames
        var consistent = true
        var differences: [inputChange] = []
        for name in moved where oldFiles[name] == nil {
            consistent = false
        }
        let expected = Set(oldFiles.keys).subtracting(moved)
        for (name, ref) in newFiles {
            if !expected.contains(name) {
                consistent = false
                if let old = oldFiles[name],
                   old.file.version != ref.file.version || old.file.kind != ref.file.kind {
                    differences.append(change(old.file, photoId: old.photoId, name: name, input: input))
                }
                continue
            }
            guard let old = oldFiles[name] else { continue }
            if old.file.version != ref.file.version || old.file.kind != ref.file.kind {
                consistent = false
                differences.append(change(old.file, photoId: old.photoId, name: name, input: input))
            }
        }
        for name in expected where newFiles[name] == nil {
            if let old = oldFiles[name] {
                consistent = false
                differences.append(change(old.file, photoId: old.photoId, name: name, input: input))
            }
        }
        differences = unique(differences)

        var oldToNew: [String: String] = [:]
        var newToOld: [String: String] = [:]
        var residualIds = Set<String>()

        for newPhoto in scanned.photos {
            guard let oldPhoto = oldById[newPhoto.id] else { continue }
            guard sameFileSet(oldPhoto, newPhoto) else { continue }
            oldToNew[oldPhoto.id] = newPhoto.id
            newToOld[newPhoto.id] = oldPhoto.id
        }

        for oldPhoto in oldPhotos where oldToNew[oldPhoto.id] == nil {
            let surviving = oldPhoto.files.filter { !moved.contains($0.relativeName) }
            guard !surviving.isEmpty, surviving.count < oldPhoto.files.count else { continue }
            let names = Set(surviving.map(\.relativeName))
            let matches = scanned.photos.filter { newPhoto in
                guard newToOld[newPhoto.id] == nil else { return false }
                guard Set(newPhoto.files.map(\.relativeName)) == names,
                      newPhoto.files.count == surviving.count else { return false }
                return newPhoto.files.allSatisfy { newFile in
                    surviving.contains { $0.relativeName == newFile.relativeName && $0.version == newFile.version }
                }
            }
            if matches.count == 1 {
                let newPhoto = matches[0]
                oldToNew[oldPhoto.id] = newPhoto.id
                newToOld[newPhoto.id] = oldPhoto.id
                residualIds.insert(newPhoto.id)
            }
        }

        let allNewMapped = scanned.photos.allSatisfy { newToOld[$0.id] != nil }
        let allOldAccounted = oldPhotos.allSatisfy { oldPhoto in
            oldToNew[oldPhoto.id] != nil || oldPhoto.files.allSatisfy { moved.contains($0.relativeName) }
        }

        var newPhotos: [photoAsset] = []
        var newPhotosById: [String: photoAsset] = [:]
        for newPhoto in scanned.photos {
            let photo: photoAsset
            if let oldId = newToOld[newPhoto.id], !residualIds.contains(newPhoto.id),
               let oldPhoto = oldById[oldId] {
                let files = newPhoto.files.map { newFile -> sourceFile in
                    var enriched = newFile
                    if let oldFile = oldPhoto.files.first(where: {
                        $0.relativeName == newFile.relativeName && $0.version == newFile.version
                    }) {
                        enriched.pixelWidth = oldFile.pixelWidth
                        enriched.pixelHeight = oldFile.pixelHeight
                        enriched.exifOrientation = oldFile.exifOrientation
                    }
                    return enriched
                }
                photo = photoAsset(id: newPhoto.id, libraryId: newPhoto.libraryId,
                                   displayName: newPhoto.displayName, files: files,
                                   captured: oldPhoto.captured, sample: newPhoto.sample)
            } else {
                photo = newPhoto
            }
            newPhotos.append(photo)
            newPhotosById[photo.id] = photo
        }
        let newManifest = libraryManifest(libraryId: scanned.libraryId, name: scanned.name,
                                          root: scanned.root, sampleId: scanned.sampleId,
                                          timeZone: scanned.timeZone, photos: newPhotos,
                                          warnings: scanned.warnings)

        var book = reviewBook()
        var states: [String: photoReviewState] = [:]
        for newPhoto in scanned.photos {
            guard let oldId = newToOld[newPhoto.id],
                  let oldState = input.oldReviews.photos[oldId] else { continue }
            var state = oldState
            if residualIds.contains(newPhoto.id) {
                state.disposition = .pending
            }
            states[newPhoto.id] = state
        }
        book.photos = states

        if consistent, allNewMapped, allOldAccounted, let oldSnapshot = input.oldSnapshot,
           let reused = reusedDays(oldSnapshot: oldSnapshot, oldToNew: oldToNew, oldReviews: input.oldReviews,
                                   newPhotosById: newPhotosById, libraryId: input.libraryId),
           coversAll(reused.days, photosById: newPhotosById) {
                book.groups = reused.groups
                let baseRequest = oldSnapshot.selectionProvenance?.analysisRequestId ?? oldSnapshot.requestId
                let baseRevision = oldSnapshot.selectionProvenance?.analysisManifestRevision
                    ?? oldSnapshot.manifestRevision
                let snapshot = groupingSnapshot(requestId: oldSnapshot.requestId,
                                                libraryId: input.libraryId,
                                                manifestRevision: input.newRevision,
                                                source: oldSnapshot.source,
                                                days: reused.days,
                                                algorithmVersion: oldSnapshot.algorithmVersion,
                                                featureFingerprint: oldSnapshot.featureFingerprint,
                                                evidenceFingerprint: oldSnapshot.evidenceFingerprint,
                                                configFingerprint: oldSnapshot.configFingerprint,
                                                selectionProvenance: selectionSnapshotProvenance(
                                                    analysisRequestId: baseRequest,
                                                    analysisManifestRevision: baseRevision,
                                                    filtered: true, requiresReview: false))
                let note = residualIds.isEmpty
                    ? "沿用上次分组，已排除移入废纸篓的照片"
                    : "沿用上次分组，已排除移入废纸篓的照片；有 \(residualIds.count) 张照片配对仅剩一个文件，待核对"
                return .ready(trashPublishedState(manifest: newManifest, photosById: newPhotosById,
                                                  snapshot: snapshot, reviews: book,
                                                  residualPhotoIds: residualIds, requiresReview: !residualIds.isEmpty,
                                                  note: note, inputChanges: [], remainingPhotos: newPhotos.count,
                                                  emptyLibrary: newPhotos.isEmpty))
        }

        guard let fallbackDays = try? photoDayPartition.batches(newPhotos) else {
            return .invalid(message: "无法构造当前选片列表：照片标识或拍摄时间无效", inputChanges: differences)
        }
        var days: [dayGrouping] = []
        for batch in fallbackDays {
            let orderedIds = batch.photos.map(\.id)
            guard !orderedIds.isEmpty else { continue }
            let normal = reviewGroup(groupId: selectionGroupId(kind: .normal, libraryId: input.libraryId,
                                                              dayKey: batch.dayKey, memberIds: orderedIds),
                                     kind: .normal, memberIds: orderedIds, minPairScore: nil,
                                     minPairFirst: nil, minPairSecond: nil)
            days.append(dayGrouping(dayKey: batch.dayKey, orderedIds: orderedIds, normalGroup: normal,
                                    similarGroups: [], timeFallbackCount: batch.timeFallbackCount,
                                    failures: [], photoSummaries: nil, pairSummary: nil))
        }
        book.groups = [:]
        let original = input.oldSnapshot
        let baseRequest = original?.selectionProvenance?.analysisRequestId ?? original?.requestId ?? input.operationId
        let baseRevision = original?.selectionProvenance?.analysisManifestRevision
            ?? original?.manifestRevision ?? input.oldRevision
        let snapshot = groupingSnapshot(requestId: original?.requestId ?? input.operationId,
                                        libraryId: input.libraryId,
                                        manifestRevision: input.newRevision,
                                        source: original?.source ?? .dateOnly,
                                        days: days,
                                        algorithmVersion: original?.algorithmVersion,
                                        featureFingerprint: original?.featureFingerprint,
                                        evidenceFingerprint: original?.evidenceFingerprint,
                                        configFingerprint: original?.configFingerprint,
                                        selectionProvenance: selectionSnapshotProvenance(
                                            analysisRequestId: baseRequest,
                                            analysisManifestRevision: baseRevision,
                                            filtered: true, requiresReview: true))
        return .ready(trashPublishedState(manifest: newManifest, photosById: newPhotosById,
                                          snapshot: snapshot, reviews: book,
                                          residualPhotoIds: residualIds, requiresReview: true,
                                          note: "检测到无法解释的文件变化，已停止套用原分组，请逐项核对剩余照片",
                                          inputChanges: differences,
                                          remainingPhotos: newPhotos.count,
                                          emptyLibrary: newPhotos.isEmpty))
    }

    private struct reusedResult {
        let days: [dayGrouping]
        let groups: [String: groupReviewState]
    }

    private static func reusedDays(oldSnapshot: groupingSnapshot, oldToNew: [String: String],
                                   oldReviews: reviewBook, newPhotosById: [String: photoAsset],
                                   libraryId: String) -> reusedResult? {
        var days: [dayGrouping] = []
        var groups: [String: groupReviewState] = [:]
        for oldDay in oldSnapshot.days {
            let mappedOrder = dedupe(oldDay.orderedIds.compactMap { oldToNew[$0] })
            let oldNormalMapped = dedupe(oldDay.normalGroup?.memberIds.compactMap { oldToNew[$0] } ?? [])
            var similarResults: [reviewGroup] = []
            var demoted: [String] = []
            for oldSimilar in oldDay.similarGroups {
                let mapped = dedupe(oldSimilar.memberIds.compactMap { oldToNew[$0] })
                if mapped.isEmpty { continue }
                if mapped.count == 1 {
                    demoted.append(mapped[0])
                    continue
                }
                if mapped == oldSimilar.memberIds {
                    similarResults.append(oldSimilar)
                    if let state = oldReviews.groups[oldSimilar.groupId] {
                        groups[oldSimilar.groupId] = state
                    }
                } else {
                    similarResults.append(reviewGroup(
                        groupId: selectionGroupId(kind: .similar, libraryId: libraryId,
                                                  dayKey: oldDay.dayKey, memberIds: mapped),
                        kind: .similar, memberIds: mapped, minPairScore: oldSimilar.minPairScore,
                        minPairFirst: oldSimilar.minPairFirst, minPairSecond: oldSimilar.minPairSecond))
                }
            }
            let normalSet = Set(oldNormalMapped + demoted)
            let normalIds = mappedOrder.filter { normalSet.contains($0) }
            let normal: reviewGroup?
            if let oldNormal = oldDay.normalGroup, normalIds == oldNormal.memberIds {
                normal = oldNormal
                if let state = oldReviews.groups[oldNormal.groupId] {
                    groups[oldNormal.groupId] = state
                }
            } else if !normalIds.isEmpty {
                normal = reviewGroup(groupId: selectionGroupId(kind: .normal, libraryId: libraryId,
                                                               dayKey: oldDay.dayKey, memberIds: normalIds),
                                     kind: .normal, memberIds: normalIds, minPairScore: nil,
                                     minPairFirst: nil, minPairSecond: nil)
            } else {
                normal = nil
            }
            guard !mappedOrder.isEmpty else { continue }
            var covered = Set<String>()
            var duplicated = false
            for id in (normal?.memberIds ?? []) {
                if !covered.insert(id).inserted { duplicated = true }
            }
            for group in similarResults {
                for id in group.memberIds {
                    if !covered.insert(id).inserted { duplicated = true }
                }
            }
            guard !duplicated, covered == Set(mappedOrder) else { return nil }
            let failures = oldDay.failures.compactMap { failure -> photoFailure? in
                guard let id = oldToNew[failure.photoId] else { return nil }
                return photoFailure(photoId: id, reason: failure.reason)
            }
            let fallback = mappedOrder.reduce(0) {
                $0 + (newPhotosById[$1]?.captured.source == .fileModified ? 1 : 0)
            }
            let summaries = oldDay.photoSummaries?.compactMap { summary -> photoAnalysisSummary? in
                guard let mappedId = oldToNew[summary.photoId] else { return nil }
                return photoAnalysisSummary(photoId: mappedId, analyzed: summary.analyzed,
                                            usedSource: summary.usedSource,
                                            sourceWidth: summary.sourceWidth, sourceHeight: summary.sourceHeight,
                                            keypoints: summary.keypoints, weakKeypoints: summary.weakKeypoints,
                                            quality: summary.quality)
            }
            days.append(dayGrouping(dayKey: oldDay.dayKey, orderedIds: mappedOrder,
                                    normalGroup: normal, similarGroups: similarResults,
                                    timeFallbackCount: fallback, failures: failures,
                                    photoSummaries: summaries, pairSummary: oldDay.pairSummary))
        }
        return reusedResult(days: days, groups: groups)
    }

    private static func coversAll(_ days: [dayGrouping], photosById: [String: photoAsset]) -> Bool {
        var seen = Set<String>()
        for day in days {
            for id in day.orderedIds {
                guard photosById[id] != nil, seen.insert(id).inserted else { return false }
            }
        }
        return seen == Set(photosById.keys)
    }

    private static func orderedOldPhotos(_ input: trashPublishInput) -> [photoAsset] {
        var result: [photoAsset] = []
        var seen = Set<String>()
        for photo in input.oldManifest.photos {
            result.append(input.oldPhotosById[photo.id] ?? photo)
            seen.insert(photo.id)
        }
        for (id, photo) in input.oldPhotosById where !seen.contains(id) {
            result.append(photo)
        }
        return result
    }

    private static func sameFileSet(_ old: photoAsset, _ new: photoAsset) -> Bool {
        guard old.files.count == new.files.count else { return false }
        let oldMap = Dictionary(uniqueKeysWithValues: old.files.map { ($0.relativeName, $0) })
        for file in new.files {
            guard let previous = oldMap[file.relativeName], previous.version == file.version,
                  previous.kind == file.kind else { return false }
        }
        return true
    }

    private static func change(_ file: sourceFile, photoId: String, name: String,
                               input: trashPublishInput) -> inputChange {
        inputChange(libraryId: input.libraryId, manifestRevision: input.oldRevision, root: input.oldRoot,
                    scope: .source(photoId: photoId, relativeName: name, contentVersion: file.contentVersion))
    }

    private static func unique(_ changes: [inputChange]) -> [inputChange] {
        var seen = Set<inputChange>()
        var result: [inputChange] = []
        for change in changes where seen.insert(change).inserted {
            result.append(change)
        }
        return result
    }

    private static func dedupe(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }
}
