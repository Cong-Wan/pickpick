// version: 1.2
// author: wilbur
// decription: 正常组取样、分析状态、待删除清单复原、放回原处、返回定位与选片列表保留的集成检查

import Foundation

@MainActor
enum selectionFixScenarios {
    static func verify(_ run: checkRun, _ log: checkRecorder) async throws {
        verifyCardAndStatus(log)
        try await verifyTrashWithoutMove(run, log)
        try await verifyTrashRestoreService(run, log)
    }

    private static func verifyCardAndStatus(_ log: checkRecorder) {
        log.expect(normalCardColumnCount(cardWidth: 731, memberCount: 71) == 6
                   && normalCardColumnCount(cardWidth: 1140, memberCount: 71) == 8
                   && normalCardColumnCount(cardWidth: 220, memberCount: 71) == 2
                   && normalCardColumnCount(cardWidth: 731, memberCount: 3) == 3
                   && normalCardColumnCount(cardWidth: 731, memberCount: 0) == 0,
                   "正常组按卡宽和成员数取样 0 至 8 格")
        let ids = (0..<71).map { String(format: "%02d", $0) }
        let samples = normalCardSampleIds(ids, columnCount: 6)
        log.expect(samples == ["00", "14", "28", "42", "56", "70"],
                   "71 张等距六格取样首尾与中点（实测 \(samples.joined(separator: "、"))）")
        let widths = normalCardCellWidths(cardWidth: 731, columnCount: 6, scale: 2)
        log.expect(abs(widths.reduce(0, +) + 10 - 731) < 0.0001
                   && widths.allSatisfy { $0 > 0 } && widths.count == 6,
                   "六格缩略图间距 2 pt，单格加间距精确铺满卡宽")
        log.expect(normalCardRibbonHeight(windowHeight: 640) == 106
                   && normalCardRibbonHeight(windowHeight: 860) == 129
                   && normalCardRibbonHeight(windowHeight: 1200) == 150,
                   "图带高度按窗口限制在 106 至 150 pt")
        log.expect(normalCardUsesSparseFill(cellWidth: 400, cellHeight: 106, imageAspect: 2 / 3)
                   && !normalCardUsesSparseFill(cellWidth: 120, cellHeight: 106, imageAspect: 2 / 3),
                   "超宽单格竖图使用完整前景，稠密格保持居中填充")
        let day = dayGrouping(dayKey: "2026-12-20", orderedIds: ["a", "b"], normalGroup: nil,
                              similarGroups: [], timeFallbackCount: 1, failures: [],
                              photoSummaries: nil, pairSummary: nil)
        let status = libraryStatusInfo(day: day, source: .similarity, allDaysUnknown: false, historical: true)
        log.expect(status.text.hasPrefix("上次分析：") && status.text.contains("使用文件修改时间")
                   && status.warning,
                   "历史分析说明保留原状态并标明上次分析（实测 \(status.text)）")
        log.expect(galleryFileActionNote(.confirmedTrash) == "确认后才移入废纸篓"
                   && galleryFileActionNote(.markingOnly) == "当前只记录标记"
                   && galleryFileActionMode(manifest: nil, source: .sample) == .sampleOnly,
                   "侧栏文件操作说明随移动能力与示例状态切换")
    }

