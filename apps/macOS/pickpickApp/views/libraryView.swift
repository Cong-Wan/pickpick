// version: 1.2
// author: wilbur
// decription: 日期分组页的顶栏、日期与状态侧栏、图库进度、当日分组、返回定位与右侧分组区域

import SwiftUI

func librarySidebarWidth(_ metrics: windowMetrics) -> CGFloat { metrics.narrow ? 185 : 232 }

func libraryPanePadding(_ metrics: windowMetrics) -> CGFloat {
    metrics.narrow ? 22 : min(max(26, metrics.size.width * 0.034), 58)
}

func libraryContentWidth(_ metrics: windowMetrics) -> CGFloat {
    min(1140, metrics.size.width - librarySidebarWidth(metrics) - libraryPanePadding(metrics) * 2)
}

struct libraryView: View {
    let store: any appController
    let metrics: windowMetrics
    @FocusState private var focusedDayKey: String?
    @State private var measuredHeaderHeight: CGFloat = 0
    @State private var measuredInfoHeight: CGFloat = 0

    private var gridGap: CGFloat { metrics.narrow ? 12 : 18 }
    private var gridMinColumn: CGFloat { metrics.narrow ? 255 : 312 }
    private var gridMaxColumns: Int {
        max(1, Int((libraryContentWidth(metrics) + gridGap) / (gridMinColumn + gridGap)))
    }

    private var sidebarTopPadding: CGFloat { metrics.short ? 14 : (metrics.narrow ? 20 : 24) }
    private var sidebarBottomPadding: CGFloat { metrics.short ? 14 : 24 }
    private var sidebarHorizontalPadding: CGFloat { metrics.narrow ? 6 : 12 }
    private var sidebarHeaderGap: CGFloat { metrics.short ? 10 : 18 }
    private var sidebarInfoTopPadding: CGFloat { metrics.short ? 12 : 22 }
    private var sidebarInfoSpacing: CGFloat { metrics.short ? 12 : 18 }
    private var sidebarTextGap: CGFloat { metrics.short ? 4 : 6 }
    private var sidebarBarGap: CGFloat { metrics.short ? 8 : 12 }

    var body: some View {
        VStack(spacing: 0) {
            header
            HStack(spacing: 0) {
                sidebar
                dayPane
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(theme.background)
    }

    @MainActor
    private var header: some View {
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                galleryQuietButton(store: store, action: .back, symbol: "chevron.left",
                                   fixedWidth: 34, help: "返回首页")
                    .padding(.leading, -8)
                Text(store.state.manifest?.name ?? "")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(store.state.manifest?.name ?? "")
                Text("\(store.state.manifest?.photos.count ?? 0) 张")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 0) {
                librarySwitchButton(store: store, action: .switchMode(.preview), symbol: "eye",
                                    title: "预览照片", active: false)
                librarySwitchButton(store: store, action: .switchMode(.pick), symbol: "checklist",
                                    title: "挑选照片", active: true)
            }
            .padding(3)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(galleryTint.chipFill))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(galleryTint.chipEdge, lineWidth: 1))

