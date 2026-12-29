// version: 1.1
// author: wilbur
// decription: 页面共用的浅色主题、窗口尺寸与异步缩略图

import SwiftUI

enum theme {
    static let background = color(0xF5F6F8)
    static let surface = Color.white
    static let divider = color(0xE0E3E9)
    static let text = color(0x1B1F27)
    static let secondary = color(0x636C7B)
    static let accent = color(0x1769ED)
    static let selected = color(0xE9F1FF)
    static let canvas = color(0xE9EAEC)
    static let keep = color(0x168058)
    static let delete = color(0xD73D3D)
    static let like = color(0xE23867)

    private static func color(_ rgb: UInt32) -> Color {
        Color(.sRGB, red: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255,
              blue: Double(rgb & 255) / 255, opacity: 1)
    }
}

struct windowMetrics: Equatable, Sendable {
    let size: CGSize
    var narrow: Bool { size.width <= 960 }
    var short: Bool { size.height <= 780 }
    var headerHeight: CGFloat { short ? 54 : 60 }
}

private struct thumbnailKey: Equatable {
    let request: displayRequest?
    let invalidInputs: Set<inputScope>
}

struct photoThumbnail: View {
    let store: any appController
    let photoId: String
    private let sparseFill: Bool
    @Environment(\.displayScale) private var scale
    @State private var shown: (thumbnailKey, displayImage)?
    @State private var failed: thumbnailKey?

    init(store: any appController, photoId: String, sparseFill: Bool = false) {
        self.store = store
        self.photoId = photoId
        self.sparseFill = sparseFill
    }

    var body: some View {
        let request = store.state.library.map {
            displayRequest(revision: $0.revision, photoId: photoId, source: .jpeg,
                           role: .thumbnail, longEdge: Int(320 * min(max(scale, 1), 3)))
        }
        let key = thumbnailKey(request: request, invalidInputs: store.state.invalidInputs)
        GeometryReader { proxy in
            ZStack {
                theme.canvas
                if let shown, shown.0 == key {
                    thumbnailImage(shown.1, size: proxy.size)
                } else if failed == key {
                    Image(systemName: "photo.badge.exclamationmark").foregroundStyle(theme.secondary)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
        .task(id: key) {
            shown = nil
            failed = nil
            guard let request else { return }
            do {
                let image = try await store.image(for: request)
                try Task.checkCancellation()
                guard store.state.library?.revision == request.revision,
                      store.state.invalidInputs == key.invalidInputs else { return }
                shown = (key, image)
            } catch {
                if !Task.isCancelled { failed = key }
            }
        }
        .onDisappear { shown = nil }
    }

    @MainActor
    @ViewBuilder
    private func thumbnailImage(_ image: displayImage, size: CGSize) -> some View {
        let pixels = image.pixels
        let aspect = CGFloat(pixels.width) / CGFloat(max(pixels.height, 1))
        if sparseFill && normalCardUsesSparseFill(cellWidth: size.width, cellHeight: size.height, imageAspect: aspect) {
            ZStack {
                Image(decorative: pixels, scale: 1)
                    .resizable().scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipped()
                Color.black.opacity(0.45)
                    .frame(width: size.width, height: size.height)
                Image(decorative: pixels, scale: 1)
                    .resizable().scaledToFit()
                    .frame(width: size.width, height: size.height)
            }
        } else {
            Image(decorative: pixels, scale: 1)
                .resizable().scaledToFill()
                .frame(width: size.width, height: size.height)
        }
    }
}
