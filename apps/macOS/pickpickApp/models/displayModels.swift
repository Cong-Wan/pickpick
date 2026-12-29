// version: 1.1
// author: wilbur
// decription: 预览和选片的图像请求、原图来源标识及可见图生命周期

import CoreGraphics
import Foundation

enum displaySource: String, Sendable {
    case jpeg, raw

    var fileKind: fileKind { self == .raw ? .raw : .jpeg }
    var label: String { self == .raw ? "RAW" : "JPG" }
    var onlyLabel: String { self == .raw ? "仅 RAW" : "仅 JPG" }
}

enum displayRole: String, Sendable {
    case thumbnail, single, comparison

    var isOriginal: Bool { self != .thumbnail }
    var isComparison: Bool { self == .comparison }
}

enum displayDecodeMode: String, Sendable {
    case imageIOPrimary = "imageio-primary-full"
    case imageIOThumbnail = "imageio-thumbnail"
    case rawDevelop = "ciraw-develop-full"
    case rawThumbnail = "ciraw-develop-thumbnail"

    var isOriginal: Bool { self == .imageIOPrimary || self == .rawDevelop }
    var isRaw: Bool { self == .rawDevelop || self == .rawThumbnail }
}

enum displayColorPolicy: String, Sendable {
    case sRGB8RGBA = "sRGB-8bit-RGBA"
}

struct displayRequest: Hashable, Sendable {
    let revision: UUID
    let photoId: String
    let source: displaySource
    let role: displayRole
    let longEdge: Int

    init(revision: UUID, photoId: String, source: displaySource, role: displayRole, longEdge: Int = 0) {
        self.revision = revision
        self.photoId = photoId
        self.source = source
        self.role = role
        self.longEdge = longEdge
    }

    var isOriginal: Bool { role.isOriginal }

    static func original(revision: UUID, photoId: String, source: displaySource,
                         role: displayRole) -> displayRequest {
        displayRequest(revision: revision, photoId: photoId, source: source, role: role, longEdge: 0)
    }
}

struct displaySlotKey: Hashable, Sendable {
    let revision: UUID
    let photoId: String
    let role: displayRole
    let source: displaySource
}

struct displaySourceInfo: Equatable, Sendable {
    let relativeName: String
    let decodePath: imageReadPath
    let decodePathText: String
    let nativeWidth: Int
    let nativeHeight: Int
    let deliveredWidth: Int
    let deliveredHeight: Int
    let cacheHit: Bool
    let notice: String?

    var summaryText: String {
        var text = "\(relativeName) · \(decodePathText) · \(deliveredWidth)×\(deliveredHeight)"
        if cacheHit { text += " · 缓存命中" }
        if let notice, !notice.isEmpty { text += " · \(notice)" }
        return text
    }

    init(relativeName: String, decodePath: imageReadPath, decodePathText: String,
         nativeWidth: Int, nativeHeight: Int, deliveredWidth: Int, deliveredHeight: Int,
         cacheHit: Bool, notice: String?) {
        self.relativeName = relativeName
        self.decodePath = decodePath
        self.decodePathText = decodePathText
        self.nativeWidth = nativeWidth
        self.nativeHeight = nativeHeight
        self.deliveredWidth = deliveredWidth
        self.deliveredHeight = deliveredHeight
        self.cacheHit = cacheHit
        self.notice = notice
    }
}

func displayDecodePathText(relativeName: String, path: imageReadPath, source: sourceKind) -> String {
    switch path {
    case .primaryImage:
        let ext = URL(fileURLWithPath: relativeName).pathExtension.uppercased()
        if source == .rawDecode { return "RAW 原始数据显影" }
        return ext.isEmpty ? "ImageIO 主图" : "\(ext) 主图"
    case .systemRawDecode:
        return "RAW 原始数据显影"
    case .embeddedPreview:
        return "内嵌预览"
    case .cache:
        return "缓存"
    case .sample:
        return "示例主图"
    }
}

extension displaySourceInfo {
    init(record: imageDecodeRecord) {
        self.init(relativeName: record.relativeName, decodePath: record.path,
                  decodePathText: displayDecodePathText(relativeName: record.relativeName,
                                                        path: record.path, source: record.actualSource),
                  nativeWidth: record.effectiveWidth, nativeHeight: record.effectiveHeight,
                  deliveredWidth: record.deliveredWidth, deliveredHeight: record.deliveredHeight,
                  cacheHit: record.cacheHit, notice: record.notice)
    }
}

final class displayImage: Sendable {
    let pixels: CGImage
    let source: sourceKind
    let notice: String?
    let relativeName: String
    let decodePath: imageReadPath
    let nativeWidth: Int
    let nativeHeight: Int
    let deliveredWidth: Int
    let deliveredHeight: Int
    let cacheHit: Bool
    private let onRelease: @Sendable () -> Void

    init(pixels: CGImage, source: sourceKind, notice: String?,
         relativeName: String = "", decodePath: imageReadPath = .primaryImage,
         nativeWidth: Int = 0, nativeHeight: Int = 0,
         deliveredWidth: Int = 0, deliveredHeight: Int = 0,
         cacheHit: Bool = false, onRelease: @escaping @Sendable () -> Void) {
        self.pixels = pixels
        self.source = source
        self.notice = notice
        self.relativeName = relativeName
        self.decodePath = decodePath
        self.nativeWidth = nativeWidth > 0 ? nativeWidth : pixels.width
        self.nativeHeight = nativeHeight > 0 ? nativeHeight : pixels.height
        self.deliveredWidth = deliveredWidth > 0 ? deliveredWidth : pixels.width
        self.deliveredHeight = deliveredHeight > 0 ? deliveredHeight : pixels.height
        self.cacheHit = cacheHit
        self.onRelease = onRelease
    }

    deinit { onRelease() }

    var sourceInfo: displaySourceInfo {
        displaySourceInfo(relativeName: relativeName, decodePath: decodePath,
                          decodePathText: displayDecodePathText(relativeName: relativeName,
                                                                path: decodePath, source: source),
                          nativeWidth: nativeWidth, nativeHeight: nativeHeight,
                          deliveredWidth: deliveredWidth, deliveredHeight: deliveredHeight,
                          cacheHit: cacheHit, notice: notice)
    }
}

extension photoAsset {
    var fixedDisplaySource: displaySource? {
        if sample != nil { return .jpeg }
        guard !files.isEmpty else { return nil }
        if files.count == 1 { return files[0].kind == .raw ? .raw : .jpeg }
        let hasNonRaw = files.contains { $0.kind != .raw }
        let hasRaw = files.contains { $0.kind == .raw }
        if hasNonRaw, !hasRaw { return .jpeg }
        if hasRaw, !hasNonRaw { return .raw }
        return nil
    }

    var fixedSourceLabel: String? {
        fixedDisplaySource?.onlyLabel
    }

    func effectiveDisplaySource(for requested: displaySource) -> displaySource {
        fixedDisplaySource ?? requested
    }

    func displayFile(for source: displaySource) -> sourceFile? {
        if sample != nil { return nil }
        if files.count == 1 {
            let file = files[0]
            let own: displaySource = file.kind == .raw ? .raw : .jpeg
            return own == source ? file : nil
        }
        let wanted: fileKind = source == .raw ? .raw : .jpeg
        return files.first { $0.kind == wanted }
    }

    func displayRelativeName(for source: displaySource) -> String {
        if let file = displayFile(for: source) { return file.relativeName }
        if let sample { return sample.url.lastPathComponent }
        return displayName
    }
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
