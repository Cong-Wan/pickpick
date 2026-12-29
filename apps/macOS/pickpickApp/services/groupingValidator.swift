// version: 1.1
// author: wilbur
// decription: 分组请求与分组快照的发布前校验

import Foundation

enum groupingValidator {
    static func validate(request: groupingRequest, library: acceptedLibrary,
                         expectedSource: groupingSource) throws {
        let manifest = library.manifest
        guard request.libraryId == manifest.libraryId else {
            throw failure("请求图库 ID 与已接受清单不一致：\(request.libraryId)")
        }
        guard request.manifestRevision == library.revision else {
            throw failure("请求清单版本与已接受版本不一致")
        }
        guard request.rootIdentity == manifest.root else {
            throw failure("请求根目录身份与已接受清单不一致")
        }
        let original = manifest.photos
        guard !original.isEmpty else {
            throw failure("已接受清单没有照片")
        }
        guard request.photos.count == original.count else {
            throw failure("请求照片数与原清单不一致：请求 \(request.photos.count) 张，原清单 \(original.count) 张")
        }
        var seen = Set<String>()
        for index in original.indices {
            let expected = original[index]
            let photo = request.photos[index]
            guard !photo.id.isEmpty else {
                throw failure("第 \(index + 1) 张照片 ID 为空")
            }
            guard seen.insert(photo.id).inserted else {
                throw failure("请求照片 ID 重复：\(photo.id)")
            }
            guard photo.id == expected.id else {
                throw failure("第 \(index + 1) 张照片与原清单预览顺序不一致：请求 \(photo.id)，原清单 \(expected.id)")
            }
            guard photo.libraryId == manifest.libraryId else {
                throw failure("照片所属图库与清单不一致：\(photo.displayName)")
            }
            guard photo.displayName == expected.displayName else {
                throw failure("照片显示名与原清单不一致：\(photo.displayName)")
            }
            guard photo.sample == expected.sample else {
                throw failure("照片场景帧与原清单不一致：\(photo.displayName)")
            }
            guard photo.files.count == expected.files.count else {
                throw failure("照片源文件数量与原清单不一致：\(photo.displayName) 请求 \(photo.files.count) 个，"
                              + "原清单 \(expected.files.count) 个")
            }
            for fileIndex in photo.files.indices {
                let file = photo.files[fileIndex]
                let expectedFile = expected.files[fileIndex]
                guard file.url == expectedFile.url, file.relativeName == expectedFile.relativeName,
                      file.kind == expectedFile.kind, file.version == expectedFile.version,
                      file.contentVersion == expectedFile.contentVersion else {
                    throw failure("照片源文件与原清单不一致：\(photo.displayName) \(file.relativeName)")
                }
                guard file.pixelWidth >= 0, file.pixelHeight >= 0,
                      (0...8).contains(file.exifOrientation) else {
                    throw failure("照片源文件尺寸或方向无效：\(photo.displayName) \(file.relativeName)")
                }
            }
            if manifest.isSample, photo.captured != expected.captured {
                throw failure("示例照片虚拟时间与原清单不一致：\(photo.displayName)")
            }
            if expectedSource == .sample, photo.sample == nil {
                throw failure("示例来源的请求照片缺少场景帧：\(photo.displayName)")
            }
            if expectedSource == .similarity, photo.files.isEmpty {
                throw failure("相似度来源的请求照片没有源文件：\(photo.displayName)")
            }
        }
    }

