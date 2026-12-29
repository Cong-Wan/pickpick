// version: 1.1
// author: wilbur
// decription: 日期页的正常组与相似组卡片，含拼图、张数、时间范围、开始状态和组内进度

import SwiftUI

struct groupCardView: View {
    let store: any appController
    let metrics: windowMetrics
    let group: reviewGroup
    let title: String
    let timeRange: String?
    let cardWidth: CGFloat
    @Environment(\.displayScale) private var displayScale
    @State private var hovering = false

    private var similar: Bool { group.kind == .similar }
    private var collageHeight: CGFloat {
        min(max(150, metrics.size.height * 0.21), 208)
    }

    var body: some View {
        Button {
            store.send(.openGroup(group.groupId))
        } label: {
            content
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    @MainActor
    private var content: some View {
        let counts = store.state.reviews.counts(for: group.memberIds)
        return VStack(spacing: 0) {
            if similar {
                let covers = store.state.reviews.coverIds(for: group)
                collage(covers, width: cardWidth)
                info(counts)
            } else {
                normalRibbon()
                normalInfo(counts)
            }
        }
        .frame(maxWidth: .infinity)
        .background(theme.surface)
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
            .strokeBorder(hovering ? galleryTint.cardEdgeHover : theme.divider, lineWidth: 1))
        .overlay(alignment: .bottom) {
            if counts.processed > 0 {
                galleryBar(fraction: counts.fraction, height: 3)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .shadow(color: hovering ? galleryTint.cardShadow : Color.clear, radius: 8, x: 0, y: 5)
        .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
    }

    @MainActor
    private func collage(_ ids: [String], width: CGFloat) -> some View {
        let height = collageHeight
        return ZStack(alignment: .topLeading) {
            if similar, ids.count >= 3 {
                let right = (width - 2) / 3
                HStack(spacing: 2) {
                    photoThumbnail(store: store, photoId: ids[0])
                        .frame(width: width - 2 - right, height: height)
                    VStack(spacing: 2) {
                        ForEach(ids.dropFirst().prefix(2), id: \.self) { id in
                            photoThumbnail(store: store, photoId: id)
                                .frame(width: right, height: (height - 2) / 2)
                        }
                    }
                }
            } else {
                let cell = (width - 2 * CGFloat(max(ids.count - 1, 0))) / CGFloat(max(ids.count, 1))
                HStack(spacing: 2) {
                    ForEach(ids, id: \.self) { id in
                        photoThumbnail(store: store, photoId: id)
                            .frame(width: cell, height: height)
                    }
                }
            }
            countBadge
                .padding(.top, 12)
                .padding(.leading, 12)
        }
        .frame(width: width, height: height)
        .background(theme.background)
        .clipped()
    }

    @MainActor
    private func normalRibbon() -> some View {
        let height = normalCardRibbonHeight(windowHeight: metrics.size.height)
        let columns = normalCardColumnCount(cardWidth: cardWidth, memberCount: group.memberIds.count)
        let ids = normalCardSampleIds(group.memberIds, columnCount: columns)
        let widths = normalCardCellWidths(cardWidth: cardWidth, columnCount: ids.count, scale: displayScale)
        return ZStack(alignment: .topLeading) {
            if ids.isEmpty {
                theme.background
            } else {
                HStack(spacing: 2) {
                    ForEach(ids.indices, id: \.self) { index in
                        photoThumbnail(store: store, photoId: ids[index], sparseFill: true)
                            .frame(width: widths[index], height: height)
                    }
                }
                .frame(width: cardWidth, height: height, alignment: .leading)
            }
            countBadge
                .padding(.top, 12)
                .padding(.leading, 12)
        }
        .frame(width: cardWidth, height: height)
        .background(theme.background)
        .clipped()
    }

    private var normalTitle: some View {
        Text(title)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(theme.text)
    }

    private func normalTime(_ range: String) -> some View {
        Text(range)
            .font(.system(size: metrics.narrow ? 11 : 12))
            .foregroundStyle(theme.secondary)
    }

    private func normalState(_ counts: reviewCounts) -> some View {
        HStack(spacing: 5) {
            Text(stateLabel(counts))
            galleryGlyph(counts.pending == 0 ? "checkmark" : "chevron.right", size: 15, weight: .medium)
        }
        .font(.system(size: 13))
        .foregroundStyle(counts.pending == 0 ? theme.keep : theme.accent)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func normalInfoSingleLine(_ counts: reviewCounts) -> some View {
        HStack(spacing: 8) {
            normalTitle
            if let timeRange { normalTime(timeRange) }
            Spacer(minLength: 8)
            normalState(counts)
        }
    }

    private func normalInfoStacked(_ counts: reviewCounts) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                normalTitle
                Spacer(minLength: 8)
                normalState(counts)
            }
            if let timeRange { normalTime(timeRange) }
        }
    }

    private func normalInfo(_ counts: reviewCounts) -> some View {
        ViewThatFits(in: .horizontal) {
            normalInfoSingleLine(counts)
            normalInfoStacked(counts)
        }
        .padding(.horizontal, metrics.narrow ? 14 : 24)
        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
    }

    private var countBadge: some View {
        HStack(spacing: 5) {
            galleryGlyph(similar ? "square.on.square" : "photo", size: 14)
            Text("\(group.memberIds.count) 张")
        }
        .font(.system(size: 12))
        .foregroundStyle(Color.white)
        .padding(.horizontal, 9)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(galleryTint.badgeFill))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(galleryTint.badgeEdge, lineWidth: 1))
    }

    private func info(_ counts: reviewCounts) -> some View {
        HStack(spacing: metrics.narrow ? 6 : 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(theme.text)
                if let timeRange {
                    Text(timeRange)
                        .font(.system(size: metrics.narrow ? 11 : 12))
                        .foregroundStyle(theme.secondary)
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 5) {
                Text(stateLabel(counts))
                galleryGlyph(counts.pending == 0 ? "checkmark" : "chevron.right", size: 15, weight: .medium)
            }
            .font(.system(size: 13))
            .foregroundStyle(counts.pending == 0 ? theme.keep : theme.accent)
        }
        .padding(.horizontal, similar ? (metrics.short ? 14 : 17) : (metrics.narrow ? 14 : 24))
        .padding(.vertical, similar ? (metrics.short ? 12 : 15) : (metrics.narrow ? 10 : 16))
        .frame(maxWidth: .infinity)
    }

    private func stateLabel(_ counts: reviewCounts) -> String {
        if counts.total > 0, counts.pending == 0 { return "已完成" }
        if counts.processed > 0 { return "继续挑选" }
        return similar ? "开始对比" : "开始挑选"
    }

    @MainActor
    private var accessibilityText: String {
        let counts = store.state.reviews.counts(for: group.memberIds)
        let range = timeRange.map { "，\($0)" } ?? ""
        return "\(title)，\(counts.total) 张\(range)，\(stateLabel(counts))"
    }
}
