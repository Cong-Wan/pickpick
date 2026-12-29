// version: 1.3
// author: wilbur
// decription: 当日待删除清单、逐张及按所选取消删除标记复原、确认与执行弹窗内容

import SwiftUI

struct trashManifestView: View {
    let store: any appController
    let metrics: windowMetrics

    private var cardWidth: CGFloat { min(820, metrics.size.width * 0.92) }
    private var maxHeight: CGFloat { metrics.size.height * 0.9 }

    var body: some View {
        if let trash = store.state.trash, case .trashManifest = store.state.dialog {
            let manifest = trash.manifest
            let selected = trash.selectedIds
            VStack(alignment: .leading, spacing: 0) {
                header(manifest)
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 16) {
                        info(manifest)
                        if !manifest.conflicts.isEmpty {
                            conflicts(manifest)
                        }
                        if manifest.candidates.isEmpty {
                            emptyCandidates()
                        } else {
                            ForEach(manifest.groups) { group in
                                groupBlock(group, manifest: manifest, selected: selected)
                            }
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 18)
                }
                footer(manifest, selected: selected)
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

    private func header(_ manifest: trashManifest) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("待删除照片清单")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(theme.text)
                Text(manifest.directoryName)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(manifest.directoryPath)
            }
            Spacer(minLength: 0)
            viewerButton(look: .dialogClose) {
                store.send(.dismissDialog)
            } label: { _ in
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 28, height: 28)
            }
            .help("关闭")
            .accessibilityLabel("关闭")
        }
        .padding(.horizontal, 24)
        .padding(.top, 22)
        .padding(.bottom, 14)
    }

    private func info(_ manifest: trashManifest) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(dateText(manifest.dayKey))
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(theme.text)
            Text(manifest.directoryPath)
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(manifest.directoryPath)
            Text("只列当前日期已标记待删除的照片；JPG 与 RAW 成对选择、整体移入，使用清单中的配对关系。")
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
                .padding(.top, 2)
            if !store.state.trashEnabled {
                Text("当前已关闭真实移动能力，仅可浏览清单、标记与撤回；提交后会显示未移动的结果核对。")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.delete)
                    .padding(.top, 2)
            }
        }
    }

    private func sectionHeader(_ title: String, detail: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.text)
            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
        }
    }

    private func conflicts(_ manifest: trashManifest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("喜欢冲突", detail: "\(manifest.conflicts.count) 张 · 禁选，需先处理")
            ForEach(manifest.conflicts) { candidate in
                HStack(alignment: .top, spacing: 12) {
                    photoThumbnail(store: store, photoId: candidate.photoId)
                        .frame(width: 54, height: 54)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(candidate.displayName)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(theme.text)
                                .lineLimit(1)
                            Text("喜欢 + 待删除")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(theme.like)
                        }
                        Text("\(candidate.groupTitle) · 共 \(candidate.fileCount) 个文件")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.secondary)
                        filesLine(candidate)
                        HStack(spacing: 10) {
                            viewerButton(look: .secondary) {
                                store.send(.trashClearConflictMark(candidate.photoId))
                            } label: { _ in
                                Text("取消删除标记")
                            }
                            viewerButton(look: .secondary) {
                                store.send(.trashReturnToPreview(candidate.photoId))
                            } label: { _ in
                                Text("返回预览核对")
                            }
                        }
                        .padding(.top, 2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(theme.background))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(viewerColor(0xE8B5C4), lineWidth: 1))
            }
        }
    }

    private func emptyCandidates() -> some View {
        Text("当前日期没有可移入废纸篓的待删除照片。")
            .font(.system(size: 13))
            .foregroundStyle(theme.secondary)
            .frame(maxWidth: .infinity)
            .padding(24)
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(theme.divider, style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
    }

    private func groupBlock(_ group: trashGroupEntry, manifest: trashManifest,
                            selected: Set<String>) -> some View {
        let ids = group.photoIds.filter { manifest.selectableIds.contains($0) }
        let selectedInGroup = ids.filter { selected.contains($0) }
        let allSelected = !ids.isEmpty && selectedInGroup.count == ids.count
        let someSelected = !selectedInGroup.isEmpty && !allSelected
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    store.send(.toggleTrashGroup(group.id))
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: allSelected ? "checkmark.square.fill"
                              : (someSelected ? "minus.square.fill" : "square"))
                            .font(.system(size: 16))
                            .foregroundStyle(allSelected || someSelected ? theme.accent : theme.secondary)
                        Text(group.title)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(theme.text)
                        Text(group.completed ? "已完成" : "未完成")
                            .font(.system(size: 12))
                            .foregroundStyle(group.completed ? theme.keep : theme.secondary)
                        Text(group.completed ? "\(ids.count) 张待删除" : "仅列已标记待删除的 \(ids.count) 张")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(ids.isEmpty)
                Spacer(minLength: 0)
                Text("按组选择")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondary)
            }
            ForEach(ids.compactMap { manifest.candidate($0) }) { candidate in
                candidateRow(candidate, selected: selected.contains(candidate.photoId))
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(theme.divider, lineWidth: 1))
    }

    private func candidateRow(_ candidate: trashCandidate, selected: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Button {
                store.send(.toggleTrashPhoto(candidate.photoId))
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: selected ? "checkmark.square.fill" : "square")
                        .font(.system(size: 17))
                        .foregroundStyle(selected ? theme.accent : theme.secondary)
                        .frame(width: 24, height: 24)
                    photoThumbnail(store: store, photoId: candidate.photoId)
                        .frame(width: 54, height: 54)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(candidate.displayName)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(theme.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(candidate.isPaired ? "成对 · \(candidate.fileCount) 个文件" : "单文件")
                                .font(.system(size: 11))
                                .foregroundStyle(theme.secondary)
                            if candidate.isResidual {
                                Text("配对仅剩一个文件，待核对")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(theme.delete)
                            }
                        }
                        filesLine(candidate)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(selected ? "取消选择 \(candidate.displayName)" : "选择 \(candidate.displayName)")
            viewerButton(look: .quiet) {
                store.send(.trashClearDeleteMark(candidate.photoId))
            } label: { _ in
                HStack(spacing: 6) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 13))
                    Text("取消删除标记")
                        .font(.system(size: 12, weight: .medium))
                }
                .frame(height: 28)
                .padding(.horizontal, 6)
            }
            .help("取消删除标记，恢复为待处理")
            .accessibilityLabel("取消 \(candidate.displayName) 的删除标记")
            .padding(.top, 6)
            .padding(.trailing, 4)
        }
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(selected ? theme.selected : Color.clear))
    }

    private func filesLine(_ candidate: trashCandidate) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(candidate.files, id: \.relativeName) { file in
                HStack(spacing: 6) {
                    Text(fileKindName(file.kind))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(theme.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(theme.background, in: RoundedRectangle(cornerRadius: 3))
                    Text(file.relativeName)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }

    private func footer(_ manifest: trashManifest, selected: Set<String>) -> some View {
        let selectedCandidates = manifest.selectedCandidates(selected)
        let fileCount = manifest.selectedFileCount(selected)
        return VStack(spacing: 10) {
            HStack(spacing: 12) {
                Text("已选 \(selectedCandidates.count) 张照片，共 \(fileCount) 个文件")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.text)
                    .monospacedDigit()
                Spacer(minLength: 0)
                if !store.state.trashEnabled {
                    Text("移入废纸篓已关闭")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.delete)
                }
            }
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                trashActionButton(store: store, action: .dismissDialog, title: "取消", prominent: false)
                trashActionButton(store: store, action: .trashClearSelectedMarks, title: "取消删除标记",
                                  prominent: false, enabled: !selectedCandidates.isEmpty)
                trashActionButton(store: store, action: .trashRequestConfirm, title: "核对移入废纸篓…",
                                  prominent: true, enabled: !selectedCandidates.isEmpty)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 14)
        .padding(.bottom, 20)
        .overlay(alignment: .top) {
            Rectangle().fill(theme.divider).frame(height: 1)
        }
    }
}

