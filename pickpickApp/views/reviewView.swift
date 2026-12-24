// version: 1.1
// author: wilbur
// decription: 组内单图挑选、双图对比与完成缓冲页

import AppKit
import Foundation
import SwiftUI

struct reviewView: View {
    let store: any appController
    let metrics: windowMetrics

    init(store: any appController, metrics: windowMetrics) {
        self.store = store
        self.metrics = metrics
    }

    var body: some View {
        let state = store.state
        if let group = state.group {
            VStack(spacing: 0) {
                reviewHeader(store: store, metrics: metrics, group: group, buffer: state.route == .buffer)
                if state.route == .buffer {
                    reviewBuffer(store: store, metrics: metrics, group: group)
                } else if state.isComparing {
                    reviewCompare(store: store, metrics: metrics, group: group)
                } else if let id = state.pendingIds.first {
                    reviewSingle(store: store, metrics: metrics, id: id)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.surface)
        }
    }
}

private func reviewTitle(_ group: reviewGroup, day: dayGrouping?) -> String {
    guard group.kind == .similar else { return "正常照片" }
    let index = day?.similarGroups.firstIndex { $0.id == group.id } ?? 0
    return "相似组 \(String(format: "%02d", index + 1))"
}

private func reviewPosition(_ group: reviewGroup, _ counts: reviewCounts) -> String {
    group.kind == .similar ? "剩余 \(counts.pending) 张" : "\(min(counts.processed + 1, counts.total)) / \(counts.total)"
}

private struct reviewHeader: View {
    let store: any appController
    let metrics: windowMetrics
    let group: reviewGroup
    let buffer: Bool

    var body: some View {
        let state = store.state
        let counts = state.reviews.counts(for: group.memberIds)
        HStack(spacing: 16) {
            viewerButton(look: .quiet) {
                store.send(.back)
            } label: { _ in
                HStack(spacing: 8) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16))
                    Text("返回分组")
                }
                .frame(height: 34)
            }
            .padding(.leading, -8)
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 13) {
                Text(reviewTitle(group, day: state.day))
                    .font(.system(size: 15, weight: .medium))
                Rectangle()
                    .fill(viewerColor(0xCCD1D9))
                    .frame(width: 1, height: 14)
                Text(reviewPosition(group, counts))
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondary)
                    .monospacedDigit()
            }
            .fixedSize()

            HStack(spacing: 12) {
                viewerButton(isEnabled: state.canUndo, look: .undo) {
                    store.send(.undo)
                } label: { _ in
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 15))
                        Text("撤回")
                        viewerKeycap(text: "⌘ Z", size: 11)
                    }
                    .frame(height: 34)
                }
                if !buffer {
                    viewerHelpButton(store: store, showsLabel: !metrics.narrow)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, metrics.narrow ? 15 : 20)
        .frame(height: metrics.headerHeight)
        .background(theme.surface)
        .overlay(alignment: .bottom) {
            ZStack(alignment: .bottomLeading) {
                theme.divider
                    .frame(height: 1)
                theme.accent
                    .frame(height: 2)
                    .scaleEffect(x: counts.fraction, y: 1, anchor: .leading)
                    .offset(y: 1)
            }
        }
    }
}

private struct reviewDecisionButton<Label: View>: View {
    let store: any appController
    let decision: reviewDecision
    let tint: viewerDecisionTint
    let width: CGFloat?
    let tip: String
    @ViewBuilder let label: (Color) -> Label

    var body: some View {
        viewerButton(look: .decision(tint)) {
            store.send(.decide(decision))
        } label: { colors in
            label(colors.icon)
                .frame(minWidth: 143, minHeight: 44)
        }
        .frame(width: width)
        .help(tip)
    }
}

private func reviewBothIcon(_ color: Color) -> some View {
    ZStack {
        Image(systemName: "checkmark")
            .font(.system(size: 12, weight: .semibold))
            .offset(x: -4, y: -2)
        Image(systemName: "checkmark")
            .font(.system(size: 12, weight: .semibold))
            .offset(x: 4, y: 2)
    }
    .foregroundStyle(color)
    .frame(width: 20, height: 16)
}

private struct reviewSingle: View {
    let store: any appController
    let metrics: windowMetrics
    let id: String

