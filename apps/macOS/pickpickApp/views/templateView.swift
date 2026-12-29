// version: 1.0
// author: wilbur
// decription: 两张都保留时的模板选择弹窗内容

import SwiftUI

struct templateView: View {
    let store: any appController
    let metrics: windowMetrics

    init(store: any appController, metrics: windowMetrics) {
        self.store = store
        self.metrics = metrics
    }

    var body: some View {
        if case .template(let left, let right) = store.state.dialog {
            let limit = metrics.size.height * 0.9
            ViewThatFits(in: .vertical) {
                content(left: left, right: right)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    content(left: left, right: right)
                }
                .frame(maxHeight: limit)
            }
            .frame(width: min(474, metrics.size.width * 0.94))
            .background(theme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.85), lineWidth: 1)
            }
            .shadow(color: viewerColor(0x192740, opacity: 0.2), radius: 40, x: 0, y: 24)
            .shadow(color: viewerColor(0x192740, opacity: 0.08), radius: 6, x: 0, y: 3)
            .frame(maxHeight: limit)
        }
    }

    @ViewBuilder
    private func content(left: String, right: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text("选择模板照片")
                    .font(.system(size: 21, weight: .semibold))
                Spacer(minLength: 0)
                viewerButton(look: .dialogClose) {
                    store.send(.dismissDialog)
                } label: { _ in
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 28, height: 28)
                }
                .padding(.trailing, -4)
                .help("关闭")
                .accessibilityLabel("关闭")
            }
            Text("两张都会保留，请选一张作为本组的模板。")
                .font(.system(size: 13))
                .foregroundStyle(theme.secondary)
                .lineLimit(1)
                .padding(.top, 12)
                .padding(.bottom, 24)
            HStack(spacing: 12) {
                choice(left, title: "左侧", key: "←")
                choice(right, title: "右侧", key: "→")
            }
        }
        .padding(26)
    }

    private func choice(_ id: String, title: String, key: String) -> some View {
        viewerButton(look: .templateChoice) {
            store.send(.chooseTemplate(id))
        } label: { _ in
            VStack(spacing: 8) {
                photoThumbnail(store: store, photoId: id)
                    .aspectRatio(1.5, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                HStack(spacing: 10) {
                    Text(title)
                    viewerKeycap(text: key)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityLabel("选择\(title)为模板")
    }
}