            HStack(spacing: 12) {
                Spacer(minLength: 0)
                galleryQuietButton(store: store, action: .help, symbol: "keyboard", symbolSize: 20,
                                   title: "快捷键", help: "快捷键 (?)")
                    .padding(.trailing, -8)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(height: metrics.headerHeight)
        .padding(.horizontal, metrics.narrow ? 15 : 20)
        .background(theme.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.divider).frame(height: 1)
        }
    }

    private var sidebarFixedMinimumHeight: CGFloat {
        sidebarTopPadding + sidebarBottomPadding + measuredHeaderHeight + 120 + measuredInfoHeight
    }

    @MainActor
    private var sidebar: some View {
        let days = store.state.snapshot?.days ?? []
        return GeometryReader { proxy in
            let scrolling = proxy.size.height < sidebarFixedMinimumHeight
            Group {
                if scrolling {
                    sidebarScrolling(days)
                } else {
                    sidebarFixed(days)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
        .frame(width: librarySidebarWidth(metrics))
        .frame(maxHeight: .infinity, alignment: .top)
        .background(theme.surface)
        .overlay(alignment: .trailing) {
            Rectangle().fill(theme.divider).frame(width: 1)
        }
        .onPreferenceChange(sidebarHeaderHeightKey.self) { height in
            if height > 0 { measuredHeaderHeight = height }
        }
        .onPreferenceChange(sidebarInfoHeightKey.self) { height in
            if height > 0 { measuredInfoHeight = height }
        }
    }

    @MainActor
    private func sidebarFixed(_ days: [dayGrouping]) -> some View {
        VStack(spacing: 0) {
            sidebarHeader(days)
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    dayRows(days)
                }
                .onAppear { proxy.scrollTo(store.state.selectedDayKey, anchor: nil) }
                .onChange(of: store.state.selectedDayKey) { _, key in
                    proxy.scrollTo(key, anchor: nil)
                }
            }
            .frame(minHeight: 120, maxHeight: .infinity)
            sidebarInfo(days)
        }
        .padding(.top, sidebarTopPadding)
        .padding(.horizontal, sidebarHorizontalPadding)
        .padding(.bottom, sidebarBottomPadding)
    }

    @MainActor
    private func sidebarScrolling(_ days: [dayGrouping]) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    sidebarHeader(days)
                    dayRows(days)
                    sidebarInfo(days)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, sidebarTopPadding)
                .padding(.horizontal, sidebarHorizontalPadding)
                .padding(.bottom, sidebarBottomPadding)
            }
            .onAppear { proxy.scrollTo(store.state.selectedDayKey, anchor: nil) }
            .onChange(of: store.state.selectedDayKey) { _, key in
                proxy.scrollTo(key, anchor: nil)
            }
        }
    }

    @MainActor
    private func sidebarHeader(_ days: [dayGrouping]) -> some View {
        HStack(spacing: 10) {
            galleryGlyph("calendar", size: 18)
                .accessibilityHidden(true)
            Text("拍摄日期")
                .font(.system(size: 13, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Text("\(days.count) 天")
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(theme.secondary)
        .padding(.horizontal, 12)
        .padding(.bottom, sidebarHeaderGap)
        .accessibilityElement(children: .combine)
        .background(sidebarHeaderHeightReporter())
    }

    @MainActor
    private func dayRows(_ days: [dayGrouping]) -> some View {
        LazyVStack(spacing: 6) {
            ForEach(days) { day in
                libraryDayRow(store: store, day: day, selected: store.state.selectedDayKey == day.dayKey,
                              narrow: metrics.narrow, focusedDayKey: $focusedDayKey)
                    .id(day.dayKey)
            }
        }
        .padding(3)
    }

    @MainActor
    private var analysisDay: dayGrouping? {
        guard let day = store.state.day, !day.orderedIds.isEmpty else { return nil }
        return day
    }

    @MainActor
    private func sidebarInfo(_ days: [dayGrouping]) -> some View {
        let day = analysisDay
        return VStack(alignment: .leading, spacing: sidebarInfoSpacing) {
            if let day {
                sidebarAnalysis(day, allDaysUnknown: !days.isEmpty && days.allSatisfy { $0.dayKey.isEmpty })
            }
            overall
            sidebarFileNote
            appVersionLabel()
                .padding(.horizontal, 12)
                .padding(.top, 2)
        }
        .padding(.top, sidebarInfoTopPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sidebarInfoHeightReporter())
    }

    @MainActor
    private func sidebarAnalysis(_ day: dayGrouping, allDaysUnknown: Bool) -> some View {
        let status = libraryStatusInfo(day: day, source: store.state.snapshot?.source,
                                       allDaysUnknown: allDaysUnknown,
                                       historical: libraryAnalysisIsHistorical(store.state))
        let groupingNote = store.state.filteredGroupingNote
        return VStack(alignment: .leading, spacing: sidebarTextGap) {
            Text("当日分析")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.text)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 6) {
                galleryGlyph(status.warning ? "exclamationmark.triangle.fill" : "info.circle", size: 13)
                    .foregroundStyle(status.warning ? theme.delete : theme.secondary)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                Text(status.text)
                    .font(.system(size: 12))
                    .foregroundStyle(status.warning ? theme.text : theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let groupingNote {
                Text(groupingNote)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("当日分析")
        .accessibilityValue([status.text, groupingNote].compactMap { $0 }.joined(separator: "。"))
    }

    @MainActor
    private var overall: some View {
        let counts = store.state.reviews.counts(for: store.state.manifest?.photos.map(\.id) ?? [])
        let text = "已处理 \(counts.processed) / \(counts.total) 张"
        return VStack(alignment: .leading, spacing: 0) {
            Text("图库进度")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.text)
                .fixedSize(horizontal: false, vertical: true)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, sidebarTextGap)
                .padding(.bottom, sidebarBarGap)
            galleryBar(fraction: counts.fraction)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("图库选片进度")
        .accessibilityValue(text)
    }

    @MainActor
    private var sidebarFileNote: some View {
        let mode = galleryFileActionMode(manifest: store.state.manifest, source: store.state.snapshot?.source,
                                         trashEnabled: store.state.trashEnabled)
        let note = galleryFileActionNote(mode)
        return VStack(alignment: .leading, spacing: sidebarTextGap) {
            Text("文件操作说明")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.text)
                .fixedSize(horizontal: false, vertical: true)
            Text(note)
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("文件操作说明")
        .accessibilityValue(note)
    }

    @MainActor
    private var dayPane: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                if let day = store.state.day {
                    dayContent(day)
                        .frame(maxWidth: libraryContentWidth(metrics))
                        .frame(maxWidth: .infinity)
                        .padding(.top, metrics.short ? 20 : 32)
                        .padding(.horizontal, libraryPanePadding(metrics))
                        .padding(.bottom, 40)
                        .id("libraryDayTop")
                }
            }
            .onChange(of: store.state.selectedDayKey) { _, _ in
                proxy.scrollTo("libraryDayTop", anchor: .top)
            }
            .task(id: store.state.libraryFocusGroupId) {
                guard let groupId = store.state.libraryFocusGroupId else { return }
                await Task.yield()
                proxy.scrollTo(groupId, anchor: .center)
                store.send(.consumeLibraryFocus)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @MainActor
    private func dayContent(_ day: dayGrouping) -> some View {
        let counts = store.state.reviews.counts(for: day.orderedIds)
        return VStack(alignment: .leading, spacing: 0) {
            titleLine(day, counts: counts)
            normalSection(day)
                .padding(.top, metrics.short ? 20 : 29)
            similarSection(day)
                .padding(.top, metrics.short ? 20 : 29)
        }
    }

    @MainActor
    private func titleLine(_ day: dayGrouping, counts: reviewCounts) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(libraryDayHeading(day.dayKey))
                        .font(.system(size: 25, weight: .semibold))
                        .foregroundStyle(theme.text)
                    if !day.dayKey.isEmpty {
                        Text(libraryWeekday(day.dayKey))
                            .font(.system(size: 15))
                            .foregroundStyle(theme.secondary)
                    }
                }
                Text("共 \(counts.total) 张照片 · \(day.groups.count) 个分组")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondary)
            }
            Spacer(minLength: 0)
            summary(counts)
        }
    }

    private func summary(_ counts: reviewCounts) -> some View {
        HStack(spacing: metrics.narrow ? 10 : 20) {
            HStack(spacing: 7) {
                galleryGlyph("checkmark", size: 16, weight: .medium).foregroundStyle(theme.keep)
                Text("保留 \(counts.kept)")
            }
            HStack(spacing: 7) {
                galleryGlyph("heart", size: 16).foregroundStyle(theme.like)
                Text("喜欢 \(counts.liked)")
            }
            libraryTrashSummaryButton(store: store, counts: counts)
        }
        .font(.system(size: 13))
        .foregroundStyle(galleryTint.summaryText)
    }

    @MainActor
    private func normalSection(_ day: dayGrouping) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle(symbol: "photo", title: "正常照片", detail: "\(day.normalGroup?.memberIds.count ?? 0) 张")
                .padding(.bottom, metrics.short ? 10 : 14)
            if let group = day.normalGroup {
                groupCardView(store: store, metrics: metrics, group: group, title: "正常照片",
                              timeRange: libraryTimeRange(dayKey: day.dayKey, memberIds: group.memberIds,
                                                          photos: store.state.photosById),
                              cardWidth: libraryContentWidth(metrics))
                    .id(group.groupId)
            } else {
                noGroup(libraryNormalEmptyText(day: day, source: store.state.snapshot?.source))
            }
        }
    }

    @MainActor
    private func similarSection(_ day: dayGrouping) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle(symbol: "square.on.square", title: "相似照片", detail: "\(day.similarGroups.count) 组")
                .padding(.bottom, metrics.short ? 10 : 14)
            if day.similarGroups.isEmpty {
                noGroup(librarySimilarEmptyText(day: day, source: store.state.snapshot?.source))
            } else {
                let single = day.similarGroups.count == 1
                let columns = min(day.similarGroups.count, gridMaxColumns)
                let track = (libraryContentWidth(metrics) - gridGap * CGFloat(columns - 1)) / CGFloat(columns)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: gridGap, alignment: .leading), count: columns),
                          spacing: gridGap) {
                    ForEach(Array(day.similarGroups.enumerated()), id: \.element.groupId) { index, group in
                        groupCardView(store: store, metrics: metrics, group: group,
                                      title: "相似组 \(index + 1 < 10 ? "0" : "")\(index + 1)",
                                      timeRange: libraryTimeRange(dayKey: day.dayKey, memberIds: group.memberIds,
                                                                  photos: store.state.photosById),
                                      cardWidth: single ? min(520, libraryContentWidth(metrics)) : track)
                            .frame(maxWidth: single ? min(520, libraryContentWidth(metrics)) : .infinity, alignment: .leading)
                            .id(group.groupId)
                    }
                }
            }
        }
    }

    private func sectionTitle(symbol: String, title: String, detail: String) -> some View {
        HStack(spacing: 9) {
            galleryGlyph(symbol, size: 18)
                .foregroundStyle(theme.secondary)
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(theme.text)
            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
                .padding(.leading, 2)
        }
    }

    private func noGroup(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 14))
            .foregroundStyle(galleryTint.mutedText)
            .frame(maxWidth: .infinity)
            .padding(25)
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(theme.divider, style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
    }
}