    static func validate(snapshot: groupingSnapshot, request: groupingRequest, library: acceptedLibrary,
                         expectedSource: groupingSource) throws {
        try validate(request: request, library: library, expectedSource: expectedSource)
        guard snapshot.requestId == request.requestId else {
            throw failure("快照请求 ID 与当前请求不一致")
        }
        guard snapshot.libraryId == request.libraryId else {
            throw failure("快照图库 ID 与请求不一致")
        }
        guard snapshot.manifestRevision == request.manifestRevision else {
            throw failure("快照清单版本与请求不一致")
        }
        guard snapshot.source == expectedSource else {
            throw failure("快照来源与绑定来源不一致：快照 \(snapshot.source.rawValue)，"
                          + "绑定 \(expectedSource.rawValue)")
        }
        let batches = try photoDayPartition.batches(request.photos)
        var seenDayKeys = Set<String>()
        for day in snapshot.days {
            let label = day.dayKey.isEmpty ? "日期未知" : day.dayKey
            guard !day.orderedIds.isEmpty else {
                throw failure("快照存在空日期：\(label)")
            }
            guard seenDayKeys.insert(day.dayKey).inserted else {
                throw failure("快照日期重复：\(label)")
            }
        }
        guard snapshot.days.count == batches.count else {
            throw failure("快照日期数与请求不一致：快照 \(snapshot.days.count) 天，请求 \(batches.count) 天")
        }
        var photosById: [String: photoAsset] = [:]
        for photo in request.photos {
            photosById[photo.id] = photo
        }
        let presets = snapshot.source == .sample ? try sampleGroupingProvider.presetDays(request.photos) : []
        var groupIds = Set<String>()
        for index in batches.indices {
            let batch = batches[index]
            let day = snapshot.days[index]
            let label = day.dayKey.isEmpty ? "日期未知" : day.dayKey
            guard day.dayKey == batch.dayKey else {
                throw failure("快照第 \(index + 1) 个日期与请求不一致：快照 \(label)，"
                              + "请求 \(batch.dayKey.isEmpty ? "日期未知" : batch.dayKey)")
            }
            guard day.orderedIds == batch.photos.map(\.id) else {
                throw failure("日期 \(label) 的有序照片与请求不一致")
            }
            guard day.timeFallbackCount == batch.timeFallbackCount else {
                throw failure("日期 \(label) 的时间回退数与请求不一致：快照 \(day.timeFallbackCount)，"
                              + "请求 \(batch.timeFallbackCount)")
            }
            var positions: [String: Int] = [:]
            for (position, id) in day.orderedIds.enumerated() {
                positions[id] = position
            }
            var coverage: [String: Int] = [:]
            let knownDay = !day.dayKey.isEmpty
            let needsCore = snapshot.source == .similarity && knownDay
            if let normal = day.normalGroup {
                try check(group: normal, kind: .normal, dayKey: day.dayKey, libraryId: snapshot.libraryId,
                          source: snapshot.source, positions: positions, coverage: &coverage,
                          groupIds: &groupIds, minPairRequired: false)
            }
            var firstPositions: [Int] = []
            for group in day.similarGroups {
                try check(group: group, kind: .similar, dayKey: day.dayKey, libraryId: snapshot.libraryId,
                          source: snapshot.source, positions: positions, coverage: &coverage,
                          groupIds: &groupIds, minPairRequired: needsCore)
                guard let first = positions[group.memberIds.first ?? ""] else {
                    throw failure("日期 \(label) 的相似组成员不属于当日")
                }
                firstPositions.append(first)
            }
            for position in 1..<max(firstPositions.count, 1) where firstPositions[position] <= firstPositions[position - 1] {
                throw failure("日期 \(label) 的相似组未按首张位置递增")
            }

            if !knownDay {
                guard day.similarGroups.isEmpty else {
                    throw failure("日期未知的分组出现相似组")
                }
                guard let normal = day.normalGroup, normal.memberIds == day.orderedIds else {
                    throw failure("日期未知的正常组未覆盖全部照片")
                }
                try requireNoAnalysis(day: day, label: label)
            } else {
                switch snapshot.source {
                case .dateOnly:
                    guard day.similarGroups.isEmpty else {
                        throw failure("按日分组的日期 \(label) 出现相似组")
                    }
                    guard let normal = day.normalGroup, normal.memberIds == day.orderedIds else {
                        throw failure("按日分组的日期 \(label) 正常组未覆盖全日")
                    }
                    try requireNoAnalysis(day: day, label: label)
                case .sample:
                    let preset = presets[index]
                    guard day.similarGroups.count == preset.similarMembers.count else {
                        throw failure("示例日期 \(label) 的相似组数量与预置场景不一致：快照 "
                                      + "\(day.similarGroups.count)，预置 \(preset.similarMembers.count)")
                    }
                    for (groupIndex, members) in preset.similarMembers.enumerated()
                    where day.similarGroups[groupIndex].memberIds != members {
                        throw failure("示例日期 \(label) 第 \(groupIndex + 1) 个相似组成员或顺序与预置场景不一致")
                    }
                    if preset.normalIds.isEmpty {
                        guard day.normalGroup == nil else {
                            throw failure("示例日期 \(label) 出现预置场景之外的正常组")
                        }
                    } else {
                        guard let normal = day.normalGroup, normal.memberIds == preset.normalIds else {
                            throw failure("示例日期 \(label) 的正常组成员或顺序与预置场景不一致")
                        }
                    }
                    try requireNoAnalysis(day: day, label: label)
                case .similarity:
                    try checkCore(day: day, label: label, positions: positions, photosById: photosById)
                }
            }

            for id in day.orderedIds where coverage[id] != 1 {
                throw failure("日期 \(label) 的照片未恰好归属一个分组：\(id)")
            }
            guard coverage.count == day.orderedIds.count else {
                throw failure("日期 \(label) 的分组包含当日之外的照片")
            }
        }

        let analyzed = snapshot.source == .similarity && batches.contains { !$0.dayKey.isEmpty }
        let fingerprints = [snapshot.algorithmVersion, snapshot.featureFingerprint,
                            snapshot.evidenceFingerprint, snapshot.configFingerprint]
        if analyzed {
            for value in fingerprints where value?.isEmpty != false {
                throw failure("执行核心分析的快照缺少算法版本或指纹")
            }
        } else {
            for value in fingerprints where value != nil {
                throw failure("未执行核心分析的快照带有算法版本或指纹")
            }
        }
    }

