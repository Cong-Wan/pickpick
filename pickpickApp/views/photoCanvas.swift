// version: 1.2
// author: wilbur
// decription: 照片画布、RGB 颜色曲线小框、画布工具条与双击、拖动输入

import AppKit
import SwiftUI

private let canvasDragThreshold: CGFloat = 3

struct photoCanvas: View {
    let store: any appController
    let photoId: String
    let role: displayRole
    let rotation: Int

    @State private var shown: (canvasKey, displayImage)?
    @State private var histogram: canvasHistogram?
    @State private var failure: canvasFailure?
    @State private var reloadCount = 0
    @State private var generation = 0

    init(store: any appController, photoId: String, role: displayRole, rotation: Int) {
        self.store = store
        self.photoId = photoId
        self.role = role
        self.rotation = rotation
    }

    var body: some View {
        let state = store.state
        let photo = state.photosById[photoId]
        let source = photo?.effectiveDisplaySource(for: state.viewer.source) ?? state.viewer.source
        let request = state.library.map {
            displayRequest(revision: $0.revision, photoId: photoId, source: source, role: role)
        }
        let key = canvasKey(request: request, invalidInputs: state.invalidInputs)
        let taskKey = canvasTaskKey(key: key, reload: reloadCount)
        GeometryReader { proxy in
            let kept = shown.flatMap { key.keeps($0.0) ? $0.1 : nil }
            let currentHistogram = histogram.flatMap { key.keeps($0.key) ? $0.value : nil }
            let histogramOrigin = histogramPlacement(canvas: proxy.size, pixels: kept?.pixels, rotation: rotation,
                                                     zoom: state.viewer.zoom, pan: state.viewer.pan)
            canvasSurface(store: store, photoId: photoId, pixels: kept?.pixels, rotation: rotation,
                          zoom: state.viewer.zoom, pan: state.viewer.pan)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .overlay { status(key: key, image: kept, source: source) }
                .overlay(alignment: .topLeading) {
                    if let currentHistogram {
                        rgbHistogramBox(histogram: currentHistogram)
                            .offset(x: histogramOrigin.x, y: histogramOrigin.y)
                            .allowsHitTesting(false)
                    }
                }
                .task(id: taskKey) { await load(key, source: source) }
                .onChange(of: key) { _, newKey in
                    if let current = shown, !newKey.keeps(current.0) { shown = nil }
                    if let current = histogram, !newKey.keeps(current.key) { histogram = nil }
                    if let current = failure, !newKey.keeps(current.key) { failure = nil }
                }
                .onDisappear {
                    shown = nil
                    histogram = nil
                }
        }
    }

    @ViewBuilder
    private func status(key: canvasKey, image: displayImage?, source: displaySource) -> some View {
        ZStack {
            if image == nil, let failure, failure.key == key {
                VStack(spacing: 12) {
                    Image(systemName: "photo")
                        .font(.system(size: 34, weight: .light))
                    Text(failure.message)
                        .font(.system(size: 12))
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                        .padding(.horizontal, 24)
                    Button("重试") { reloadCount += 1 }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier("photoCanvasRetry")
                }
                .foregroundStyle(theme.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.canvas)
            }
            VStack {
                Spacer()
                displaySourceBadge(store: store, photoId: photoId, role: role, source: source)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(theme.surface.opacity(0.92), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(theme.divider, lineWidth: 1)
                    }
                    .padding(.bottom, 12)
            }
            .allowsHitTesting(false)
        }
    }