private struct sidebarHeaderHeightReporter: View {
    var body: some View {
        GeometryReader { proxy in
            Color.clear.preference(key: sidebarHeaderHeightKey.self, value: proxy.size.height)
        }
    }
}

private struct sidebarInfoHeightReporter: View {
    var body: some View {
        GeometryReader { proxy in
            Color.clear.preference(key: sidebarInfoHeightKey.self, value: proxy.size.height)
        }
    }
}

private struct sidebarHeaderHeightKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct sidebarInfoHeightKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct libraryTrashSummaryButton: View {
    let store: any appController
    let counts: reviewCounts
    @State private var hovering = false

    private var sample: Bool { store.state.manifest?.isSample == true }
    private var enabled: Bool {
        counts.deleted > 0 && !sample
    }

    var body: some View {
        Button {
            store.send(.openTrashManifest)
        } label: {
            HStack(spacing: 7) {
                galleryGlyph("trash", size: 16).foregroundStyle(theme.delete)
                Text(title)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(hovering && enabled ? galleryTint.quietHover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(counts.deleted == 0 ? 0.45 : 1)
        .onHover { hovering = $0 && enabled }
        .help(helpText)
    }

    private var title: String {
        if sample { return "待删除 \(counts.deleted) · 示例仅演示标记" }
        if !store.state.trashEnabled { return "待删除 \(counts.deleted) · 已关闭" }
        return "待删除 \(counts.deleted)"
    }

    private var helpText: String {
        if sample { return "示例图库只演示待删除标记，禁用实际移入废纸篓操作" }
        if !store.state.trashEnabled { return "当前已关闭真实移动能力，可浏览清单、标记与结果核对" }
        return counts.deleted > 0 ? "打开当前日期待删除清单" : "当前日期没有待删除标记"
    }
}

private struct librarySwitchButton: View {
    let store: any appController
    let action: appAction
    let symbol: String
    let title: String
    let active: Bool
    @State private var hovering = false

    var body: some View {
        Button {
            store.send(action)
        } label: {
            HStack(spacing: 7) {
                galleryGlyph(symbol, size: 16)
                Text(title)
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(active ? theme.accent : (hovering ? theme.text : theme.secondary))
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(active ? theme.surface : Color.clear))
            .shadow(color: active ? galleryTint.chipShadow : Color.clear, radius: 2, x: 0, y: 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct libraryDayRow: View {
    let store: any appController
    let day: dayGrouping
    let selected: Bool
    let narrow: Bool
    var focusedDayKey: FocusState<String?>.Binding
    @State private var hovering = false

    var body: some View {
        let counts = store.state.reviews.counts(for: day.orderedIds)
        Button {
            store.send(.selectDay(day.dayKey))
        } label: {
            HStack(spacing: narrow ? 8 : 12) {
                if let first = day.orderedIds.first {
                    photoThumbnail(store: store, photoId: first)
                        .frame(width: narrow ? 36 : 46, height: narrow ? 36 : 46)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(day.dayKey.isEmpty ? "日期未知" : day.dayKey.replacingOccurrences(of: "-", with: "."))
                        .font(.system(size: narrow ? 13 : 14, weight: .medium))
                        .foregroundStyle(selected ? theme.accent : theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(counts.total > 0 && counts.pending == 0 ? "\(counts.total) 张 · 已完成" : "\(counts.total) 张")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                galleryGlyph("chevron.right", size: 14)
                    .foregroundStyle(theme.accent)
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(narrow ? 9 : 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected ? theme.selected : (hovering ? theme.background : Color.clear)))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .focused(focusedDayKey, equals: day.dayKey)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

func libraryDayComplete(_ day: dayGrouping) -> Bool {
    guard let summaries = day.photoSummaries, summaries.count == day.orderedIds.count,
          summaries.allSatisfy(\.analyzed), day.failures.isEmpty,
          let pairs = day.pairSummary else { return false }
    return pairs.sourceUnavailableCount == 0 && pairs.computeFailedCount == 0
}

func libraryDayConclusive(_ day: dayGrouping, source: groupingSource?) -> Bool {
    switch source {
    case .sample: return !day.dayKey.isEmpty
    case .similarity: return libraryDayComplete(day)
    case .dateOnly, nil: return false
    }
}

func libraryDayFailedCount(_ day: dayGrouping) -> Int {
    if let summaries = day.photoSummaries { return summaries.filter { !$0.analyzed }.count }
    return Set(day.failures.map(\.photoId)).count
}

func libraryNormalEmptyText(day: dayGrouping, source: groupingSource?) -> String {
    libraryDayConclusive(day, source: source) ? "当天的照片均已归入相似组" : "比较不完整，可逐张挑选"
}

func librarySimilarEmptyText(day: dayGrouping, source: groupingSource?) -> String {
    guard !day.dayKey.isEmpty else { return "日期未知，仅逐张挑选" }
    switch source {
    case .sample:
        return "当天没有相似照片"
    case .similarity:
        if !day.orderedIds.isEmpty, libraryDayFailedCount(day) == day.orderedIds.count {
            return "当天全部照片均未能分析，仅逐张挑选"
        }
        return libraryDayConclusive(day, source: source) ? "当天没有相似照片" : "比较不完整，可逐张挑选"
    case .dateOnly, nil:
        return "尚未进行相似度分析"
    }
}

struct libraryAnalysisStatus: Equatable, Sendable {
    let text: String
    let warning: Bool
}

// 仅记录第一次移动发生前的完整分析与当前幸存照片的对应关系，不触发重新分析。
func libraryAnalysisIsHistorical(_ state: appState) -> Bool {
    state.snapshot?.selectionProvenance != nil
}

func libraryStatusInfo(day: dayGrouping, source: groupingSource?, allDaysUnknown: Bool,
                       historical: Bool = false) -> libraryAnalysisStatus {
    var text: String
    var warning = day.dayKey.isEmpty
    if day.dayKey.isEmpty {
        if source == .similarity {
            text = allDaysUnknown ? "全部照片日期未知，已跳过相似度分析" : "日期未知，已跳过相似度分析"
        } else {
            text = "日期未知，尚未接入相似度分析"
        }
    } else {
        switch source {
        case .sample:
            text = "示例图库，使用预置分组"
        case .similarity:
            if libraryDayComplete(day) {
                text = "相似度分析已完成"
            } else {
                warning = true
                let failed = libraryDayFailedCount(day)
                let unavailable = Int(day.pairSummary?.sourceUnavailableCount ?? 0)
                let total = Int(day.pairSummary?.totalPairs ?? 0)
                var parts: [String] = []
                if failed > 0 { parts.append("\(failed) 张未能分析") }
                if unavailable > 0 { parts.append("\(unavailable) 对未能比较") }
                text = parts.isEmpty ? "比较不完整，可逐张挑选" : parts.joined(separator: "，")
                if total > 0, unavailable == total { text += "。当天没有完成任何照片对比较" }
            }
        case .dateOnly, nil:
            text = "当前按拍摄日期逐张挑选"
        }
    }
    if day.timeFallbackCount > 0 {
        warning = true
        text += "。\(day.timeFallbackCount) 张使用文件修改时间"
    }
    if historical { text = "上次分析：" + text }
    return libraryAnalysisStatus(text: text, warning: warning)
}

func libraryStatusText(day: dayGrouping, source: groupingSource?, allDaysUnknown: Bool,
                       historical: Bool = false) -> String {
    libraryStatusInfo(day: day, source: source, allDaysUnknown: allDaysUnknown, historical: historical).text
}

func libraryTimeRange(dayKey: String, memberIds: [String], photos: [String: photoAsset]) -> String? {
    guard !dayKey.isEmpty else { return nil }
    let clocks = memberIds.compactMap { photos[$0]?.captured.clock }.filter { !$0.isEmpty }
    guard let first = clocks.min(), let last = clocks.max() else { return nil }
    return first == last ? first : "\(first) – \(last)"
}

func libraryDayHeading(_ dayKey: String) -> String {
    guard !dayKey.isEmpty else { return "日期未知" }
    let parts = dayKey.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return dayKey }
    return "\(parts[1]) 月 \(parts[2]) 日"
}

func libraryWeekday(_ dayKey: String) -> String {
    let parts = dayKey.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return "" }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    guard let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return "" }
    let names = ["日", "一", "二", "三", "四", "五", "六"]
    let index = calendar.component(.weekday, from: date) - 1
    guard names.indices.contains(index) else { return "" }
    return "周" + names[index]
}