    private static func check(group: reviewGroup, kind: groupKind, dayKey: String, libraryId: String,
                              source: groupingSource, positions: [String: Int],
                              coverage: inout [String: Int], groupIds: inout Set<String>,
                              minPairRequired: Bool) throws {
        let label = dayKey.isEmpty ? "日期未知" : dayKey
        guard !group.groupId.isEmpty else {
            throw failure("日期 \(label) 存在空组 ID")
        }
        guard groupIds.insert(group.groupId).inserted else {
            throw failure("组 ID 重复：\(group.groupId)")
        }
        guard group.kind == kind else {
            throw failure("组 \(group.groupId) 的类型与所在位置不一致")
        }
        guard group.memberIds.count >= (kind == .normal ? 1 : 2) else {
            throw failure("组 \(group.groupId) 的成员数不足")
        }
        var last = -1
        for id in group.memberIds {
            guard !id.isEmpty else {
                throw failure("组 \(group.groupId) 存在空成员 ID")
            }
            guard let position = positions[id] else {
                throw failure("组 \(group.groupId) 的成员不属于日期 \(label)：\(id)")
            }
            guard position > last else {
                throw failure("组 \(group.groupId) 的成员未按日内顺序严格递增")
            }
            last = position
            coverage[id, default: 0] += 1
        }
        if minPairRequired {
            guard let score = group.minPairScore, isUnit(score) else {
                throw failure("核心相似组 \(group.groupId) 缺少有效的最低分")
            }
            guard let first = group.minPairFirst, let second = group.minPairSecond, first != second,
                  group.memberIds.contains(first), group.memberIds.contains(second) else {
                throw failure("核心相似组 \(group.groupId) 的最低分照片对不在组内")
            }
        } else {
            guard group.minPairScore == nil, group.minPairFirst == nil, group.minPairSecond == nil else {
                throw failure("组 \(group.groupId) 不应带有最低分信息")
            }
        }
        let expectedId: String?
        switch kind {
        case .normal:
            expectedId = stableGroupId(kind: .normal, libraryId: libraryId, dayKey: dayKey,
                                       memberIds: group.memberIds)
        case .similar:
            expectedId = source == .sample
                ? stableGroupId(kind: .similar, libraryId: libraryId, dayKey: dayKey, memberIds: group.memberIds)
                : nil
        }
        if let expectedId, group.groupId != expectedId {
            throw failure("组 \(group.groupId) 的 ID 与稳定组 ID 不一致：应为 \(expectedId)")
        }
    }

    private static func requireNoAnalysis(day: dayGrouping, label: String) throws {
        guard day.photoSummaries == nil else {
            throw failure("日期 \(label) 不应带有首次提取摘要")
        }
        guard day.pairSummary == nil else {
            throw failure("日期 \(label) 不应带有照片对汇总")
        }
        guard day.failures.isEmpty else {
            throw failure("日期 \(label) 不应带有核心失败列表")
        }
    }