struct trashConfirmView: View {
    let store: any appController
    let metrics: windowMetrics

    private var cardWidth: CGFloat { min(520, metrics.size.width * 0.92) }

    var body: some View {
        if let trash = store.state.trash, trash.phase == .confirm {
            let manifest = trash.manifest
            let selected = manifest.selectedCandidates(trash.selectedIds)
            let fileCount = manifest.selectedFileCount(trash.selectedIds)
            let enabled = !selected.isEmpty
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    galleryGlyph("trash", size: 22, weight: .medium)
                        .foregroundStyle(theme.delete)
                    Text("确认移入废纸篓")
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundStyle(theme.text)
                    Spacer(minLength: 0)
                    viewerButton(look: .dialogClose) {
                        store.send(.dismissDialog)
                    } label: { _ in
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .medium))
                            .frame(width: 28, height: 28)
                    }
                    .help("取消")
                    .accessibilityLabel("取消")
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(dateText(manifest.dayKey))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(theme.text)
                    Text(manifest.directoryPath)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(manifest.directoryPath)
                    Text("已选 \(selected.count) 张照片，共 \(fileCount) 个文件")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.text)
                        .monospacedDigit()
                        .padding(.top, 6)
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(selected) { candidate in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(candidate.displayName)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(theme.text)
                                        .lineLimit(1)
                                    Text(candidate.files.map(\.relativeName).joined(separator: "、"))
                                        .font(.system(size: 12))
                                        .foregroundStyle(theme.secondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 150)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(theme.background))
                    Text("只调用系统废纸篓，不会永久删除；已移入的文件可在结果页使用“放回原处”移回原位置，也可在系统废纸篓中恢复。")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondary)
                        .padding(.top, 2)
                    Text("应用内撤回只处理未提交的删除标记；结果页的“放回原处”用于移回已经移入废纸篓的文件。")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondary)
                    if !store.state.trashEnabled {
                        Text("当前已关闭真实移动能力，提交后不会移动任何文件，并显示结果核对。")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(theme.delete)
                    }
                }
                .padding(.top, 16)
                HStack(spacing: 10) {
                    Spacer(minLength: 0)
                    trashActionButton(store: store, action: .trashBackToManifest, title: "取消", prominent: false)
                    trashActionButton(store: store, action: .trashConfirmSubmit,
                                      title: "将 \(fileCount) 个文件移入废纸篓",
                                      prominent: true, enabled: enabled)
                }
                .padding(.top, 20)
            }
            .padding(24)
            .frame(width: cardWidth)
            .background(theme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.85), lineWidth: 1)
            }
            .shadow(color: viewerColor(0x192740, opacity: 0.2), radius: 40, x: 0, y: 24)
            .shadow(color: viewerColor(0x192740, opacity: 0.08), radius: 6, x: 0, y: 3)
        }
    }
}