    private static func verifyTrashWithoutMove(_ run: checkRun, _ log: checkRecorder) async throws {
        let directory = try checkSimilarity.deriveDirectory(run, "trash-disabled", count: 2, paired: true)
        let store = appStore(resourceRoot: run.resourceRoot,
                             options: appLaunchOptions(dateOnly: true, trashEnabled: false))
        run.bridge.install(on: store)
        guard case .published(let snapshot) = try await checkFlow.importLibrary(run, store, directory, mode: .pick),
              let library = store.state.library, let day = snapshot.days.first,
              let group = day.normalGroup, group.memberIds.count == 2 else {
            log.fail("禁用移动样本未生成两张照片的按日分组")
            return
        }
        let before = try await checkRun.snapshot(directory)
        checkFlow.openGroup(store, day: day.dayKey, groupId: group.groupId)
        store.send(.decide(.delete))
        let first = group.memberIds[0]
        let second = group.memberIds[1]
        store.send(.decide(.delete))
        if store.state.route == .buffer {
            let groupId = group.groupId
            store.send(.back)
            log.expect(store.state.route == .groups && store.state.libraryFocusGroupId == groupId,
                       "选完分组返回卡片页时记录原卡片定位")
            store.send(.consumeLibraryFocus)
            log.expect(store.state.libraryFocusGroupId == nil, "卡片页消费定位后不重复滚动")
        }
        store.send(.switchMode(.preview))
        store.send(.selectPhoto(second))
        store.send(.toggleLike)
        store.send(.switchMode(.pick))
        store.send(.selectDay(day.dayKey))
        store.send(.openTrashManifest)
        guard let trash = store.state.trash,
              case .trashManifest(let context) = store.state.dialog else {
            log.fail("禁用移动时未打开待删除清单：\(store.state.notice ?? "无弹窗")")
            return
        }
        let candidate = trash.manifest.candidate(first)
        let conflict = trash.manifest.candidate(second)
        log.expect(trash.selectedIds.isEmpty, "待删除清单初始为空选")
        log.expect(candidate?.fileCount == 2 && candidate?.isPaired == true
                   && candidate?.files.map(\.relativeName).sorted() == ["P1004658.JPG", "P1004658.RW2"],
                   "JPG/RAW 作为一张逻辑照片成对列出两个实际文件")
        log.expect(conflict?.isConflict == true && !trash.manifest.selectableIds.contains(second),
                   "喜欢与待删除并存时单列且禁选")
        let selectableIds = store.state.trash?.manifest.selectableIds.contains(second)
        log.expect(selectableIds == false, "冲突照片不能通过逐张选择绕过")
        store.send(.toggleTrashPhoto(second))
        log.expect(store.state.trash?.selectedIds.isEmpty == true && selectableIds == false,
                   "冲突照片不能通过逐张选择绕过")
        store.send(.toggleTrashGroup(group.groupId))
        log.expect(store.state.trash?.selectedIds == Set([first])
                   && store.state.trash?.manifest.selectedFileCount([first]) == 2
                   && store.state.dialog == .trashManifest(context),
                   "按组选择只勾选可移入的一张逻辑照片与两个文件")
        store.send(.trashRequestConfirm)
        log.expect({ if case .trashConfirm = store.state.dialog { return true }; return false }(),
                   "确认前重新核对清单并进入确认页")
        store.send(.trashConfirmSubmit)
        store.send(.trashConfirmSubmit)
        guard let result = store.state.trash?.result, case .trashResult = store.state.dialog else {
            log.fail("禁用移动时未进入结果页")
            return
        }
        log.expect(result.movedFiles.isEmpty && result.unprocessedFiles.count == 2
                   && result.preflightFailure?.contains("已关闭移入废纸篓功能") == true
                   && { if case .notNeeded = result.publish { return true }; return false }(),
                   "关闭真实移动后明确返回未移动，不调用废纸篓")
        let after = try await checkRun.snapshot(directory)
        log.expect(before == after && after.count == 4, "禁用移动流程未更改或移走任何源文件")
        log.expect(store.state.library?.revision == library.revision && store.state.snapshot == snapshot,
                   "未移动时保持原清单版本、分组与选片记录")
        guard let firstPhoto = store.state.photosById[first], let originalFile = firstPhoto.files.first,
              let root = library.manifest.root else {
            throw checkError.step("预检缺少样本文件")
        }
        let version = originalFile.version
        let changedVersion = fileVersion(device: version.device, inode: version.inode, fileType: version.fileType,
                                         byteSize: version.byteSize + 1, modified: version.modified,
                                         changed: version.changed)
        let changedFile = sourceFile(url: originalFile.url, relativeName: originalFile.relativeName,
                                     kind: originalFile.kind, version: changedVersion,
                                     contentVersion: originalFile.contentVersion,
                                     pixelWidth: originalFile.pixelWidth, pixelHeight: originalFile.pixelHeight,
                                     exifOrientation: originalFile.exifOrientation)
        let preflightRequest = trashExecutionRequest(
            operationId: UUID(), manifestId: UUID(), libraryId: library.manifest.libraryId, root: root,
            manifestRevision: library.revision, dayKey: day.dayKey, directoryPath: root.path,
            photos: [trashTargetPhoto(photoId: first, displayName: firstPhoto.displayName, files: [changedFile])],
            control: trashOperationControl())
        let preflightOutcome = await trashFileService.execute(preflightRequest) { _ in }
        log.expect(preflightOutcome.movedRelativeNames.isEmpty && preflightOutcome.result.preflightFailure != nil
                   && preflightOutcome.result.files.count == 1
                   && { if case .needsVerification = preflightOutcome.result.files[0].status { return true }; return false }(),
                   "预检发现文件版本变化时整批停止且不调用废纸篓")
        let preflightAfter = try await checkRun.snapshot(directory)
        log.expect(preflightAfter == before, "预检拒绝后源文件保持原状")
        store.send(.trashDismissResult)
        log.expect(store.state.dialog == nil && store.state.trash == nil && store.state.library?.revision == library.revision,
                   "关闭结果页后保留原图库与选择")
        store.send(.openTrashManifest)
        if let conflictNow = store.state.trash?.manifest.conflicts.first(where: { $0.photoId == second }) {
            store.send(.trashClearConflictMark(conflictNow.photoId))
            log.expect(store.state.reviews.photo(second).disposition == .pending
                       && store.state.reviews.photo(second).liked
                       && store.state.trash?.manifest.conflicts.isEmpty == true,
                       "取消冲突照片的删除标记后重建清单且保留喜欢")
        } else {
            log.fail("第二次打开清单缺少喜欢冲突照片")
        }
        if let candidateNow = store.state.trash?.manifest.candidates.first(where: { $0.photoId == first }) {
            store.send(.toggleTrashPhoto(candidateNow.photoId))
            store.send(.trashClearSelectedMarks)
            log.expect(store.state.reviews.photo(first).disposition == .pending
                       && !store.state.reviews.photo(first).liked
                       && store.state.trash == nil && store.state.dialog == nil
                       && store.state.notice?.contains("取消") == true,
                       "待删除清单可在与核对删除同级处取消所选删除标记并恢复为待处理")
        } else {
            log.fail("待删除清单缺少可复原的普通候选照片")
        }
        store.send(.dismissDialog)
        let review = photoReviewState(disposition: .deleted, liked: true, likeRevision: 4, rotation: 90)
        let projected = try projectedSelection(library: library, snapshot: snapshot,
                                               store: store, first: first, second: second,
                                               firstState: review)
        switch projected {
        case .invalid(let message, _):
            throw checkError.step("选片列表投影无效：\(message)")
        case .ready(let value):
            log.expect(value.snapshot.manifestRevision != library.revision
                       && value.snapshot.selectionProvenance?.filtered == true
                       && value.snapshot.selectionProvenance?.analysisManifestRevision == library.revision
                       && value.requiresReview && value.residualPhotoIds.count == 1,
                       "配对单侧幸存产生新版本、保留原分析归属并标记待核对")
            let residual = value.photosById.values.first { $0.files.count == 1 }
            guard let residual else {
                log.fail("投影缺少配对单侧幸存照片")
                return
            }
            log.expect(value.snapshot.requestId == snapshot.requestId
                       && value.snapshot.featureFingerprint == snapshot.featureFingerprint
                       && value.snapshot.evidenceFingerprint == snapshot.evidenceFingerprint
                       && value.snapshot.configFingerprint == snapshot.configFingerprint
                       && value.snapshot.days.first?.pairSummary == snapshot.days.first?.pairSummary,
                       "当前选片列表保留原分析请求、指纹与照片对汇总，不伪造重算结果")
            let residualState = value.reviews.photo(residual.id)
            log.expect(residualState.disposition == .pending && residualState.liked && residualState.likeRevision == 4
                       && residualState.rotation == 90,
                       "幸存单侧照片保留喜欢、修订号与旋转，仅取消旧删除资格")
            log.expect(snapshot.days.first?.orderedIds.count == 2 && snapshot.manifestRevision == library.revision,
                       "原分组快照保持不变，未被裁剪或改写")
        case .rootChanged(let message, _):
            throw checkError.step(message)
        }
        var restoredReviews = store.state.reviews
        restoredReviews.photos[first] = photoReviewState(disposition: .deleted, liked: false,
                                                         likeRevision: 0, rotation: 0)
        let restoredRevision = UUID()
        let restoreInput = trashRestorePublishInput(
            operationId: UUID(), libraryId: library.manifest.libraryId,
            oldRevision: library.revision, oldRoot: library.manifest.root!,
            scannedManifest: library.manifest, preDeleteLibrary: library,
            preDeleteSnapshot: snapshot, preDeleteReviews: restoredReviews,
            preDeletePhotosById: store.state.photosById, preDeleteResidualPhotoIds: [],
            preDeleteGroupingNote: nil,
            restoredRelativeNames: Set((store.state.photosById[first]?.files ?? []).map(\.relativeName)),
            newRevision: restoredRevision)
        switch trashRestoreBuilder.build(restoreInput) {
        case .ready(let restored):
            let restoredPhoto = restored.photosById[first]
            let originalPhoto = store.state.photosById[first]
            log.expect(restored.snapshot.manifestRevision == restoredRevision
                       && restored.snapshot.days == snapshot.days
                       && restored.reviews.photo(first).disposition == .pending
                       && restored.remainingPhotos == 2,
                       "放回原处构造恢复原分组并将放回照片恢复待选")
            log.expect(restoredPhoto?.captured == originalPhoto?.captured
                       && restoredPhoto?.captured.source != .missing
                       && restoredPhoto?.files.allSatisfy { $0.pixelWidth > 0 && $0.pixelHeight > 0 } == true,
                       "放回原处构造保留拍摄时间与原图尺寸属性")
        case .invalid(let message):
            log.fail("放回原处构造失败：\(message)")
        }
    }