    var body: some View {
        let state = store.state
        let photo = state.photosById[id]
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 14) {
                        Text(photo?.displayName ?? id)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(photo?.displayName ?? id)
                        if state.residualPhotoIds.contains(id) {
                            Text("配对仅剩一个文件，待核对")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(theme.delete)
                                .fixedSize()
                        }
                        if state.reviews.photo(id).liked {
                            Image(systemName: "heart.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(theme.like)
                        }
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(viewerColor(0x3E4754))
                    displaySourceBadge(store: store, photoId: id, role: .single, source: state.viewer.source)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                viewerTools(store: store, paired: photo?.isPaired == true,
                            source: state.viewer.source, zoom: state.viewer.zoom,
                            fixedLabel: photo?.fixedSourceLabel)
                    .fixedSize()

                HStack(spacing: 6) {
                    if let captured = photo?.captured, captured.source != .missing {
                        Text(captured.dayKey)
                        Text(captured.clock)
                    } else {
                        Text("日期未知")
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
                .monospacedDigit()
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, metrics.narrow ? 14 : 22)
            .frame(minHeight: 48)
            .background(viewerColor(0xFAFBFC))
            .overlay(alignment: .bottom) {
                theme.divider.frame(height: 1)
            }

            photoCanvas(store: store, photoId: id, role: .single, rotation: state.reviews.photo(id).rotation)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.canvas)

            HStack(spacing: 14) {
                reviewDecisionButton(store: store, decision: .delete, tint: .delete, width: 232,
                                     tip: "只标记待删除，不会移动或修改原片") { icon in
                    HStack(spacing: 10) {
                        Image(systemName: "trash")
                            .foregroundStyle(icon)
                        Text("标记待删除")
                            .fixedSize()
                        HStack(spacing: 4) {
                            viewerKeycap(text: "←")
                            viewerKeycap(text: "A")
                        }
                        .padding(.leading, 6)
                    }
                }
                reviewDecisionButton(store: store, decision: .likeAndKeep, tint: .like, width: 232,
                                     tip: "喜欢并保留") { icon in
                    HStack(spacing: 8) {
                        Image(systemName: "heart")
                            .foregroundStyle(icon)
                        Text("喜欢并保留")
                            .fixedSize()
                        viewerKeycap(text: "空格")
                    }
                }
                reviewDecisionButton(store: store, decision: .keep, tint: .keep, width: 232,
                                     tip: "保留") { icon in
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark")
                            .foregroundStyle(icon)
                        Text("保留")
                        HStack(spacing: 4) {
                            viewerKeycap(text: "D")
                            viewerKeycap(text: "→")
                        }
                        .padding(.leading, 6)
                    }
                }
            }
            .padding(.top, metrics.short ? 12 : 19)
            .padding(.horizontal, 16)
            .overlay(alignment: .top) {
                theme.divider.frame(height: 1)
            }

            HStack(spacing: 14) {
                Text("双指左滑 · 只标记待删除")
                    .frame(width: 232)
                Text("双指双击")
                    .frame(width: 232)
                Text("双指右滑")
                    .frame(width: 232)
            }
            .font(.system(size: 12))
            .tracking(0.7)
            .foregroundStyle(theme.secondary)
            .padding(.top, metrics.short ? 7 : 9)
            .padding(.bottom, metrics.short ? 10 : 16)
        }
    }
}

private struct reviewCompare: View {
    let store: any appController
    let metrics: windowMetrics
    let group: reviewGroup

    var body: some View {
        let state = store.state
        let ids = Array(state.pendingIds.prefix(2))
        let rotation = state.reviews.group(group.id).rotation
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                viewerTools(store: store, paired: ids.contains { state.photosById[$0]?.isPaired == true },
                            source: state.viewer.source, zoom: state.viewer.zoom)
                    .fixedSize()
            }
            .frame(maxWidth: .infinity, minHeight: 40)
            .padding(.horizontal, metrics.narrow ? 14 : 22)
            .background(viewerColor(0xFAFBFC))
            .overlay(alignment: .bottom) {
                theme.divider.frame(height: 1)
            }