    private func load(_ key: canvasKey, source: displaySource) async {
        generation += 1
        let currentGeneration = generation
        failure = nil
        guard let request = key.request else {
            shown = nil
            return
        }
        if let current = shown, !key.keeps(current.0) { shown = nil }
        let slot = displaySlotKey(revision: request.revision, photoId: photoId, role: role, source: source)
        displayStatusCenter.shared.begin(slot: slot, generation: currentGeneration)
        do {
            let image = try await store.image(for: request)
            try Task.checkCancellation()
            guard currentGeneration == generation, !Task.isCancelled else { return }
            guard store.state.library?.revision == request.revision,
                  store.state.invalidInputs == key.invalidInputs else { return }
            guard let photo = store.state.photosById[photoId] else { return }
            let effective = photo.effectiveDisplaySource(for: request.source)
            guard effective == request.source else { return }
            let expectedName = photo.displayRelativeName(for: request.source)
            guard image.relativeName == expectedName else {
                throw imageServiceError.invalidated(photoId: request.photoId, relativeName: expectedName)
            }
            if let file = photo.displayFile(for: request.source) {
                let expectedSource: sourceKind = file.kind == .raw ? .rawDecode : .jpeg
                guard image.source == expectedSource else {
                    throw imageServiceError.unavailable(photoId: request.photoId, relativeName: expectedName,
                                                        reason: "交付来源与选定原文件不一致")
                }
            } else if photo.sample == nil {
                throw imageServiceError.unavailable(photoId: request.photoId, relativeName: expectedName,
                                                    reason: "缺少可交付的原文件")
            }
            guard image.deliveredWidth == image.nativeWidth,
                  image.deliveredHeight == image.nativeHeight,
                  image.deliveredWidth == image.pixels.width,
                  image.deliveredHeight == image.pixels.height else {
                throw imageServiceError.unavailable(photoId: request.photoId, relativeName: image.relativeName,
                                                    reason: "交付位图不是完整原生尺寸")
            }
            shown = (key, image)
            displayStatusCenter.shared.setLoaded(slot: slot, generation: currentGeneration, info: image.sourceInfo)
            let sourceImage = histogramPixels(image: image.pixels)
            let computed = await Task.detached(priority: .utility) {
                rgbHistogram.compute(from: sourceImage.image)
            }.value
            guard !Task.isCancelled, currentGeneration == generation else { return }
            histogram = canvasHistogram(key: key, value: computed)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, currentGeneration == generation else { return }
            let message = error.localizedDescription
            failure = canvasFailure(key: key, message: message)
            displayStatusCenter.shared.setFailed(slot: slot, generation: currentGeneration, message: message)
        }
    }
}

private struct canvasFailure {
    let key: canvasKey
    let message: String
}

private struct canvasHistogram {
    let key: canvasKey
    let value: rgbHistogram
}

private struct histogramPixels: @unchecked Sendable {
    let image: CGImage
}

private struct canvasTaskKey: Equatable, Sendable {
    let key: canvasKey
    let reload: Int
}

private struct canvasKey: Equatable, Sendable {
    let request: displayRequest?
    let invalidInputs: Set<inputScope>

    func keeps(_ other: canvasKey) -> Bool {
        request?.photoId == other.request?.photoId && request?.revision == other.request?.revision
            && request?.source == other.request?.source && request?.role == other.request?.role
            && invalidInputs == other.invalidInputs
    }
}

struct displaySourceBadge: View {
    let store: any appController
    let photoId: String
    let role: displayRole
    let source: displaySource

    var body: some View {
        let state = store.state
        let photo = state.photosById[photoId]
        let effective = photo?.effectiveDisplaySource(for: source) ?? source
        let relativeName = photo?.displayRelativeName(for: effective) ?? photoId
        if let library = state.library {
            let slot = displaySlotKey(revision: library.revision, photoId: photoId, role: role, source: effective)
            let status = displayStatusCenter.shared.state(for: slot)
            let prefix = photo?.fixedSourceLabel.map { "\($0) · " } ?? ""
            Text(prefix + displaySourceBadgeText(relativeName: relativeName, status: status))
                .font(.system(size: 11))
                .foregroundStyle(theme.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(prefix + status.text)
                .allowsHitTesting(false)
        }
    }

    private func displaySourceBadgeText(relativeName: String, status: displaySlotState) -> String {
        switch status {
        case .idle:
            return "\(relativeName) · 等待载入原图"
        case .loading:
            return "\(relativeName) · 正在载入原图"
        case .queued(let text), .rendering(let text):
            return "\(relativeName) · \(text)"
        case .loaded(let info):
            return info.summaryText
        case .failed(let message):
            return "\(relativeName) · \(message)"
        }
    }
}

struct canvasPlacement {
    let scale: CGFloat
    let limit: CGSize
    let offset: CGSize

