// version: 1.0
// author: wilbur
// decription: 分析等待页的实际阶段与进度、取消入口，以及失败原因、重试、返回和重新导入

import SwiftUI

struct analysisView: View {
    let store: any appController
    let metrics: windowMetrics

    private var columnWidth: CGFloat { min(380, metrics.size.width * 0.8) }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Group {
                if store.state.route == .failure {
                    failure
                } else {
                    progress
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(theme.background)
    }

    private var topBar: some View {
        HStack(spacing: 16) {
            galleryBrand()
            Spacer(minLength: 0)
        }
        .frame(height: metrics.short ? 54 : 64)
        .padding(.horizontal, metrics.narrow ? 15 : 28)
        .background(theme.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.divider).frame(height: 1)
        }
    }

    @MainActor
    private var libraryLine: String {
        guard let manifest = store.state.library?.manifest ?? store.state.candidate else { return "" }
        return "\(manifest.name) · \(manifest.photos.count) 张照片"
    }

    @MainActor
    private var progress: some View {
        let work = store.state.progress
        let title = work?.title.isEmpty == false ? work?.title ?? "" : "正在分析照片"
        let detail = work?.detail.isEmpty == false ? work?.detail ?? "" : "正在分析照片"
        return VStack(spacing: 18) {
            VStack(spacing: 0) {
                galleryGlyph("square.on.square", size: 44, weight: .light)
                    .foregroundStyle(theme.accent)
                Text(title)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(theme.text)
                    .padding(.top, 20)
                    .padding(.bottom, 6)
                Text(libraryLine)
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 26)
                galleryBar(fraction: work?.fraction)
                HStack(spacing: 8) {
                    Text(detail)
                    Spacer(minLength: 0)
                    if let fraction = work?.fraction {
                        Text("\(Int((fraction * 100).rounded()))%")
                    }
                }
                .font(.system(size: 13))
                .foregroundStyle(theme.secondary)
                .padding(.top, 10)
                .padding(.bottom, 34)
                galleryActionButton(store: store, action: .cancel, title: "取消分析")
            }
            .frame(width: columnWidth)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @MainActor
    private var failure: some View {
        let reason = store.state.failure
        let changed = reason?.code == .changed || !(reason?.inputChanges.isEmpty ?? true)
        return VStack(spacing: 18) {
            VStack(spacing: 0) {
                galleryGlyph("exclamationmark.triangle", size: 44, weight: .light)
                    .foregroundStyle(theme.delete)
                Text("分析失败")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(theme.text)
                    .padding(.top, 20)
                    .padding(.bottom, 6)
                Text(libraryLine)
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 12)
                Text(reason?.message ?? "未知原因")
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 26)
                HStack(spacing: 12) {
                    galleryActionButton(store: store, action: .back, title: "返回")
                    if changed {
                        galleryActionButton(store: store, action: .reimport, title: "重新导入")
                    }
                    galleryActionButton(store: store, action: .retry, title: "重试", prominent: true)
                }
            }
            .frame(width: columnWidth)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