    private static func verifyTrashRestoreService(_ run: checkRun, _ log: checkRecorder) async throws {
        let base = try run.workDirectory("restore-service")
        let rootURL = base.appendingPathComponent("root", isDirectory: true)
        let trashURL = base.appendingPathComponent("trash", isDirectory: true)
        try checkRun.makeDirectory(rootURL)
        try checkRun.makeDirectory(trashURL)
        let aOriginal = rootURL.appendingPathComponent("restoreA.JPG")
        let bOriginal = rootURL.appendingPathComponent("restoreB.RW2")
        let aTrash = trashURL.appendingPathComponent("restoreA.JPG")
        let bTrash = trashURL.appendingPathComponent("restoreB.RW2")
        try Data("restored-a".utf8).write(to: aTrash)
        try Data("restored-b".utf8).write(to: bTrash)
        try Data("existing-b".utf8).write(to: bOriginal)
        let root = try verifiedFile.inspectRoot(rootURL)
        let request = trashRestoreRequest(operationId: UUID(), libraryId: "restore-check", root: root,
                                          manifestRevision: UUID(), targets: [
            trashRestoreTarget(photoId: "a", displayName: "restoreA.JPG", relativeName: "restoreA.JPG",
                               originalURL: aOriginal, trashedURL: aTrash),
            trashRestoreTarget(photoId: "b", displayName: "restoreB.RW2", relativeName: "restoreB.RW2",
                               originalURL: bOriginal, trashedURL: bTrash),
        ], control: trashOperationControl())
        let outcome = await trashFileService.restore(request) { _ in }
        let aAfter = try? Data(contentsOf: aOriginal)
        let bAfter = try? Data(contentsOf: bOriginal)
        var bFailed = false
        if case .failed = outcome.files.last?.status { bFailed = true }
        log.expect(outcome.restoredRelativeNames == ["restoreA.JPG"]
                   && outcome.files.first?.status == .restored
                   && bFailed
                   && aAfter == Data("restored-a".utf8)
                   && !FileManager.default.fileExists(atPath: aTrash.path)
                   && bAfter == Data("existing-b".utf8)
                   && FileManager.default.fileExists(atPath: bTrash.path),
                   "放回原处移动可用文件、拒绝覆盖已存在目标并保留失败文件")
    }