    init(canvas: CGSize, pixels: CGImage, rotation: Int, zoom: Double, pan: CGSize) {
        let turned = rotation % 180 != 0
        let width = CGFloat(turned ? pixels.height : pixels.width)
        let height = CGFloat(turned ? pixels.width : pixels.height)
        guard canvas.width > 0, canvas.height > 0, width > 0, height > 0 else {
            scale = 0
            limit = .zero
            offset = .zero
            return
        }
        scale = min(canvas.width / width, canvas.height / height) * CGFloat(zoom)
        limit = CGSize(width: max(0, (width * scale - canvas.width) / 2),
                       height: max(0, (height * scale - canvas.height) / 2))
        offset = CGSize(width: min(limit.width, max(-limit.width, pan.width)),
                        height: min(limit.height, max(-limit.height, pan.height)))
    }
}

func histogramPlacement(canvas: CGSize, pixels: CGImage?, rotation: Int, zoom: Double, pan: CGSize) -> CGPoint {
    let margin: CGFloat = 12
    let box = rgbHistogramBoxSize
    let maxX = max(margin, canvas.width - box.width - margin)
    let maxY = max(margin, canvas.height - box.height - margin)
    guard let pixels else { return CGPoint(x: margin, y: margin) }
    let placement = canvasPlacement(canvas: canvas, pixels: pixels, rotation: rotation, zoom: zoom, pan: pan)
    guard placement.scale > 0 else { return CGPoint(x: margin, y: margin) }
    let turned = rotation % 180 != 0
    let width = CGFloat(turned ? pixels.height : pixels.width) * placement.scale
    let height = CGFloat(turned ? pixels.width : pixels.height) * placement.scale
    let left = canvas.width / 2 + placement.offset.width - width / 2
    let top = canvas.height / 2 + placement.offset.height - height / 2
    return CGPoint(x: min(maxX, max(margin, left + margin)),
                   y: min(maxY, max(margin, top + margin)))
}

func canvasDraw(_ pixels: CGImage, in context: CGContext, bounds: CGRect, rotation: Int, zoom: Double, pan: CGSize) {
    let placement = canvasPlacement(canvas: bounds.size, pixels: pixels, rotation: rotation, zoom: zoom, pan: pan)
    guard placement.scale > 0 else { return }
    let width = CGFloat(pixels.width)
    let height = CGFloat(pixels.height)
    context.saveGState()
    context.clip(to: bounds)
    context.interpolationQuality = .high
    context.translateBy(x: bounds.midX + placement.offset.width, y: bounds.midY - placement.offset.height)
    context.rotate(by: -CGFloat(rotation) * .pi / 180)
    context.scaleBy(x: placement.scale, y: placement.scale)
    context.draw(pixels, in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
    context.restoreGState()
}

private struct canvasSurface: NSViewRepresentable {
    let store: any appController
    let photoId: String
    let pixels: CGImage?
    let rotation: Int
    let zoom: Double
    let pan: CGSize

    func makeNSView(context: Context) -> canvasImageView {
        let view = canvasImageView()
        view.clipsToBounds = true
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.image)
        view.setAccessibilityIdentifier("photoCanvas")
        return view
    }

    func updateNSView(_ view: canvasImageView, context: Context) {
        let enlarged = view.zoom > 1
        view.store = store
        view.photoId = photoId
        view.pixels = pixels
        view.rotation = rotation
        view.zoom = zoom
        view.pan = pan
        view.setAccessibilityLabel(store.state.photosById[photoId]?.displayName ?? photoId)
        if enlarged != (zoom > 1) { view.window?.invalidateCursorRects(for: view) }
    }
}

private final class canvasImageView: NSView {
    var store: (any appController)?
    var photoId = ""
    var pixels: CGImage? { didSet { needsDisplay = true } }
    var rotation = 0 { didSet { needsDisplay = true } }
    var zoom = 1.0 { didSet { window?.invalidateCursorRects(for: self) } }
    var pan: CGSize = .zero { didSet { needsDisplay = true } }

