// version: 1.0
// author: wilbur
// decription: 预览和选片的图像请求及可见图生命周期

import CoreGraphics
import Foundation

enum displaySource: String, Sendable { case jpeg, raw }
enum displayRole: String, Sendable { case thumbnail, single, comparison }

struct displayRequest: Hashable, Sendable {
    let revision: UUID
    let photoId: String
    let source: displaySource
    let role: displayRole
    let longEdge: Int
}

final class displayImage: Sendable {
    let pixels: CGImage
    let source: sourceKind
    let notice: String?
    private let onRelease: @Sendable () -> Void

    init(pixels: CGImage, source: sourceKind, notice: String?, onRelease: @escaping @Sendable () -> Void) {
        self.pixels = pixels
        self.source = source
        self.notice = notice
        self.onRelease = onRelease
    }

    deinit { onRelease() }
}

struct viewerState: Equatable, Sendable {
    var photoId: String?
    var index: Int?
    var favoritesOnly = false
    var source: displaySource = .jpeg
    var zoom: Double = 1
    var pan: CGSize = .zero
}

struct sampleAlbum: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let cover: String
    let count: Int
    let days: Int
}
