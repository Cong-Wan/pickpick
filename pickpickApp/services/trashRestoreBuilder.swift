// version: 1.1
// author: wilbur
// decription: 放回原处后的图库重新扫描、分组与拍摄信息恢复构造

import Foundation

struct trashRestorePublishInput: Sendable {
    let operationId: UUID
    let libraryId: String
    let oldRevision: UUID
    let oldRoot: rootIdentity
    let scannedManifest: libraryManifest
    let preDeleteLibrary: acceptedLibrary?
    let preDeleteSnapshot: groupingSnapshot?
    let preDeleteReviews: reviewBook?
    let preDeletePhotosById: [String: photoAsset]
    let preDeleteResidualPhotoIds: Set<String>
    let preDeleteGroupingNote: String?
    let restoredRelativeNames: Set<String>
    let newRevision: UUID
}

struct trashRestorePublishedState: Sendable {
    let manifest: libraryManifest
    let photosById: [String: photoAsset]
    let snapshot: groupingSnapshot
    let reviews: reviewBook
    let residualPhotoIds: Set<String>
    let note: String?
    let requiresReview: Bool
    let remainingPhotos: Int
    let emptyLibrary: Bool
}

enum trashRestorePublishPlan: Sendable {
    case ready(trashRestorePublishedState)
    case invalid(message: String)
}

enum trashRestoreBuilder {
    static func build(_ input: trashRestorePublishInput) -> trashRestorePublishPlan {
        let scanned = input.scannedManifest
        guard scanned.libraryId == input.libraryId, scanned.root == input.oldRoot else {
            return .invalid(message: "重新扫描发现根目录身份或图库标识已变化，未更新当前图库")
        }
        let scannedNames = Set(scanned.photos.flatMap { $0.files.map(\.relativeName) })
        let missingRestored = input.restoredRelativeNames.filter { !scannedNames.contains($0) }
        if let missing = missingRestored.sorted().first {
            return .invalid(message: "重新扫描未找到已放回的 \(missing)，未更新当前图库")
        }
        if let reused = reusePreDelete(input) {
            return .ready(reused)
        }
        return fallback(input)
    }

    private static func reusePreDelete(_ input: trashRestorePublishInput) -> trashRestorePublishedState? {
        guard let oldSnapshot = input.preDeleteSnapshot,
              let oldReviews = input.preDeleteReviews,
              let oldLibrary = input.preDeleteLibrary,
              oldLibrary.manifest.libraryId == input.libraryId,
              oldLibrary.manifest.root == input.oldRoot else { return nil }
        let oldManifest = oldLibrary.manifest
        let oldIds = Set(oldManifest.photos.map(\.id))
        let snapshotIds = Set(oldSnapshot.days.flatMap(\.orderedIds))
        let scannedIds = Set(input.scannedManifest.photos.map(\.id))
        guard oldIds == snapshotIds, oldIds == scannedIds,
              oldManifest.photos.count == input.scannedManifest.photos.count else { return nil }
        let oldById = Dictionary(uniqueKeysWithValues: oldManifest.photos.map { ($0.id, $0) })
        var newPhotos: [photoAsset] = []
        var newPhotosById: [String: photoAsset] = [:]
        for scannedPhoto in input.scannedManifest.photos {
            guard let manifestPhoto = oldById[scannedPhoto.id],
                  sameNames(manifestPhoto, scannedPhoto) else { return nil }
            let oldPhoto = input.preDeletePhotosById[scannedPhoto.id].flatMap {
                sameNames($0, scannedPhoto) ? $0 : nil
            } ?? manifestPhoto
            var files: [sourceFile] = []
            for file in scannedPhoto.files {
                var enriched = file
                if let oldFile = oldPhoto.files.first(where: { $0.relativeName == file.relativeName }) {
                    enriched.pixelWidth = oldFile.pixelWidth
                    enriched.pixelHeight = oldFile.pixelHeight
                    enriched.exifOrientation = oldFile.exifOrientation
                }
                files.append(enriched)
            }
            let photo = photoAsset(id: scannedPhoto.id, libraryId: input.libraryId,
                                   displayName: oldPhoto.displayName, files: files,
                                   captured: oldPhoto.captured, sample: scannedPhoto.sample)
            newPhotos.append(photo)
            newPhotosById[photo.id] = photo
        }
        let manifest = libraryManifest(libraryId: input.libraryId, name: input.scannedManifest.name,
                                       root: input.scannedManifest.root, sampleId: input.scannedManifest.sampleId,
                                       timeZone: input.scannedManifest.timeZone, photos: newPhotos,
                                       warnings: input.scannedManifest.warnings)
        let snapshot = groupingSnapshot(requestId: oldSnapshot.requestId, libraryId: input.libraryId,
                                        manifestRevision: input.newRevision, source: oldSnapshot.source,
                                        days: oldSnapshot.days, algorithmVersion: oldSnapshot.algorithmVersion,
                                        featureFingerprint: oldSnapshot.featureFingerprint,
                                        evidenceFingerprint: oldSnapshot.evidenceFingerprint,
                                        configFingerprint: oldSnapshot.configFingerprint,
                                        selectionProvenance: oldSnapshot.selectionProvenance)
        var states: [String: photoReviewState] = [:]
        for photo in newPhotos {
            var state = oldReviews.photos[photo.id] ?? photoReviewState()
            if photo.files.contains(where: { input.restoredRelativeNames.contains($0.relativeName) }) {
                state.disposition = .pending
            }
            states[photo.id] = state
        }
        var book = reviewBook()
        book.photos = states
        let groupIds = Set(oldSnapshot.days.flatMap { $0.groups.map(\.groupId) })
        book.groups = oldReviews.groups.filter { groupIds.contains($0.key) }
        let residual = input.preDeleteResidualPhotoIds.intersection(Set(newPhotos.map(\.id)))
        return trashRestorePublishedState(manifest: manifest, photosById: newPhotosById, snapshot: snapshot,
                                          reviews: book, residualPhotoIds: residual,
                                          note: input.preDeleteGroupingNote,
                                          requiresReview: !residual.isEmpty,
                                          remainingPhotos: newPhotos.count,
                                          emptyLibrary: newPhotos.isEmpty)
    }