    private var dragOrigin: (location: CGPoint, pan: CGSize)?
    private var dragging = false

    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        discardCursorRects()
        guard zoom > 1 else { return }
        addCursorRect(bounds, cursor: dragging ? .closedHand : .openHand)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let pixels, let context = NSGraphicsContext.current?.cgContext else { return }
        canvasDraw(pixels, in: context, bounds: bounds, rotation: rotation, zoom: zoom, pan: pan)
    }

    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 1 else {
            dragOrigin = nil
            if event.clickCount == 2, canvasClickSequence.shared.acceptsSecondClick(owner: self, photoId: photoId) {
                performDoubleTap()
            }
            return
        }
        canvasClickSequence.shared.begin(owner: self, photoId: photoId)
        dragOrigin = (convert(event.locationInWindow, from: nil), store?.state.viewer.pan ?? pan)
        dragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragOrigin else { return }
        let location = convert(event.locationInWindow, from: nil)
        let delta = CGSize(width: location.x - dragOrigin.location.x, height: dragOrigin.location.y - location.y)
        guard dragging || hypot(delta.width, delta.height) >= canvasDragThreshold else { return }
        if !dragging {
            dragging = true
            canvasClickSequence.shared.markDragged()
            window?.invalidateCursorRects(for: self)
        }
        guard let store, let pixels, store.state.viewer.zoom > 1 else { return }
        let placement = canvasPlacement(canvas: bounds.size, pixels: pixels, rotation: rotation,
                                        zoom: store.state.viewer.zoom, pan: .zero)
        let target = CGSize(width: dragOrigin.pan.width + delta.width, height: dragOrigin.pan.height + delta.height)
        store.send(.pan(CGSize(width: min(placement.limit.width, max(-placement.limit.width, target.width)),
                                height: min(placement.limit.height, max(-placement.limit.height, target.height)))))
    }

    override func mouseUp(with event: NSEvent) {
        dragOrigin = nil
        guard dragging else { return }
        dragging = false
        window?.invalidateCursorRects(for: self)
    }

    override func smartMagnify(with event: NSEvent) {
        guard dragOrigin == nil, !dragging else { return }
        performDoubleTap()
    }

    private func performDoubleTap() {
        guard let store else { return }
        let state = store.state
        switch state.route {
        case .preview:
            guard state.viewer.photoId == photoId else { return }
            store.send(.toggleLike)
        case .review:
            guard !state.isComparing, state.pendingIds.first == photoId else { return }
            store.send(.decide(.likeAndKeep))
        default:
            break
        }
    }
}

@MainActor
private final class canvasClickSequence {
    static let shared = canvasClickSequence()

    private weak var owner: NSView?
    private var photoId = ""
    private var dragged = false
    private var fired = false

    func begin(owner: NSView, photoId: String) {
        self.owner = owner
        self.photoId = photoId
        dragged = false
        fired = false
    }

    func markDragged() {
        dragged = true
    }

    func acceptsSecondClick(owner: NSView, photoId: String) -> Bool {
        guard self.owner === owner, self.photoId == photoId, !dragged, !fired else { return false }
        fired = true
        return true
    }
}

struct viewerTools: View {
    let store: any appController
    let paired: Bool
    let source: displaySource
    let zoom: Double
    let fixedLabel: String?

    init(store: any appController, paired: Bool, source: displaySource, zoom: Double,
         fixedLabel: String? = nil) {
        self.store = store
        self.paired = paired
        self.source = source
        self.zoom = zoom
        self.fixedLabel = fixedLabel
    }

    var body: some View {
        HStack(spacing: 2) {
            if paired {
                viewerSourceSwitch(store: store, source: source)
                    .padding(.trailing, 12)
            } else if let fixedLabel {
                Text(fixedLabel)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.secondary)
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(viewerColor(0xEFF1F5), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .padding(.trailing, 12)
                    .help("单源照片固定显示自身原图")
            }
            tool("rotate.left", "向左旋转 90°") { store.send(.rotate(-90)) }
            tool("rotate.right", "向右旋转 90°") { store.send(.rotate(90)) }
            Rectangle()
                .fill(theme.divider)
                .frame(width: 1, height: 16)
                .padding(.horizontal, 8)
            tool("minus", "缩小 (−)") { store.send(.zoom(-0.5)) }
            viewerButton(look: .zoomLabel) {
                store.send(.fit)
            } label: { _ in
                Text(zoomLabel)
                    .monospacedDigit()
                    .frame(width: 56, height: 28)
            }
            .help("适应窗口 (R)")
            tool("plus", "放大 (+)") { store.send(.zoom(0.5)) }
        }
    }

    private var zoomLabel: String {
        guard abs(zoom - 1) > 0.0001 else { return "适应" }
        let text = String(format: "%.1f", zoom)
        return text.hasSuffix(".0") ? "\(text.dropLast(2)) 倍" : "\(text) 倍"
    }

    private func tool(_ symbol: String, _ tip: String, action: @escaping () -> Void) -> some View {
        viewerButton(action: action) { _ in
            Image(systemName: symbol)
                .font(.system(size: 16))
                .frame(width: 32, height: 30)
        }
        .help(tip)
        .accessibilityLabel(tip)
    }
}

private struct viewerSourceSwitch: View {
    let store: any appController
    let source: displaySource

    var body: some View {
        HStack(spacing: 0) {
            option("JPG", selected: source == .jpeg) { store.send(.setSource(.jpeg)) }
            option("RAW", selected: source == .raw) { store.send(.setSource(.raw)) }
                .help("从 RAW 原始数据显影")
        }
        .padding(2)
        .background(viewerColor(0xEFF1F5), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(viewerColor(0x162747, opacity: 0.024), lineWidth: 1)
        }
    }