    private static func checkCore(day: dayGrouping, label: String, positions: [String: Int],
                                  photosById: [String: photoAsset]) throws {
        guard let summaries = day.photoSummaries else {
            throw failure("日期 \(label) 缺少首次提取摘要")
        }
        guard summaries.count == day.orderedIds.count else {
            throw failure("日期 \(label) 的摘要数量与照片数不一致：摘要 \(summaries.count)，"
                          + "照片 \(day.orderedIds.count)")
        }
        guard let pairs = day.pairSummary else {
            throw failure("日期 \(label) 缺少照片对汇总")
        }
        var failedIds = Set<String>()
        for (position, summary) in summaries.enumerated() {
            guard summary.photoId == day.orderedIds[position] else {
                throw failure("日期 \(label) 的摘要顺序与日内顺序不一致：\(summary.photoId)")
            }
            if summary.analyzed {
                guard let used = summary.usedSource else {
                    throw failure("已分析照片缺少实际来源：\(summary.photoId)")
                }
                let files = photosById[summary.photoId]?.files ?? []
                switch used {
                case .jpeg:
                    guard files.contains(where: { $0.kind != .raw }) else {
                        throw failure("照片 \(summary.photoId) 没有可用于普通图像的源")
                    }
                case .rawPreview, .rawDecode:
                    guard files.contains(where: { $0.kind == .raw }) else {
                        throw failure("照片 \(summary.photoId) 没有 RAW 源")
                    }
                }
                guard summary.sourceWidth > 0, summary.sourceHeight > 0 else {
                    throw failure("已分析照片缺少有效源尺寸：\(summary.photoId)")
                }
            } else {
                guard summary.usedSource == nil else {
                    throw failure("失败项带有实际来源：\(summary.photoId)")
                }
                guard summary.sourceWidth >= 0, summary.sourceHeight >= 0 else {
                    throw failure("失败项的源尺寸无效：\(summary.photoId)")
                }
                failedIds.insert(summary.photoId)
            }
            guard summary.keypoints >= 0, summary.weakKeypoints >= 0 else {
                throw failure("摘要关键点数为负：\(summary.photoId)")
            }
            let quality = summary.quality
            guard isUnit(quality.exposureGood), isUnit(quality.medianLuma), isUnit(quality.sharpness),
                  (0...64).contains(quality.activeCells) else {
                throw failure("摘要质量值越界：\(summary.photoId)")
            }
        }

        var failureIds = Set<String>()
        for item in day.failures {
            guard positions[item.photoId] != nil else {
                throw failure("日期 \(label) 的失败照片不属于当日：\(item.photoId)")
            }
            guard !item.reason.isEmpty else {
                throw failure("日期 \(label) 的失败记录缺少原因：\(item.photoId)")
            }
            guard failureIds.insert(item.photoId).inserted else {
                throw failure("日期 \(label) 的失败照片重复记录：\(item.photoId)")
            }
            guard failedIds.contains(item.photoId) else {
                throw failure("日期 \(label) 首次提取成功的照片出现重取失败：\(item.photoId)")
            }
        }
        guard failureIds == failedIds else {
            throw failure("日期 \(label) 的失败项缺少失败记录")
        }
        if !failedIds.isEmpty {
            guard let normal = day.normalGroup else {
                throw failure("日期 \(label) 首次提取失败的照片未进入正常组")
            }
            for id in failedIds where !normal.memberIds.contains(id) {
                throw failure("日期 \(label) 首次提取失败的照片未进入正常组：\(id)")
            }
        }

        let photoCount = UInt64(day.orderedIds.count)
        let totalPairs = photoCount >= 2 ? photoCount * (photoCount - 1) / 2 : 0
        let analyzedCount = photoCount - UInt64(failedIds.count)
        let comparablePairs = analyzedCount >= 2 ? analyzedCount * (analyzedCount - 1) / 2 : 0
        guard pairs.totalPairs == totalPairs else {
            throw failure("日期 \(label) 的照片对总数与照片数不符：汇总 \(pairs.totalPairs)，应为 \(totalPairs)")
        }
        guard let comparedPairs = pairs.comparedPairs, let skippedPairs = pairs.skippedPairs,
              comparedPairs + skippedPairs == totalPairs else {
            throw failure("日期 \(label) 的照片对已比较与跳过计数不自洽")
        }
        guard pairs.computeFailedCount == 0 else {
            throw failure("日期 \(label) 存在 \(pairs.computeFailedCount) 对计算失败")
        }
        guard pairs.sourceUnavailableCount == totalPairs - comparablePairs else {
            throw failure("日期 \(label) 的来源不可用对数与失败照片数不符：汇总 \(pairs.sourceUnavailableCount)，"
                          + "应为 \(totalPairs - comparablePairs)")
        }
        guard pairs.diagnostics.count <= 8 else {
            throw failure("日期 \(label) 的照片对诊断超过 8 对")
        }
        guard UInt64(pairs.diagnostics.count) <= pairs.sourceUnavailableCount else {
            throw failure("日期 \(label) 的照片对诊断多于来源不可用对数")
        }
        var diagnosticPairs = Set<[String]>()
        for diagnostic in pairs.diagnostics {
            guard diagnostic.first != diagnostic.second, positions[diagnostic.first] != nil,
                  positions[diagnostic.second] != nil else {
                throw failure("日期 \(label) 的照片对诊断引用了无效照片")
            }
            guard !diagnostic.reason.isEmpty else {
                throw failure("日期 \(label) 的照片对诊断缺少原因")
            }
            guard failedIds.contains(diagnostic.first) || failedIds.contains(diagnostic.second) else {
                throw failure("日期 \(label) 的来源不可用诊断未关联首次失败照片")
            }
            let key = [diagnostic.first, diagnostic.second].sorted()
            guard diagnosticPairs.insert(key).inserted else {
                throw failure("日期 \(label) 的照片对诊断重复")
            }
        }
    }

    private static func isUnit(_ value: Double) -> Bool {
        value.isFinite && value >= 0 && value <= 1
    }

    private static func failure(_ message: String) -> libraryFailure {
        libraryFailure(code: .invalid, message: message, inputChanges: [])
    }
}
