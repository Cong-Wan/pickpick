// version: 1.2
// author: wilbur
// decription: 单窗口页面装配、弹窗遮罩、候选忙碌层与通知

import SwiftUI

struct rootView: View {
    let store: any appController

    var body: some View {
        GeometryReader { proxy in
            let metrics = windowMetrics(size: proxy.size)
            ZStack {
                page(metrics)
                if let progress = busyProgress {
                    busyLayer(progress, metrics: metrics)
                }
                if let dialog = store.state.dialog {
                    dialogLayer(dialog, metrics: metrics)
                }
                if let notice = store.state.notice {
                    noticeToast(notice)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .background(theme.background)
        .preferredColorScheme(.light)
    }

    @ViewBuilder
    private func page(_ metrics: windowMetrics) -> some View {
        if store.state.library != nil, store.state.manifest?.photos.isEmpty == true,
           store.state.route != .home {
            emptyLibraryPage(store: store)
        } else {
            switch store.state.route {
            case .home:
                homeView(store: store, metrics: metrics)
            case .preview:
                previewView(store: store, metrics: metrics)
            case .groups:
                libraryView(store: store, metrics: metrics)
            case .review, .buffer:
                reviewView(store: store, metrics: metrics)
            case .analysis, .failure:
                analysisView(store: store, metrics: metrics)
            }
        }
    }

    private func emptyLibraryPage(store: any appController) -> some View {
        VStack(spacing: 16) {
            galleryGlyph("trash", size: 42, weight: .light)
                .foregroundStyle(theme.secondary)
            Text("图库已空")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(theme.text)
            Text("图库中的照片已全部移入废纸篓。")
                .font(.system(size: 14))
                .foregroundStyle(theme.secondary)
                .multilineTextAlignment(.center)
            galleryActionButton(store: store, action: .back, title: "返回首页")
                .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.background)
    }

    private var busyProgress: workProgress? {
        let state = store.state
        guard let progress = state.progress, state.route != .analysis else { return nil }
        if case .mode(.candidate) = state.dialog { return nil }
        return progress
    }

    @MainActor
    private func busyLayer(_ progress: workProgress, metrics: windowMetrics) -> some View {
        ZStack {
            Rectangle()
                .fill(galleryTint.hex(0x25344940))
            VStack(spacing: 0) {
                galleryGlyph("square.on.square", size: 44, weight: .light)
                    .foregroundStyle(theme.accent)
                Text(progress.title.isEmpty ? "正在读取文件夹" : progress.title)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(theme.text)
                    .multilineTextAlignment(.center)
                    .padding(.top, 18)
                Text(progress.detail)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 8)
                    .padding(.bottom, 22)
                galleryBar(fraction: progress.fraction)
                HStack(spacing: 8) {
                    Text("可按 Esc 取消")
                    Spacer(minLength: 0)
                    if let fraction = progress.fraction {
                        Text("\(Int((fraction * 100).rounded()))%")
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
                .padding(.top, 10)
                galleryActionButton(store: store, action: .cancel, title: "取消")
                    .padding(.top, 24)
            }
            .padding(26)
            .frame(width: min(380, metrics.size.width * 0.8))
            .background(theme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.85), lineWidth: 1)
            }
            .shadow(color: galleryTint.hex(0x19274033), radius: 40, x: 0, y: 24)
            .shadow(color: galleryTint.hex(0x19274014), radius: 6, x: 0, y: 3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("正在处理")
    }

    @MainActor
    private func dialogLayer(_ dialog: appDialog, metrics: windowMetrics) -> some View {
        ZStack {
            Rectangle()
                .fill(galleryTint.hex(0x25344940))
                .background(.ultraThinMaterial)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard dialogDismissible(dialog) else { return }
                    store.send(dismissAction)
                }
            Group {
                switch dialog {
                case .mode:
                    modeView(store: store, metrics: metrics)
                case .template:
                    templateView(store: store, metrics: metrics)
                case .shortcuts:
                    shortcutsView(store: store, metrics: metrics)
                case .trashManifest:
                    trashManifestView(store: store, metrics: metrics)
                case .trashConfirm:
                    trashConfirmView(store: store, metrics: metrics)
                case .trashExecuting:
                    trashExecutingView(store: store, metrics: metrics)
                case .trashResult:
                    trashResultView(store: store, metrics: metrics)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func dialogDismissible(_ dialog: appDialog) -> Bool {
        if case .trashExecuting = dialog { return false }
        if case .trashResult = dialog, store.state.trash?.phase == .restoring { return false }
        return true
    }

    private var dismissAction: appAction {
        if case .mode(.candidate) = store.state.dialog, store.state.progress != nil { return .cancel }
        return .dismissDialog
    }

    @MainActor
    private func noticeToast(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(theme.text)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(theme.divider, lineWidth: 1)
            }
            .shadow(color: galleryTint.hex(0x1D2A412B), radius: 12, x: 0, y: 6)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .onTapGesture { store.send(.dismissNotice) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, 32)
            .transition(.opacity)
            .task(id: text) {
                try? await Task.sleep(for: .seconds(3.2))
                guard !Task.isCancelled, store.state.notice == text else { return }
                store.send(.dismissNotice)
            }
            .accessibilityAddTraits(.isStaticText)
    }
}