    private func option(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        viewerButton(look: .segment(selected: selected, fontSize: 12,
                                    padding: EdgeInsets(top: 2, leading: 9, bottom: 2, trailing: 9), radius: 5),
                     action: action) { _ in
            Text(title)
        }
    }
}

func viewerColor(_ rgb: UInt32, opacity: Double = 1) -> Color {
    Color(.sRGB, red: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255,
          blue: Double(rgb & 255) / 255, opacity: opacity)
}

struct viewerKeycap: View {
    let text: String
    var size: CGFloat = 12

    var body: some View {
        Text(text)
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(viewerColor(0x505969))
            .lineLimit(1)
            .frame(minWidth: 22, minHeight: 21)
            .padding(.horizontal, 5)
            .background(theme.background, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(theme.divider, lineWidth: 1)
            }
    }
}

struct viewerButtonColors {
    let foreground: Color
    let icon: Color
}

struct viewerButtonLook {
    var padding = EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10)
    var cornerRadius: CGFloat = 8
    var borderWidth: CGFloat = 1
    var font: Font? = .system(size: 13, weight: .medium)
    var foreground = viewerColor(0x4B5360)
    var icon: Color?
    var hoverForeground = theme.text
    var hoverIcon: Color?
    var background = Color.clear
    var hoverBackground = viewerColor(0x182845, opacity: 0.043)
    var border: Color?
    var hoverBorder: Color?
    var shadowColor = Color.clear
    var shadowRadius: CGFloat = 0
    var shadowOffset: CGFloat = 0

    static let quiet = viewerButtonLook()

    static let iconOnly = viewerButtonLook(padding: EdgeInsets())

    static let undo = viewerButtonLook(foreground: theme.text)

    static let zoomLabel = viewerButtonLook(padding: EdgeInsets(), font: .system(size: 12),
                                            foreground: viewerColor(0x454C58))

    static let secondary = viewerButtonLook(padding: EdgeInsets(top: 0, leading: 18, bottom: 0, trailing: 18),
                                            font: .system(size: 14, weight: .medium),
                                            foreground: theme.text,
                                            background: theme.surface,
                                            hoverBackground: theme.background,
                                            border: viewerColor(0xD9DDE4),
                                            hoverBorder: viewerColor(0xC1CAD8),
                                            shadowColor: viewerColor(0x1E3051, opacity: 0.047),
                                            shadowRadius: 3,
                                            shadowOffset: 1)

    static let filterActive = viewerButtonLook(foreground: theme.like,
                                               icon: theme.like,
                                               hoverForeground: theme.like,
                                               hoverIcon: theme.like,
                                               background: viewerColor(0xFF809C, opacity: 0.07),
                                               hoverBackground: viewerColor(0xFF809C, opacity: 0.07))

    static let stageArrow = viewerButtonLook(padding: EdgeInsets(),
                                             cornerRadius: 21,
                                             foreground: theme.text,
                                             background: Color.white.opacity(0.9),
                                             hoverBackground: Color.white,
                                             border: Color.white.opacity(0.7),
                                             shadowColor: viewerColor(0x0E2037, opacity: 0.145),
                                             shadowRadius: 7,
                                             shadowOffset: 1)

    static let dialogClose = viewerButtonLook(padding: EdgeInsets(),
                                              cornerRadius: 14,
                                              foreground: theme.text,
                                              background: viewerColor(0xF0F2F5),
                                              hoverBackground: theme.divider)

    static let templateChoice = viewerButtonLook(padding: EdgeInsets(top: 6, leading: 6, bottom: 10, trailing: 6),
                                                 font: .system(size: 14),
                                                 foreground: theme.text,
                                                 background: theme.surface,
                                                 hoverBackground: viewerColor(0xF6F9FF),
                                                 border: theme.divider,
                                                 hoverBorder: viewerColor(0x8FB5FA))

    static let paneDelete = viewerButtonLook(padding: EdgeInsets(),
                                             foreground: theme.delete,
                                             icon: theme.delete,
                                             hoverForeground: viewerColor(0xBC2929),
                                             hoverIcon: viewerColor(0xBC2929),
                                             hoverBackground: viewerColor(0xFFF2F1),
                                             hoverBorder: viewerColor(0xE39B9B))

    static func segment(selected: Bool, fontSize: CGFloat, padding: EdgeInsets, radius: CGFloat) -> viewerButtonLook {
        viewerButtonLook(padding: padding,
                         cornerRadius: radius,
                         font: .system(size: fontSize, weight: .medium),
                         foreground: selected ? theme.accent : theme.secondary,
                         hoverForeground: selected ? theme.accent : theme.text,
                         background: selected ? theme.surface : Color.clear,
                         hoverBackground: selected ? theme.surface : Color.clear,
                         shadowColor: selected ? viewerColor(0x223C61, opacity: 0.12) : Color.clear,
                         shadowRadius: selected ? 4 : 0,
                         shadowOffset: selected ? 1 : 0)
    }

    static func decision(_ tint: viewerDecisionTint) -> viewerButtonLook {
        viewerButtonLook(padding: EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20),
                         cornerRadius: 10,
                         font: .system(size: 14, weight: .medium),
                         foreground: theme.text,
                         icon: tint.icon,
                         hoverForeground: tint.hoverForeground,
                         hoverIcon: tint.hoverForeground,
                         background: theme.surface,
                         hoverBackground: tint.hoverBackground,
                         border: viewerColor(0xD9DDE4),
                         hoverBorder: tint.hoverBorder,
                         shadowColor: viewerColor(0x1E3051, opacity: 0.047),
                         shadowRadius: 3,
                         shadowOffset: 1)
    }

    static func thumb(selected: Bool) -> viewerButtonLook {
        viewerButtonLook(padding: EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4),
                         borderWidth: 2,
                         border: selected ? theme.accent : Color.clear,
                         hoverBorder: selected ? theme.accent : viewerColor(0xA8B2C2))
    }
}