            if ids.count == 2 {
                HStack(spacing: 1) {
                    pane(state, id: ids[0], side: 0, rotation: rotation)
                    pane(state, id: ids[1], side: 1, rotation: rotation)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(viewerColor(0xC6CBD3))
            }

            HStack(spacing: 14) {
                reviewDecisionButton(store: store, decision: .keepLeft, tint: .keep, width: nil,
                                     tip: "保留左侧照片") { _ in
                    HStack(spacing: 10) {
                        viewerKeycap(text: "←")
                        Text("保留左侧")
                    }
                }
                reviewDecisionButton(store: store, decision: .keepBoth, tint: .keep, width: nil,
                                     tip: "两张都保留") { icon in
                    HStack(spacing: 10) {
                        reviewBothIcon(icon)
                        Text("两张都保留")
                    }
                }
                reviewDecisionButton(store: store, decision: .deleteBoth, tint: .delete, width: nil,
                                     tip: "只标记待删除，不会移动或修改原片") { icon in
                    HStack(spacing: 10) {
                        Image(systemName: "trash")
                            .foregroundStyle(icon)
                        Text("两张都标记待删除")
                    }
                }
                reviewDecisionButton(store: store, decision: .keepRight, tint: .keep, width: nil,
                                     tip: "保留右侧照片") { _ in
                    HStack(spacing: 10) {
                        Text("保留右侧")
                        viewerKeycap(text: "→")
                    }
                }
            }
            .padding(.top, metrics.short ? 12 : 19)
            .padding(.horizontal, 16)
            .overlay(alignment: .top) {
                theme.divider.frame(height: 1)
            }

            Text(state.pendingIds.count > 2 ? "选中的照片会继续与下一张比较" : "当前为本组最后两张")
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
                .frame(maxWidth: .infinity)
                .padding(.top, metrics.short ? 7 : 9)
                .padding(.bottom, metrics.short ? 10 : 16)
        }
    }

    private func pane(_ state: appState, id: String, side: Int, rotation: Int) -> some View {
        let photo = state.photosById[id]
        return VStack(spacing: 0) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 10) {
                        Text(photo?.displayName ?? id)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(photo?.displayName ?? id)
                        if let captured = photo?.captured, captured.source != .missing {
                            Text(captured.clock)
                                .font(.system(size: 12))
                                .foregroundStyle(theme.secondary)
                                .monospacedDigit()
                                .fixedSize()
                        } else {
                            Text("日期未知")
                                .font(.system(size: 12))
                                .foregroundStyle(theme.secondary)
                                .fixedSize()
                        }
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(viewerColor(0x3E4754))
                    displaySourceBadge(store: store, photoId: id, role: .comparison,
                                       source: state.viewer.source)
                }
                Spacer(minLength: 0)
                viewerButton(look: .paneDelete) {
                    store.send(.decide(side == 0 ? .keepRight : .keepLeft))
                } label: { colors in
                    Image(systemName: "trash")
                        .font(.system(size: 14))
                        .foregroundStyle(colors.icon)
                        .frame(width: 34, height: 34)
                }
                .help(side == 0 ? "标记左侧照片待删除" : "标记右侧照片待删除")
                .accessibilityLabel(side == 0 ? "标记左侧照片待删除" : "标记右侧照片待删除")
            }
            .padding(.leading, 20)
            .padding(.trailing, 14)
            .frame(minHeight: 43)
            .background(theme.surface)

            photoCanvas(store: store, photoId: id, role: .comparison, rotation: rotation)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.canvas)
    }
}

private struct reviewSummary: View {
    let counts: reviewCounts
    let spacing: CGFloat

    var body: some View {
        HStack(spacing: spacing) {
            item("checkmark", theme.keep, "保留", counts.kept)
            item("heart", theme.like, "喜欢", counts.liked)
            item("trash", theme.delete, "待删除", counts.deleted)
        }
        .font(.system(size: 13))
        .foregroundStyle(viewerColor(0x495463))
        .monospacedDigit()
    }

    private func item(_ symbol: String, _ color: Color, _ title: String, _ value: Int) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle(color)
            Text("\(title) \(value)")
        }
    }
}

private struct reviewBuffer: View {
    let store: any appController
    let metrics: windowMetrics
    let group: reviewGroup

    var body: some View {
        let state = store.state
        let counts = state.reviews.counts(for: group.memberIds)
        let last = state.reviews.group(group.id).history.last
        let autoKept = last.flatMap { $0.changes.count == 3 ? $0.autoKept : nil }
        VStack(spacing: 18) {
            VStack(spacing: 0) {
                Text("本组已选完")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(theme.text)
                    .opacity(0.86)
                reviewSummary(counts: counts, spacing: metrics.narrow ? 10 : 20)
                    .padding(.top, 15)
                    .padding(.bottom, 30)
                    .opacity(0.86)
                if let autoKept {
                    Text("已自动保留最后一张 \(state.photosById[autoKept]?.displayName ?? autoKept)")
                        .font(.system(size: 13))
                        .padding(.vertical, 10)
                }
                HStack(spacing: 3) {
                    Text("按")
                    viewerKeycap(text: "⌘ Z")
                        .opacity(0.86)
                    Text("撤回，点击空白处或按其他键返回分组")
                }
                .font(.system(size: 13))
                .padding(.vertical, 10)
            }
        }
        .foregroundStyle(theme.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.background)
        .overlay {
            bufferClickSurface {
                guard store.state.route == .buffer else { return }
                store.send(.back)
            }
        }
    }
}

private struct bufferClickSurface: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> bufferClickView {
        bufferClickView()
    }

    func updateNSView(_ view: bufferClickView, context: Context) {
        view.action = action
    }
}

private final class bufferClickView: NSView {
    var action: (() -> Void)?
    private var pressed = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        pressed = event.clickCount == 1
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        guard pressed, event.clickCount == 1, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        action?()
    }
}