struct trashExecutingView: View {
    let store: any appController
    let metrics: windowMetrics

    private var cardWidth: CGFloat { min(420, metrics.size.width * 0.86) }

    var body: some View {
        if let trash = store.state.trash {
            let progress = trash.progress
            VStack(spacing: 0) {
                galleryGlyph("trash", size: 38, weight: .light)
                    .foregroundStyle(theme.accent)
                Text(progress?.title ?? "正在移入废纸篓")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(theme.text)
                    .multilineTextAlignment(.center)
                    .padding(.top, 16)
                Text(progress?.detail ?? "正在后台串行处理")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 8)
                    .padding(.bottom, 20)
                galleryBar(fraction: progress?.fraction)
                HStack(spacing: 8) {
                    Text("已处理 \(progress?.completedFiles ?? 0) / \(progress?.totalFiles ?? 0) 个文件")
                    Spacer(minLength: 0)
                    if let fraction = progress?.fraction {
                        Text("\(Int((fraction * 100).rounded()))%")
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
                .padding(.top, 10)
                if trash.terminationRequested {
                    Text("已请求退出，将在当前配对完成后停止后续处理并记录结果。")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.delete)
                        .multilineTextAlignment(.center)
                        .padding(.top, 14)
                } else {
                    Text("请勿强制退出；正常退出会等待当前配对完成，关闭窗口不会中断本次操作。")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 14)
                }
            }
            .padding(26)
            .frame(width: cardWidth)
            .background(theme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.85), lineWidth: 1)
            }
            .shadow(color: viewerColor(0x192740, opacity: 0.2), radius: 40, x: 0, y: 24)
            .shadow(color: viewerColor(0x192740, opacity: 0.08), radius: 6, x: 0, y: 3)
        }
    }
}

func dateText(_ dayKey: String) -> String {
    dayKey.isEmpty ? "日期未知" : "\(libraryDayHeading(dayKey)) · \(dayKey)"
}

func fileKindName(_ kind: fileKind) -> String {
    switch kind {
    case .jpeg: return "JPG"
    case .raw: return "RAW"
    case .other: return "IMG"
    }
}

struct trashActionButton: View {
    let store: any appController
    let action: appAction
    let title: String
    var prominent = false
    var enabled = true
    @State private var hovering = false

    var body: some View {
        Button {
            store.send(action)
        } label: {
            Text(title)
                .font(.system(size: 14, weight: prominent ? .semibold : .medium))
                .foregroundStyle(prominent ? Color.white : theme.text)
                .frame(height: 38)
                .padding(.horizontal, 18)
                .background {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(prominent
                              ? (hovering ? galleryTint.primaryFillHover : theme.accent)
                              : (hovering ? theme.background : theme.surface))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(prominent ? galleryTint.primaryEdge
                                      : (hovering ? galleryTint.buttonEdgeHover : galleryTint.buttonEdge),
                                      lineWidth: 1)
                }
                .shadow(color: prominent ? galleryTint.primaryShadow : galleryTint.buttonShadow,
                        radius: prominent ? 4 : 1.5, x: 0, y: prominent ? 3 : 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.42)
        .onHover { hovering = $0 && enabled }
    }
}
