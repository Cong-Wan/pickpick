// version: 1.1
// author: wilbur
// decription: 选择打开方式弹窗的图库信息、扫描警告、模式入口与候选复核进度

import SwiftUI

struct modeView: View {
    let store: any appController
    let metrics: windowMetrics

    @State private var contentHeight: CGFloat = 0
    @State private var closeHovering = false

    private var cardWidth: CGFloat { min(474, metrics.size.width * 0.94) }
    private var maxHeight: CGFloat { metrics.size.height * 0.9 }

    var body: some View {
        Group {
            if case .mode(let context) = store.state.dialog, let manifest = manifest(for: context) {
                card(manifest, context: context)
            } else {
                EmptyView()
            }
        }
    }

    @MainActor
    private func manifest(for context: modeContext) -> libraryManifest? {
        switch context {
        case .candidate:
            return store.state.candidate
        case .current(let libraryId, let revision, _):
            guard let library = store.state.library, library.revision == revision,
                  library.manifest.libraryId == libraryId else { return nil }
            return library.manifest
        }
    }

    @MainActor
    private var verifying: Bool {
        if case .mode(.candidate) = store.state.dialog { return store.state.progress != nil }
        return false
    }

    @MainActor
    private func card(_ manifest: libraryManifest, context: modeContext) -> some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                head
                folderLine(manifest)
                if !manifest.warnings.isEmpty {
                    warnings(manifest.warnings)
                        .padding(.top, 12)
                }
                modeList(context)
                    .padding(.top, 24)
                if verifying, let progress = store.state.progress {
                    verification(progress)
                        .padding(.top, 16)
                }
                foot
                    .padding(.top, 21)
            }
            .padding(26)
            .frame(width: cardWidth, alignment: .leading)
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { contentHeight = proxy.size.height }
                        .onChange(of: proxy.size.height) { _, value in contentHeight = value }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: cardWidth, height: min(contentHeight > 0 ? contentHeight : 360, maxHeight))
        .background(theme.surface)
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color.white.opacity(0.85), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: galleryTint.hex(0x19274033), radius: 40, x: 0, y: 24)
        .shadow(color: galleryTint.hex(0x19274014), radius: 6, x: 0, y: 3)
    }

    @MainActor
    private var head: some View {
        HStack(spacing: 0) {
            Text("选择打开方式")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(theme.text)
            Spacer(minLength: 0)
            Button {
                store.send(verifying ? .cancel : .dismissDialog)
            } label: {
                ZStack {
                    Circle().fill(closeHovering ? theme.divider : galleryTint.closeFill)
                    galleryGlyph("xmark", size: 13, weight: .medium).foregroundStyle(theme.text)
                }
                .frame(width: 28, height: 28)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { closeHovering = $0 }
            .padding(.trailing, -4)
            .accessibilityLabel("关闭")
        }
    }

    private func folderLine(_ manifest: libraryManifest) -> some View {
        HStack(spacing: 8) {
            galleryGlyph("folder", size: 16)
                .foregroundStyle(theme.secondary)
            Text(manifest.name)
                .font(.system(size: 13))
                .foregroundStyle(theme.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(manifest.name)
            Text("·  \(manifest.photos.count) 张照片")
                .font(.system(size: 13))
                .foregroundStyle(theme.secondary)
                .layoutPriority(1)
        }
        .padding(.top, 12)
    }

    private func warnings(_ items: [scanWarning]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                galleryGlyph("exclamationmark.triangle", size: 13, weight: .medium)
                    .foregroundStyle(theme.delete)
                Text("\(items.count) 项警告")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.text)
            }
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, warning in
                        Text(warning.name)
                            .foregroundStyle(theme.text)
                            + Text("  \(warning.reason)")
                            .foregroundStyle(theme.secondary)
                    }
                    .font(.system(size: 12))
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxHeight: 132)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(theme.background))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(theme.divider, lineWidth: 1))
    }

    @MainActor
    private func modeList(_ context: modeContext) -> some View {
        VStack(spacing: 12) {
            modeOption(store: store, action: .chooseMode(context, .preview), symbol: "eye",
                       title: "预览照片", detail: "浏览文件夹中的照片，可标记喜欢，不会移动原片")
            modeOption(store: store, action: .chooseMode(context, .pick), symbol: "checklist",
                       title: "挑选照片", detail: "按拍摄日期分组，逐张挑选或对比相似照片")
        }
        .disabled(verifying)
        .opacity(verifying ? 0.38 : 1)
    }

    @MainActor
    private func verification(_ progress: workProgress) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(progress.title.isEmpty ? "正在复核图库文件" : progress.title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.text)
            galleryBar(fraction: progress.fraction)
            HStack(spacing: 8) {
                Text(progress.detail)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondary)
                Spacer(minLength: 0)
                if let fraction = progress.fraction {
                    Text("\(Int((fraction * 100).rounded()))%")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondary)
                }
            }
            galleryActionButton(store: store, action: .cancel, title: "取消")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var foot: some View {
        HStack(alignment: .top, spacing: 8) {
            galleryGlyph("info.circle", size: 15)
                .foregroundStyle(theme.secondary)
                .padding(.top, 2)
            Text("仅在当前图库中记录选择，接受新图库或退出应用后重置。")
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
        }
    }
}

private struct modeOption: View {
    let store: any appController
    let action: appAction
    let symbol: String
    let title: String
    let detail: String
    @State private var hovering = false

    var body: some View {
        Button {
            store.send(action)
        } label: {
            HStack(spacing: 16) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous).fill(theme.selected)
                    galleryGlyph(symbol, size: 22).foregroundStyle(theme.accent)
                }
                .frame(width: 42, height: 42)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(theme.text)
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondary)
                }
                Spacer(minLength: 0)
                galleryGlyph("chevron.right", size: 16)
                    .foregroundStyle(theme.secondary)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(hovering ? galleryTint.modeFillHover : theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(hovering ? galleryTint.modeEdgeHover : theme.divider, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title)，\(detail)")
    }
}