    private static func fallback(_ input: trashRestorePublishInput) -> trashRestorePublishPlan {
        let newPhotos = input.scannedManifest.photos
        guard let batches = try? photoDayPartition.batches(newPhotos) else {
            return .invalid(message: "无法构造当前选片列表：照片标识或拍摄时间无效")
        }
        var days: [dayGrouping] = []
        for batch in batches {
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
        let original = input.preDeleteSnapshot
        let baseRequest = original?.selectionProvenance?.analysisRequestId ?? original?.requestId ?? input.operationId
        let baseRevision = original?.selectionProvenance?.analysisManifestRevision
            ?? original?.manifestRevision ?? input.oldRevision
        let snapshot = groupingSnapshot(requestId: original?.requestId ?? input.operationId,
                                        libraryId: input.libraryId, manifestRevision: input.newRevision,
                                        source: original?.source ?? .dateOnly, days: days,
                                        algorithmVersion: original?.algorithmVersion,
                                        featureFingerprint: original?.featureFingerprint,
                                        evidenceFingerprint: original?.evidenceFingerprint,
                                        configFingerprint: original?.configFingerprint,
                                        selectionProvenance: selectionSnapshotProvenance(
                                            analysisRequestId: baseRequest,
                                            analysisManifestRevision: baseRevision,
                                            filtered: true, requiresReview: true))
        let manifest = libraryManifest(libraryId: input.libraryId, name: input.scannedManifest.name,
                                       root: input.scannedManifest.root, sampleId: input.scannedManifest.sampleId,
                                       timeZone: input.scannedManifest.timeZone, photos: newPhotos,
                                       warnings: input.scannedManifest.warnings)
        let byId = Dictionary(uniqueKeysWithValues: newPhotos.map { ($0.id, $0) })
        return .ready(trashRestorePublishedState(manifest: manifest, photosById: byId, snapshot: snapshot,
                                                  reviews: reviewBook(), residualPhotoIds: [],
                                                  note: "文件已放回原处；未能沿用上次分组，请逐项核对",
                                                  requiresReview: true, remainingPhotos: newPhotos.count,
                                                  emptyLibrary: newPhotos.isEmpty))
    }

    private static func sameNames(_ old: photoAsset, _ new: photoAsset) -> Bool {
        guard old.files.count == new.files.count else { return false }
        return Set(old.files.map(\.relativeName)) == Set(new.files.map(\.relativeName))
    }
}
