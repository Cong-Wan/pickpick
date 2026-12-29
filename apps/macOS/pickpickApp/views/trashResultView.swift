// version: 1.1
// author: wilbur
// decription: 移入废纸篓结果弹窗：已移入、未处理、失败、待核实、放回原处与恢复指引

import SwiftUI

struct trashResultView: View {
    let store: any appController
    let metrics: windowMetrics

    private var cardWidth: CGFloat { min(720, metrics.size.width * 0.92) }
    private var maxHeight: CGFloat { metrics.size.height * 0.9 }

    var body: some View {
        if let trash = store.state.trash, let result = trash.result {
            let restoring = trash.phase == .restoring
            let restore = trash.restoreResult
            VStack(alignment: .leading, spacing: 0) {
                header(result, restoring: restoring)
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 14) {
                        info(result, restore: restore)
                        if let restore {
                            restoreSummary(restore)
                        }
                        if restoring {
                            restoreProgress(trash.restoreProgress)
                        }
                        if restore?.libraryUpdated != true {
                            publishSummary(result)
                        }
                        resultSection("已移入废纸篓", symbol: "trash", files: result.movedFiles,
                                      emptyText: "没有文件被移入废纸篓")
                        if let restore {
                            restoreSection(restore)
                        }
                        resultSection("未处理", symbol: "clock", files: result.unprocessedFiles,
                                      emptyText: "没有未处理文件")
                        resultSection("失败", symbol: "exclamationmark.triangle", files: result.failedFiles,
                                      emptyText: "没有失败文件")
                        resultSection("待核实", symbol: "questionmark.circle", files: result.verificationFiles,
                                      emptyText: "没有待核实文件")
                        guidance(result)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 16)
                }
                footer(result, restore: restore, restoring: restoring)
            }
            .frame(width: cardWidth)
            .frame(maxHeight: maxHeight)
            .background(theme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.85), lineWidth: 1)
            }
            .shadow(color: viewerColor(0x192740, opacity: 0.2), radius: 40, x: 0, y: 24)
            .shadow(color: viewerColor(0x192740, opacity: 0.08), radius: 6, x: 0, y: 3)
            .frame(maxHeight: maxHeight)
        }
    }

    private func header(_ result: trashResult, restoring: Bool) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("移入废纸篓结果")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(theme.text)
                Text(dateText(result.dayKey))
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondary)
            }
            Spacer(minLength: 0)
            viewerButton(isEnabled: !restoring, look: .dialogClose) {
                store.send(.trashDismissResult)
            } label: { _ in
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 28, height: 28)
            }
            .help(restoring ? "正在放回原处" : "完成")
            .accessibilityLabel(restoring ? "正在放回原处" : "完成")
        }
        .padding(.horizontal, 24)
        .padding(.top, 22)
        .padding(.bottom, 12)
    }

    private func info(_ result: trashResult, restore: trashRestoreResult?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(result.directoryPath)
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(result.directoryPath)
            HStack(spacing: 14) {
                countBadge("已移入", result.movedFiles.count, color: theme.keep)
                if let restore {
                    countBadge("已放回", restore.restoredFiles.count, color: theme.accent)
                }
                countBadge("未处理", result.unprocessedFiles.count, color: theme.secondary)
                countBadge("失败", result.failedFiles.count, color: theme.delete)
                countBadge("待核实", result.verificationFiles.count, color: theme.delete)
            }
            if let preflight = result.preflightFailure {
                Text("操作前停止：\(preflight)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.delete)
                    .padding(.top, 4)
            }
            if result.stoppedForTermination {
                Text("应用退出前已完成当前配对并停止后续处理。")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.secondary)
                    .padding(.top, 4)
            }
        }
    }

    private func countBadge(_ title: String, _ count: Int, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text("\(title) \(count)")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.text)
                .monospacedDigit()
        }
    }

    private func restoreSummary(_ restore: trashRestoreResult) -> some View {
        let failed = !restore.failedFiles.isEmpty || !restore.skippedFiles.isEmpty
        let color = failed ? theme.delete : theme.keep
        return Text(restore.message)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(theme.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(theme.background))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(color.opacity(0.35), lineWidth: 1))
    }

    private func restoreProgress(_ progress: trashProgressState?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                galleryGlyph("arrow.uturn.backward", size: 14)
                    .foregroundStyle(theme.accent)
                Text(progress?.title ?? "正在放回原处")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.text)
                Spacer(minLength: 0)
                if let progress {
                    Text("\(progress.completedFiles) / \(progress.totalFiles)")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondary)
                        .monospacedDigit()
                }
            }
            galleryBar(fraction: progress?.fraction)
            Text(progress?.detail ?? "正在处理")
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
                .lineLimit(2)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(theme.background))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(theme.divider, lineWidth: 1))
    }

    private func publishSummary(_ result: trashResult) -> some View {
        let text: String
        let color: Color
        switch result.publish {
        case .notNeeded:
            if result.movedFiles.isEmpty {
                text = "未移动任何文件；原图库清单、缓存与选片历史保持不变。"
            } else {
                text = "未更新图库清单。"
            }
            color = theme.secondary
        case .deferredForTermination:
            text = "应用退出前停止后续处理；下次打开将重新扫描磁盘，以磁盘事实为准，不自动续做。"
            color = theme.secondary
        case .published(_, let remaining, let reused, let requiresReview, let residual, let empty):
            var parts: [String] = []
            if empty {
                parts.append("图库中的照片已全部移入废纸篓")
            } else if reused {
                parts.append("沿用上次分组，已排除移入废纸篓的照片；剩余 \(remaining) 张照片")
            } else {
                parts.append("已停止套用原分组，转入核对流程；剩余 \(remaining) 张照片")
            }
            if residual > 0 {
                parts.append("\(residual) 张照片配对仅剩一个文件，待核对")
            }
            if requiresReview && !empty {
                parts.append("请逐项核对剩余照片与选片决定")
            }
            text = parts.joined(separator: "；")
            color = requiresReview ? theme.delete : theme.secondary
        case .failed(let message):
            text = "图库清单未更新：\(message)"
            color = theme.delete
        }
        return Text(text)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(theme.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(theme.background))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(color.opacity(0.35), lineWidth: 1))
    }

    private func resultSection(_ title: String, symbol: String, files: [trashFileResult],
                               emptyText: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                galleryGlyph(symbol, size: 14)
                    .foregroundStyle(theme.secondary)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.text)
                Text("\(files.count)")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondary)
                    .monospacedDigit()
            }
            if files.isEmpty {
                Text(emptyText)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondary)
                    .padding(.leading, 21)
            } else {
                ForEach(files) { file in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.relativeName == file.displayName
                             ? file.relativeName : "\(file.displayName) · \(file.relativeName)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(theme.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(file.originalURL.path)
                            .font(.system(size: 11))
                            .foregroundStyle(theme.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(file.originalURL.path)
                        Text(statusText(file.status))
                            .font(.system(size: 12))
                            .foregroundStyle(statusColor(file.status))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(theme.background.opacity(0.7)))
                }
            }
        }
    }

    private func restoreSection(_ restore: trashRestoreResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                galleryGlyph("arrow.uturn.backward", size: 14)
                    .foregroundStyle(theme.secondary)
                Text("放回原处结果")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.text)
                Text("\(restore.restoredFiles.count) / \(restore.files.count)")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondary)
                    .monospacedDigit()
            }
            ForEach(restore.files) { file in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(file.displayName) · \(file.relativeName)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(file.originalURL.path)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(file.originalURL.path)
                    Text(restoreStatusText(file.status))
                        .font(.system(size: 12))
                        .foregroundStyle(restoreStatusColor(file.status))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(theme.background.opacity(0.7)))
            }
        }
    }

    private func guidance(_ result: trashResult) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("恢复指引")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.text)
            ForEach(Array(result.guidance.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .top, spacing: 6) {
                    Text("·")
                    Text(item)
                }
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(theme.background))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(theme.divider, lineWidth: 1))
    }

    private func statusText(_ status: trashFileStatus) -> String {
        switch status {
        case .moved(let url, let available):
            if available, let url {
                return "已移入废纸篓，移入位置：\(url.path)"
            }
            return "已移入废纸篓；系统未返回可用的移入位置，请在系统废纸篓中查找"
        case .unprocessed(let reason):
            return "未处理：\(reason)"
        case .failed(let message):
            return "失败：\(message)"
        case .needsVerification(let message):
            return "待核实：\(message)"
        }
    }

    private func statusColor(_ status: trashFileStatus) -> Color {
        switch status {
        case .moved: return theme.keep
        case .unprocessed: return theme.secondary
        case .failed, .needsVerification: return theme.delete
        }
    }

    private func restoreStatusText(_ status: trashRestoreFileStatus) -> String {
        switch status {
        case .restored: return "已放回原处"
        case .skipped(let reason): return "未放回：\(reason)"
        case .failed(let message): return "失败：\(message)"
        }
    }

    private func restoreStatusColor(_ status: trashRestoreFileStatus) -> Color {
        switch status {
        case .restored: return theme.keep
        case .skipped: return theme.secondary
        case .failed: return theme.delete
        }
    }

    private func canRestore(_ result: trashResult, _ restore: trashRestoreResult?) -> Bool {
        if restore?.allRestored == true { return false }
        return result.movedFiles.contains { file in
            if case .moved(let url, let available) = file.status { return available && url != nil }
            return false
        }
    }

    private func footer(_ result: trashResult, restore: trashRestoreResult?, restoring: Bool) -> some View {
        let available = canRestore(result, restore)
        let restoredAll = restore?.allRestored == true
        return HStack(spacing: 10) {
            Spacer(minLength: 0)
            if !result.movedFiles.isEmpty {
                trashActionButton(store: store, action: .trashRestoreFiles,
                                  title: restoredAll ? "已放回原处" : "放回原处",
                                  prominent: false, enabled: available && !restoring)
            }
            if result.requiresReview || result.residualCount > 0 {
                trashActionButton(store: store, action: .trashReturnToPreview(nil),
                                  title: "返回预览核对", prominent: false, enabled: !restoring)
            }
            trashActionButton(store: store, action: .trashDismissResult, title: "完成", prominent: true,
                              enabled: !restoring)
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
        .padding(.bottom, 20)
        .overlay(alignment: .top) {
            Rectangle().fill(theme.divider).frame(height: 1)
        }
    }
}