enum viewerDecisionTint {
    case delete, like, keep

    var icon: Color {
        switch self {
        case .delete: theme.delete
        case .like: theme.like
        case .keep: theme.keep
        }
    }

    var hoverForeground: Color {
        switch self {
        case .delete: viewerColor(0xBC2929)
        case .like: viewerColor(0xC02450)
        case .keep: viewerColor(0x137450)
        }
    }

    var hoverBackground: Color {
        switch self {
        case .delete: viewerColor(0xFFF2F1)
        case .like: viewerColor(0xFFF2F7)
        case .keep: viewerColor(0xEDFAF5)
        }
    }

    var hoverBorder: Color {
        switch self {
        case .delete: viewerColor(0xE39B9B)
        case .like: viewerColor(0xF1A4BB)
        case .keep: viewerColor(0x85CFB3)
        }
    }
}

struct viewerButton<Label: View>: View {
    let isEnabled: Bool
    let look: viewerButtonLook
    let action: () -> Void
    let label: (viewerButtonColors) -> Label

    @State private var hovering = false

    init(isEnabled: Bool = true, look: viewerButtonLook = viewerButtonLook(), action: @escaping () -> Void,
         @ViewBuilder label: @escaping (viewerButtonColors) -> Label) {
        self.isEnabled = isEnabled
        self.look = look
        self.action = action
        self.label = label
    }

    var body: some View {
        let foreground = hovering ? look.hoverForeground : look.foreground
        let colors = viewerButtonColors(foreground: foreground, icon: (hovering ? look.hoverIcon : look.icon) ?? foreground)
        let shape = RoundedRectangle(cornerRadius: look.cornerRadius, style: .continuous)
        Button(action: action) {
            label(colors)
                .font(look.font)
                .foregroundStyle(colors.foreground)
                .padding(look.padding)
                .background(hovering ? look.hoverBackground : look.background, in: shape)
                .overlay {
                    if let border = hovering ? look.hoverBorder ?? look.border : look.border {
                        shape.strokeBorder(border, lineWidth: look.borderWidth)
                    }
                }
                .shadow(color: look.shadowColor, radius: look.shadowRadius, x: 0, y: look.shadowOffset)
                .contentShape(shape)
        }
        .buttonStyle(viewerPressStyle())
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.38)
        .onHover { hovering = $0 && isEnabled }
        .animation(.easeOut(duration: 0.16), value: hovering)
    }
}

private struct viewerPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.16), value: configuration.isPressed)
    }
}

struct viewerHelpButton: View {
    let store: any appController
    let showsLabel: Bool

    var body: some View {
        viewerButton(look: .quiet) {
            store.send(.help)
        } label: { _ in
            HStack(spacing: 8) {
                Image(systemName: "keyboard")
                    .font(.system(size: 17))
                if showsLabel {
                    Text("快捷键")
                }
            }
            .frame(height: 34)
        }
        .padding(.trailing, -8)
        .help("快捷键 (?)")
    }
}
