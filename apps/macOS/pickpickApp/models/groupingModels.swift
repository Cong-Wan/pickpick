// version: 1.2
// author: wilbur
// decription: 日期、预置场景与相似度分析共用的分组快照

import Foundation

enum groupingSource: String, Sendable { case dateOnly, sample, similarity }
enum groupKind: String, Sendable { case normal, similar }
enum sourceKind: String, Sendable { case jpeg, rawPreview, rawDecode }

func stableGroupId(kind: groupKind, libraryId: String, dayKey: String, memberIds: [String]) -> String {
    let namespace = kind == .normal ? "normal" : "sampleSimilar"
    return stableIdentity.id([namespace, libraryId, dayKey] + memberIds.sorted())
}

/// 仅用于移入废纸篓后重建的当前选片分组标识，不参与核心分析或发布校验
func selectionGroupId(kind: groupKind, libraryId: String, dayKey: String, memberIds: [String]) -> String {
    stableIdentity.id(["selection", kind.rawValue, libraryId, dayKey] + memberIds.sorted())
}

struct groupingRequest: Equatable, Sendable {
    let requestId: UUID
    let libraryId: String
    let manifestRevision: UUID
    let rootIdentity: rootIdentity?
    var photos: [photoAsset]
}

struct groupingProgress: Equatable, Sendable {
    enum stageKind: Int, Sendable { case metadata, verification, analysis, validation }
    let requestId: UUID
    let libraryId: String
    let manifestRevision: UUID
    let stage: stageKind
    let sequence: UInt64
    let daysTotal: UInt64
    let daysDone: UInt64
    let photosTotal: UInt64
    let photosDone: UInt64
    let pairsTotal: UInt64
    let pairsDone: UInt64
    var comparedPairsTotal: UInt64 = 0
    var comparedPairsDone: UInt64 = 0
    var skippedPairs: UInt64 = 0
}

struct photoQuality: Equatable, Sendable {
    let exposureGood: Double
    let medianLuma: Double
    let activeCells: Int
    let sharpness: Double
}

struct photoAnalysisSummary: Equatable, Sendable {
    let photoId: String
    let analyzed: Bool
    let usedSource: sourceKind?
    let sourceWidth: Int
    let sourceHeight: Int
    let keypoints: Int
    let weakKeypoints: Int
    let quality: photoQuality
}

struct photoFailure: Equatable, Sendable {
    let photoId: String
    let reason: String
}

struct pairDiagnostic: Equatable, Sendable {
    let first: String
    let second: String
    let reason: String
    let details: String
}

struct pairSummary: Equatable, Sendable {
    let totalPairs: UInt64
    let sourceUnavailableCount: UInt64
    let computeFailedCount: UInt64
    let diagnostics: [pairDiagnostic]
    var comparedPairs: UInt64? = nil
    var skippedPairs: UInt64? = nil
}

struct reviewGroup: Identifiable, Equatable, Sendable {
    let groupId: String
    let kind: groupKind
    let memberIds: [String]
    let minPairScore: Double?
    let minPairFirst: String?
    let minPairSecond: String?
    var id: String { groupId }
}

struct dayGrouping: Identifiable, Equatable, Sendable {
    let dayKey: String
    let orderedIds: [String]
    let normalGroup: reviewGroup?
    let similarGroups: [reviewGroup]
    let timeFallbackCount: Int
    let failures: [photoFailure]
    let photoSummaries: [photoAnalysisSummary]?
    let pairSummary: pairSummary?

    var id: String { dayKey }
    var groups: [reviewGroup] { (normalGroup.map { [$0] } ?? []) + similarGroups }
}

struct selectionSnapshotProvenance: Equatable, Sendable {
    let analysisRequestId: UUID
    let analysisManifestRevision: UUID
    let filtered: Bool
    let requiresReview: Bool
}

struct groupingSnapshot: Equatable, Sendable {
    let requestId: UUID
    let libraryId: String
    let manifestRevision: UUID
    let source: groupingSource
    let days: [dayGrouping]
    let algorithmVersion: String?
    let featureFingerprint: String?
    let evidenceFingerprint: String?
    let configFingerprint: String?
    var selectionProvenance: selectionSnapshotProvenance? = nil
}
