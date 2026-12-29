// version: 1.1
// author: wilbur
// decription: 预览页、底部胶卷与只看喜欢筛选

import SwiftUI

struct previewView: View {
    let store: any appController
    let metrics: windowMetrics

    init(store: any appController, metrics: windowMetrics) {
        self.store = store
        self.metrics = metrics
    }

    var body: some View {
        let state = store.state
        let list = state.previewIds
        let position = state.viewer.photoId.flatMap { list.firstIndex(of: $0) }
        VStack(spacing: 0) {
            previewHeader(store: store, metrics: metrics)
            if let position {
                previewViewer(store: store, metrics: metrics, list: list, position: position)
            } else {
                previewEmpty(favoritesOnly: state.viewer.favoritesOnly) {
                    store.send(.toggleFavorites)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.background)
    }
}

private struct previewHeader: View {
    let store: any appController
    let metrics: windowMetrics

    var body: some View {
        let manifest = store.state.manifest
        let name = manifest?.name ?? ""
        HStack(spacing: 16) {
            HStack(spacing: 10) {
                viewerButton(look: .iconOnly) {
                    store.send(.back)
                } label: { _ in
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16))
                        .frame(width: 34, height: 34)
                }
                .help("返回首页")
                Text(name)
                    .font(.system(size: 15, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(name)
                Text("\(manifest?.photos.count ?? 0) 张")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondary)
                    .monospacedDigit()
                    .fixedSize()
            }
            .padding(.leading, -8)
            .frame(maxWidth: .infinity, alignment: .leading)

            modeSwitch
                .fixedSize()

            viewerHelpButton(store: store, showsLabel: true)
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, metrics.narrow ? 15 : 20)
        .frame(height: metrics.headerHeight)
        .background(theme.surface)
        .overlay(alignment: .bottom) {
            theme.divider.frame(height: 1)
        }
    }

    private var modeSwitch: some View {
        HStack(spacing: 0) {
            segment(title: "预览照片", symbol: "eye", selected: true) { store.send(.switchMode(.preview)) }
            segment(title: "挑选照片", symbol: "checklist", selected: false) { store.send(.switchMode(.pick)) }
        }
        .padding(3)
        .background(viewerColor(0xEFF1F5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(viewerColor(0x162747, opacity: 0.024), lineWidth: 1)
        }
    }

    private func segment(title: String, symbol: String, selected: Bool, action: @escaping () -> Void) -> some View {
        viewerButton(look: .segment(selected: selected, fontSize: 13,
                                    padding: EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16), radius: 7),
                     action: action) { _ in
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 14))
                Text(title)
            }
        }
    }
}

private struct previewViewer: View {
    let store: any appController
    let metrics: windowMetrics
    let list: [String]
    let position: Int

    var body: some View {
        let state = store.state
        let id = list[position]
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
                        Text("\(position + 1) / \(list.count)")
                            .foregroundStyle(theme.secondary)
                            .monospacedDigit()
                            .fixedSize()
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

                favoriteFilter(state)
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
                .overlay(alignment: .leading) {
                    arrow(symbol: "chevron.left", label: "上一张 (←)", enabled: position > 0, step: -1)
                        .padding(.leading, 20)
                }
                .overlay(alignment: .trailing) {
                    arrow(symbol: "chevron.right", label: "下一张 (→)", enabled: position < list.count - 1, step: 1)
                        .padding(.trailing, 20)
                }

            VStack(spacing: metrics.short ? 8 : 12) {
                likeButton(state, id: id)
                previewFilmstrip(store: store, metrics: metrics)
            }
            .padding(.top, metrics.short ? 10 : 14)
            .padding(.horizontal, metrics.short ? 12 : 18)
            .padding(.bottom, metrics.short ? 10 : 13)
            .frame(maxWidth: .infinity)
            .background(theme.surface)
            .overlay(alignment: .top) {
                theme.divider.frame(height: 1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.surface)
    }

    private func favoriteFilter(_ state: appState) -> some View {
        let active = state.viewer.favoritesOnly
        let liked = state.reviews.counts(for: state.manifest?.photos.map(\.id) ?? []).liked
        return viewerButton(look: active ? .filterActive : .quiet) {
            store.send(.toggleFavorites)
        } label: { _ in
            HStack(spacing: 8) {
                Image(systemName: active ? "heart.fill" : "heart")
                    .font(.system(size: 15))
                    .foregroundStyle(theme.like)
                Text("只看喜欢 \(liked)")
                    .monospacedDigit()
            }
            .frame(height: 34)
        }
    }

    private func arrow(symbol: String, label: String, enabled: Bool, step: Int) -> some View {
        viewerButton(isEnabled: enabled, look: .stageArrow) {
            store.send(.movePhoto(step))
        } label: { _ in
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .medium))
                .frame(width: 42, height: 42)
        }
        .help(label)
        .accessibilityLabel(label)
    }

    private func likeButton(_ state: appState, id: String) -> some View {
        let liked = state.reviews.photo(id).liked
        return viewerButton(look: .secondary) {
            store.send(.toggleLike)
        } label: { _ in
            HStack(spacing: 8) {
                Image(systemName: liked ? "heart.fill" : "heart")
                    .font(.system(size: 15))
                    .foregroundStyle(theme.like)
                Text(liked ? "已喜欢" : "喜欢")
                viewerKeycap(text: "空格")
                    .padding(.leading, 6)
            }
            .frame(minWidth: 146, minHeight: 38)
        }
    }
}

private struct previewFilmstrip: View {
    let store: any appController
    let metrics: windowMetrics

    var body: some View {
        let state = store.state
        let list = state.previewIds
        let currentId = state.viewer.photoId
        let size = metrics.short ? CGSize(width: 70, height: 48) : CGSize(width: 80, height: 58)
        let anchor = "\(currentId ?? "")|\(list.count)"
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 6) {
                    ForEach(list, id: \.self) { id in
                        thumb(state, id: id, selected: id == currentId, size: size)
                    }
                }
                .padding(4)
            }
            .frame(maxWidth: CGFloat(list.count) * (size.width + 6) + 2)
            .frame(height: size.height + 8)
            .onAppear {
                if let currentId { proxy.scrollTo(currentId, anchor: .center) }
            }
            .onChange(of: anchor) { _, _ in
                if let currentId { proxy.scrollTo(currentId, anchor: .center) }
            }
        }
    }

    private func thumb(_ state: appState, id: String, selected: Bool, size: CGSize) -> some View {
        let name = state.photosById[id]?.displayName ?? id
        return viewerButton(look: .thumb(selected: selected)) {
            store.send(.selectPhoto(id))
        } label: { _ in
            photoThumbnail(store: store, photoId: id)
                .frame(width: size.width - 8, height: size.height - 8)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    if state.reviews.photo(id).liked {
                        Image(systemName: "heart.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.like)
                            .shadow(color: Color.black.opacity(0.6), radius: 1, x: 0, y: 1)
                            .padding(4)
                    }
                }
        }
        .frame(width: size.width, height: size.height)
        .help(name)
        .accessibilityLabel(name)
    }
}

private struct previewEmpty: View {
    let favoritesOnly: Bool
    let showAll: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            if favoritesOnly {
                Image(systemName: "heart")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(theme.accent)
                Text("还没有喜欢的照片")
                    .font(.system(size: 17, weight: .semibold))
                viewerButton(look: .secondary, action: showAll) { _ in
                    Text("查看全部照片")
                        .frame(minHeight: 38)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.background)
    }
}