    private static func projectedSelection(library: acceptedLibrary, snapshot: groupingSnapshot,
                                           store: appStore, first: String, second: String,
                                           firstState: photoReviewState) throws -> trashPublishPlan {
        guard let firstPhoto = store.state.photosById[first],
              let secondPhoto = store.state.photosById[second] else {
            throw checkError.step("投影缺少样本照片")
        }
        let moved = Set(firstPhoto.files.filter { $0.kind == .jpeg }.map(\.relativeName)
                        + secondPhoto.files.map(\.relativeName))
        guard let raw = firstPhoto.files.first(where: { $0.kind == .raw }) else {
            throw checkError.step("投影缺少 RAW 配对文件")
        }
        let newPhotoId = stableIdentity.photo(libraryId: library.manifest.libraryId, names: [raw.relativeName])
        let residual = photoAsset(id: newPhotoId, libraryId: library.manifest.libraryId,
                                  displayName: raw.relativeName, files: [raw],
                                  captured: firstPhoto.captured, sample: nil)
        let scanned = libraryManifest(libraryId: library.manifest.libraryId, name: library.manifest.name,
                                      root: library.manifest.root, sampleId: library.manifest.sampleId,
                                      timeZone: library.manifest.timeZone, photos: [residual],
                                      warnings: [])
        var reviews = store.state.reviews
        reviews.photos[first] = firstState
        let input = trashPublishInput(operationId: UUID(), manifestId: UUID(),
                                      libraryId: library.manifest.libraryId, oldRevision: library.revision,
                                      oldRoot: library.manifest.root!, oldManifest: library.manifest,
                                      oldPhotosById: store.state.photosById, oldSnapshot: snapshot,
                                      oldReviews: reviews, scannedManifest: scanned,
                                      movedRelativeNames: moved, newRevision: UUID())
        return trashSelectionBuilder.build(input)
    }
}
