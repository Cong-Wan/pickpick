// version: 1.0
// author: wilbur
// decription: 照片画布、画布工具条与双击、拖动输入

import AppKit
import SwiftUI

private let canvasMinimumLongEdge = 640
private let canvasMaximumLongEdge = 6144
private let canvasLongEdgeStep = 64
private let canvasDragThreshold: CGFloat = 3

struct photoCanvas: View {
    let store: any appController
    let photoId: String
    let role: displayRole
    let rotation: Int

    @Environment(\.displayScale) private var scale
    @State private var shown: (canvasKey, displayImage)?
    @State private var failed: canvasKey?
    @State private var limited: canvasKey?

    init(store: any appController, photoId: String, role: displayRole, rotation: Int) {
        self.store = store
        self.photoId = photoId
        self.role = role
        self.rotation = rotation
    }

    var body: some View {
        let state = store.state
        let source = state.viewer.source
        let aspect = state.photosById[photoId].flatMap { canvasAspect($0, source: source) }
        GeometryReader { proxy in
            let request = state.library.map { library in
                displayRequest(revision: library.revision, photoId: photoId, source: source, role: role,
                               longEdge: canvasLongEdge(size: proxy.size, scale: scale, zoom: state.viewer.zoom,
                                                        rotation: rotation, aspect: aspect))
            }
            let key = canvasKey(request: request, invalidInputs: state.invalidInputs)
            let kept = shown.flatMap { key.keeps($0.0) ? $0.1 : nil }
            canvasSurface(store: store, photoId: photoId, pixels: kept?.pixels, rotation: rotation,
                          zoom: state.viewer.zoom, pan: state.viewer.pan)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .overlay { status(key: key, image: kept) }
                .task(id: key) { await load(key) }
                .onDisappear { shown = nil }
        }
    }

    @ViewBuilder
    private func status(key: canvasKey, image: displayImage?) -> some View {
        if image == nil, failed == key {
            VStack(spacing: 12) {
                Image(systemName: "photo")
                    .font(.system(size: 34, weight: .light))
                Text(unavailableText)
                    .font(.system(size: 12))
            }
            .foregroundStyle(theme.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.canvas)
        } else if let notice = limited == key ? "分辨率受限，已保留当前图像" : image?.notice {
            Text(notice)
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(theme.surface.opacity(0.92), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(theme.divider, lineWidth: 1)
                }
                .padding(.bottom, 12)
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
    }

    private var unavailableText: String {
        let hasRaw = store.state.photosById[photoId]?.files.contains { $0.kind == .raw } == true
        return hasRaw && store.state.viewer.source == .raw ? "无法读取 RAW 预览" : "无法显示照片"
    }

    private func load(_ key: canvasKey) async {
        limited = nil
        guard let request = key.request else {
            shown = nil
            failed = nil
            return
        }
        if let current = shown, !key.keeps(current.0) { shown = nil }
        failed = nil
        do {
            let image = try await store.image(for: request)
            try Task.checkCancellation()
            guard store.state.library?.revision == request.revision,
                  store.state.invalidInputs == key.invalidInputs else { return }
            shown = (key, image)
        } catch imageServiceError.resolutionLimited {
            guard !Task.isCancelled else { return }
            if shown == nil { failed = key } else { limited = key }
        } catch {
            if !Task.isCancelled { failed = key }
        }
    }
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

func canvasAspect(_ photo: photoAsset, source: displaySource) -> CGSize? {
    let kind: fileKind = source == .raw ? .raw : .jpeg
    let file = photo.files.first { $0.kind == kind } ?? photo.files.first
    guard let file, file.pixelWidth > 0, file.pixelHeight > 0 else { return nil }
    return (5...8).contains(file.exifOrientation)
        ? CGSize(width: file.pixelHeight, height: file.pixelWidth)
        : CGSize(width: file.pixelWidth, height: file.pixelHeight)
}

func canvasLongEdge(size: CGSize, scale: CGFloat, zoom: Double, rotation: Int, aspect: CGSize?) -> Int {
    var limit = canvasMaximumLongEdge
    var fitLongEdge = max(size.width, size.height)
    if let aspect, aspect.width > 0, aspect.height > 0, aspect.width.isFinite, aspect.height.isFinite {
        let width = rotation % 180 == 0 ? aspect.width : aspect.height
        let height = rotation % 180 == 0 ? aspect.height : aspect.width
        let sourceLongEdge = max(aspect.width, aspect.height)
        if size.width > 0, size.height > 0 {
            fitLongEdge = min(size.width / width, size.height / height) * sourceLongEdge
        }
        limit = min(limit, max(Int(sourceLongEdge.rounded(.down)), 1))
    }
    guard size.width > 0, size.height > 0 else { return min(canvasMinimumLongEdge, limit) }
    let needed = min(fitLongEdge * CGFloat(zoom) * min(max(scale, 1), 3), CGFloat(limit))
    let stepped = (Int(needed.rounded(.up)) + canvasLongEdgeStep - 1) / canvasLongEdgeStep * canvasLongEdgeStep
    return min(max(stepped, canvasMinimumLongEdge), limit)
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

func canvasDraw(_ pixels: CGImage, in context: CGContext, bounds: CGRect, rotation: Int, zoom: Double, pan: CGSize) {
    let placement = canvasPlacement(canvas: bounds.size, pixels: pixels, rotation: rotation, zoom: zoom, pan: pan)
    guard placement.scale > 0 else { return }
    let width = CGFloat(pixels.width)
    let height = CGFloat(pixels.height)
    context.saveGState()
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

    var body: some View {
        HStack(spacing: 2) {
            if paired {
                viewerSourceSwitch(store: store, source: source)
                    .padding(.trailing, 12)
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
                Text(zoom == 1 ? "适应" : "\(Int((zoom * 100).rounded()))%")
                    .monospacedDigit()
                    .frame(width: 48, height: 28)
            }
            .help("适应窗口 (R)")
            tool("plus", "放大 (+)") { store.send(.zoom(0.5)) }
        }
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
                .help("RAW 内嵌预览图")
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
