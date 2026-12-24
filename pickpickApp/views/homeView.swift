// version: 1.1
// author: wilbur
// decription: 首页的顶栏、拖放区、示例图库和随文件操作能力变化的只读提示，以及本组页面共用的原型色值与基础控件

import ImageIO
import SwiftUI
import UniformTypeIdentifiers

enum galleryTint {
    static let quietText = hex(0x4B5360)
    static let keyText = hex(0x505969)
    static let summaryText = hex(0x495463)
    static let mutedText = hex(0x697382)
    static let buttonEdge = hex(0xD9DDE4)
    static let buttonEdgeHover = hex(0xC1CAD8)
    static let buttonShadow = hex(0x1E30510C)
    static let chipFill = hex(0xEFF1F5)
    static let chipEdge = hex(0x16274706)
    static let chipShadow = hex(0x223C611F)
    static let closeFill = hex(0xF0F2F5)
    static let quietHover = hex(0x1828450B)
    static let cardEdgeHover = hex(0xAEC9F8)
    static let cardShadow = hex(0x263C6610)
    static let modeFillHover = hex(0xF6F9FF)
    static let modeEdgeHover = hex(0x8FB5FA)
    static let dropEdge = hex(0xB5BFCE)
    static let dropEdgeHover = hex(0x6F9BE5)
    static let dropGlow = hex(0xF4F8FF)
    static let primaryEdge = hex(0x075ACE66)
    static let primaryFillHover = hex(0x105FD9)
    static let primaryShadow = hex(0x1769ED26)
    static let primaryHighlight = hex(0xFFFFFF24)
    static let badgeFill = hex(0x0C0C0FB5)
    static let badgeEdge = hex(0xFFFFFF23)
    static let badgeShadow = hex(0x16233933)
    static let overlayNear = hex(0x04050723)
    static let overlayFar = hex(0x040507CF)
    static let sampleEdge = hex(0xFFFFFF1C)
    static let sampleSubtitle = hex(0xFFFFFFE0)
    static let arrowFill = hex(0xFFFFFF19)
    static let arrowEdge = hex(0xFFFFFF30)
    static let arrowFillHover = hex(0xFFFFFF40)
    static let printShadow = hex(0x16233924)

    static func hex(_ value: UInt32) -> Color {
        let rgba = value > 0xFFFFFF ? value : (value << 8) | 0xFF
        return Color(.sRGB, red: Double(rgba >> 24) / 255, green: Double(rgba >> 16 & 255) / 255,
                     blue: Double(rgba >> 8 & 255) / 255, opacity: Double(rgba & 255) / 255)
    }
}

struct galleryGlyph: View {
    let symbol: String
    var size: CGFloat = 18
    var weight: Font.Weight = .regular

    init(_ symbol: String, size: CGFloat = 18, weight: Font.Weight = .regular) {
        self.symbol = symbol
        self.size = size
        self.weight = weight
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: weight))
            .symbolRenderingMode(.monochrome)
    }
}

struct galleryKeyCap: View {
    let text: String
    var onAccent = false

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(onAccent ? Color.white : galleryTint.keyText)
            .padding(.horizontal, 5)
            .frame(minWidth: 22)
            .frame(height: onAccent ? 20 : 21)
            .background(onAccent ? Color.white.opacity(0.1) : theme.background)
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(onAccent ? Color.white.opacity(0.34) : theme.divider, lineWidth: 1))
    }
}

struct galleryBar: View {
    let fraction: Double?
    var height: CGFloat = 5
    @State private var sliding = false

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(theme.divider)
                if let fraction {
                    Capsule().fill(theme.accent)
                        .frame(width: proxy.size.width * min(max(fraction, 0), 1))
                } else {
                    Capsule().fill(theme.accent)
                        .frame(width: proxy.size.width * 0.32)
                        .offset(x: sliding ? proxy.size.width * 0.68 : 0)
                }
            }
        }
        .frame(height: height)
        .onAppear {
            guard fraction == nil else { return }
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { sliding = true }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("进度")
        .accessibilityValue(fraction.map { "\(Int(($0 * 100).rounded()))%" } ?? "进行中")
    }
}

struct galleryQuietButton: View {
    let store: any appController
    let action: appAction
    let symbol: String
    var symbolSize: CGFloat = 18
    var title: String?
    var maxWidth: CGFloat?
    var fixedWidth: CGFloat?
    var help: String?
    @State private var hovering = false

    var body: some View {
        Button {
            store.send(action)
        } label: {
            HStack(spacing: 8) {
                galleryGlyph(symbol, size: symbolSize)
                if let title {
                    Text(title).lineLimit(1).truncationMode(.tail)
                }
            }
            .frame(maxWidth: maxWidth, alignment: .leading)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(hovering ? theme.text : galleryTint.quietText)
            .frame(width: fixedWidth, height: 34)
            .padding(.horizontal, fixedWidth == nil ? 10 : 0)
            .background(RoundedRectangle(cornerRadius: 8).fill(hovering ? galleryTint.quietHover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .modifier(galleryHelp(text: help))
    }
}

private struct galleryHelp: ViewModifier {
    let text: String?

    func body(content: Content) -> some View {
        if let text {
            content.help(text)
        } else {
            content
        }
    }
}

struct galleryActionButton: View {
    let store: any appController
    let action: appAction
    let title: String
    var prominent = false
    @State private var hovering = false

    var body: some View {
        Button {
            store.send(action)
        } label: {
            Text(title)
                .font(.system(size: 14, weight: prominent ? .semibold : .medium))
                .foregroundStyle(prominent ? Color.white : theme.text)
                .frame(height: 38)
                .padding(.horizontal, 18)
                .background {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(prominent
                              ? (hovering ? galleryTint.primaryFillHover : theme.accent)
                              : (hovering ? theme.background : theme.surface))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(prominent ? galleryTint.primaryEdge
                                     : (hovering ? galleryTint.buttonEdgeHover : galleryTint.buttonEdge), lineWidth: 1)
                }
                .shadow(color: prominent ? galleryTint.primaryShadow : galleryTint.buttonShadow,
                        radius: prominent ? 4 : 1.5, x: 0, y: prominent ? 3 : 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

struct galleryBrand: View {
    private let unit = 33.0 / 34.0

    init() {}

    var body: some View {
        HStack(spacing: 9) {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 3.1 * unit, style: .continuous)
                    .stroke(theme.accent, lineWidth: 2.6 * unit)
                    .frame(width: 19.85 * unit, height: 19.85 * unit)
                    .rotationEffect(.degrees(-10.2))
                    .position(x: 12.591 * unit, y: 15.456 * unit)
                ZStack {
                    RoundedRectangle(cornerRadius: 4.5 * unit, style: .continuous)
                        .fill(theme.accent)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4.5 * unit, style: .continuous)
                                .stroke(Color.white, lineWidth: 1.6 * unit)
                        )
                    Path { path in
                        path.move(to: CGPoint(x: 5.7 * unit, y: 11 * unit))
                        path.addLine(to: CGPoint(x: 9.4 * unit, y: 14.8 * unit))
                        path.addLine(to: CGPoint(x: 16.4 * unit, y: 7.3 * unit))
                    }
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 2.6 * unit, lineCap: .round, lineJoin: .round))
                }
                .frame(width: 22 * unit, height: 22 * unit)
                .rotationEffect(.degrees(8))
                .position(x: 20 * unit, y: 19 * unit)
            }
            .frame(width: 33, height: 33)
            Text("pickpick")
                .font(.system(size: 22, weight: .bold))
                .tracking(-0.95)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("pickpick")
    }
}

enum galleryFileActionState: Equatable, Sendable {
    case markingOnly, confirmedTrash, sampleOnly
}

enum galleryFileOperations {
    static let trashConfirmationEnabled = true
}

func galleryFileActionMode(manifest: libraryManifest?, source: groupingSource? = nil,
                           trashEnabled: Bool = galleryFileOperations.trashConfirmationEnabled) -> galleryFileActionState {
    if manifest?.isSample == true || source == .sample { return .sampleOnly }
    return trashEnabled ? .confirmedTrash : .markingOnly
}

func galleryFileActionNote(_ mode: galleryFileActionState) -> String {
    switch mode {
    case .markingOnly: return "当前只记录标记"
    case .confirmedTrash: return "确认后才移入废纸篓"
    case .sampleOnly: return "示例照片仅供挑选"
    }
}

func gallerySafetyNoteText(_ mode: galleryFileActionState) -> String {
    switch mode {
    case .markingOnly: return "本地处理，标记不移动原片"
    case .confirmedTrash: return "本地处理，标记不移动原片，确认后移入废纸篓"
    case .sampleOnly: return "示例照片仅供挑选"
    }
}

func appVersionText(bundle: Bundle = .main) -> String {
    let short = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !short.isEmpty else { return "版本未知" }
    return "版本 \(short)"
}

struct appVersionLabel: View {
    var body: some View {
        Text(appVersionText())
            .font(.system(size: 12))
            .foregroundStyle(galleryTint.mutedText)
            .monospacedDigit()
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel("应用\(appVersionText())")
    }
}

struct gallerySafetyNote: View {
    var mode: galleryFileActionState = .markingOnly

    var body: some View {
        HStack(spacing: 7) {
            galleryGlyph("checkmark.shield", size: 15)
                .accessibilityHidden(true)
            Text(gallerySafetyNoteText(mode))
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12))
        .foregroundStyle(galleryTint.mutedText)
        .accessibilityElement(children: .combine)
    }
}

struct homeView: View {
    let store: any appController
    let metrics: windowMetrics

    @State private var dragging = false
    @State private var hovering = false
    @State private var covers: [String: CGImage] = [:]

    private var art: CGFloat { min(max(138, metrics.size.height * 0.183), 174) }
    private var topBarHeight: CGFloat { metrics.short ? 54 : 64 }
    private var footHeight: CGFloat { metrics.short ? 43 : 62 }
    private var titleSize: CGFloat { min(max(23, metrics.size.height * 0.03), 28) }

    var body: some View {
        ScrollView(.vertical) {
            VStack(spacing: 0) {
                topBar
                landing
                foot
            }
        }
        .background(theme.background)
        .onDrop(of: [.fileURL], isTargeted: $dragging) { providers in
            acceptDrop(providers)
        }
        .task { await loadCovers() }
    }

    @MainActor
    private var topBar: some View {
        HStack(spacing: 16) {
            galleryBrand()
            Spacer(minLength: 0)
            HStack(spacing: 12) {
                if let library = store.state.library {
                    galleryQuietButton(store: store, action: .resumeLibrary, symbol: "folder",
                                       title: "返回 \(library.manifest.name)",
                                       maxWidth: metrics.size.width * 0.5)
                }
                galleryQuietButton(store: store, action: .help, symbol: "keyboard", symbolSize: 20,
                                   title: "快捷键", help: "快捷键 (?)")
                    .padding(.trailing, -8)
            }
        }
        .frame(height: topBarHeight)
        .padding(.horizontal, metrics.narrow ? 15 : 28)
        .background(theme.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.divider).frame(height: 1)
        }
    }

    @MainActor
    private var landing: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            VStack(spacing: 0) {
                dropZone
                examples
            }
            .frame(maxWidth: 940)
            Spacer(minLength: 0)
        }
        .frame(minHeight: max(0, metrics.size.height - topBarHeight - footHeight - (metrics.short ? 26 : 40) - 24))
        .padding(.top, metrics.short ? 26 : 40)
        .padding(.horizontal, 30)
        .padding(.bottom, 24)
    }

    @MainActor
    private var dropZone: some View {
        Button {
            store.send(.openFolder)
        } label: {
            VStack(spacing: 0) {
                prints
                Text("将照片文件夹拖到这里")
                    .font(.system(size: titleSize, weight: .semibold))
                    .tracking(titleSize * 0.02)
                    .foregroundStyle(theme.text)
                Text("支持 JPG、PNG 等图片，可读取 RAW 内嵌预览")
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondary)
                    .padding(.top, 9)
                    .help("RAW 文件支持读取 CR2、RW2 中的内嵌 JPEG")
                chooseLabel
                    .padding(.top, metrics.short ? 20 : 26)
            }
            .padding(.top, metrics.short ? 28 : 34)
            .padding(.bottom, metrics.short ? 28 : 38)
            .frame(maxWidth: .infinity, minHeight: metrics.short ? 320 : min(max(360, metrics.size.height * 0.465), 450))
            .background {
                ZStack {
                    theme.surface
                    if dragging {
                        theme.selected
                    } else {
                        RadialGradient(colors: [galleryTint.dropGlow, galleryTint.dropGlow.opacity(0)],
                                       center: UnitPoint(x: 0.5, y: 0.2), startRadius: 0,
                                       endRadius: max(metrics.size.width, metrics.size.height) * 0.58)
                    }
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 19, style: .continuous)
                    .strokeBorder(dragging ? theme.accent : (hovering ? galleryTint.dropEdgeHover : galleryTint.dropEdge),
                                  style: StrokeStyle(lineWidth: 1.5, dash: [5, 3.5]))
            }
            .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("选择照片文件夹")
        .accessibilityHint("将照片文件夹拖到这里，或点击选择文件夹")
    }

    private var chooseLabel: some View {
        HStack(spacing: 9) {
            galleryGlyph("folder", size: 19, weight: .medium)
            Text("选择文件夹").font(.system(size: 15, weight: .medium))
            galleryKeyCap(text: "⌘ O", onAccent: true).padding(.leading, 6)
        }
        .foregroundStyle(Color.white)
        .frame(height: metrics.short ? 42 : 45)
        .padding(.leading, 20)
        .padding(.trailing, 17)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(hovering || dragging ? galleryTint.primaryFillHover : theme.accent))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(galleryTint.primaryEdge, lineWidth: 1))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(LinearGradient(colors: [galleryTint.primaryHighlight, Color.clear],
                                             startPoint: .top, endPoint: .center), lineWidth: 1)
        }
        .shadow(color: galleryTint.primaryShadow, radius: 4, x: 0, y: 3)
    }

    private var prints: some View {
        let boxHeight = art * 0.82
        let printHeight = boxHeight * 0.84
        let active = hovering || dragging
        return ZStack(alignment: .bottomTrailing) {
            printImage("ridge", position: UnitPoint(x: 0, y: 0.5), width: art, height: printHeight)
                .brightness(-0.09)
                .scaleEffect(active ? 0.92 : 0.91)
                .rotationEffect(.degrees(active ? -16 : -14))
                .offset(x: art * (active ? -0.61 : -0.56), y: printHeight * (active ? 0.09 : 0.11))
            printImage("forest", position: UnitPoint(x: 1, y: 0.5), width: art, height: printHeight)
                .brightness(-0.06)
                .scaleEffect(active ? 0.92 : 0.91)
                .rotationEffect(.degrees(active ? 16 : 14))
                .offset(x: art * (active ? 0.61 : 0.56), y: printHeight * (active ? 0.09 : 0.11))
            printImage("peak", position: UnitPoint(x: 0.5, y: 0.5), width: art, height: printHeight)
                .offset(y: printHeight * (active ? -0.06 : -0.02))
            ZStack {
                Circle().fill(theme.accent)
                galleryGlyph("plus", size: 23, weight: .medium).foregroundStyle(Color.white)
            }
            .frame(width: 39, height: 39)
            .overlay(Circle().strokeBorder(Color.white, lineWidth: 3))
            .shadow(color: galleryTint.badgeShadow, radius: 3.5, x: 0, y: 3)
            .offset(x: 13, y: -boxHeight * 0.04)
        }
        .frame(width: art, height: boxHeight)
        .padding(.top, 4)
        .padding(.bottom, metrics.short ? 15 : 20)
        .animation(.easeInOut(duration: 0.3), value: active)
        .accessibilityHidden(true)
    }

    private func printImage(_ name: String, position: UnitPoint, width: CGFloat, height: CGFloat) -> some View {
        coverFill(name, position: position)
            .frame(width: width - 8, height: height - 8)
            .padding(4)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .shadow(color: galleryTint.printShadow, radius: 9.5, x: 0, y: 10)
            .shadow(color: galleryTint.printShadow, radius: 2.5, x: 0, y: 2)
    }

    private func coverFill(_ name: String, position: UnitPoint) -> some View {
        GeometryReader { proxy in
            if let image = covers[name] {
                let width = CGFloat(image.width)
                let height = CGFloat(image.height)
                let scale = max(proxy.size.width / width, proxy.size.height / height)
                let shown = CGSize(width: width * scale, height: height * scale)
                Image(decorative: image, scale: 1)
                    .resizable()
                    .frame(width: shown.width, height: shown.height)
                    .offset(x: (proxy.size.width - shown.width) * (position.x - 0.5),
                            y: (proxy.size.height - shown.height) * (position.y - 0.5))
            } else {
                theme.canvas
            }
        }
    }

    @MainActor
    private var examples: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("示例图库")
                .font(.system(size: 16, weight: .semibold))
                .tracking(0.32)
                .foregroundStyle(theme.text)
                .padding(.bottom, metrics.short ? 12 : 15)
            HStack(spacing: metrics.narrow ? 12 : 18) {
                ForEach(Array(store.albums.enumerated()), id: \.element.id) { index, album in
                    homeSampleCard(store: store, album: album, image: covers[album.cover],
                                   position: UnitPoint(x: 0.5, y: index == 1 ? 0.45 : (index == 2 ? 0.4 : 0.5)),
                                   height: min(max(140, metrics.size.height * 0.194), 188),
                                   verticalPadding: metrics.narrow ? 15 : 18,
                                   horizontalPadding: metrics.narrow ? 15 : 20,
                                   arrowSize: metrics.narrow ? 26 : 30)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, metrics.short ? 24 : min(max(26, metrics.size.height * 0.041), 44))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("示例图库")
    }

    @MainActor
    private var foot: some View {
        HStack(spacing: 12) {
            gallerySafetyNote(mode: galleryFileActionMode(manifest: store.state.manifest, source: store.state.snapshot?.source,
                                                          trashEnabled: store.state.trashEnabled))
            Spacer(minLength: 12)
            appVersionLabel()
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, metrics.narrow ? 15 : 28)
        .padding(.bottom, 12)
        .frame(height: footHeight)
    }

    @MainActor
    private func loadCovers() async {
        let names = ["ridge", "forest", "peak"] + store.albums.map(\.cover)
        let root = store.resourceRoot
        await withTaskGroup(of: (String, CGImage?).self) { group in
            for name in names {
                group.addTask { (name, await homeCoverImage(root: root, name: name)) }
            }
            for await (name, image) in group where image != nil {
                covers[name] = image
            }
        }
    }

    @MainActor
    private func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard store.state.dialog == nil else { return false }
        let urls = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard providers.count == 1, urls.count == 1 else {
            store.importDrop {
                throw libraryFailure(code: .invalid, message: "请一次拖入一个照片文件夹", inputChanges: [])
            }
            return false
        }
        let provider = urls[0]
        store.importDrop { try await homeDropDirectory(from: provider) }
        return true
    }
}

private struct homeSampleCard: View {
    let store: any appController
    let album: sampleAlbum
    let image: CGImage?
    let position: UnitPoint
    let height: CGFloat
    let verticalPadding: CGFloat
    let horizontalPadding: CGFloat
    let arrowSize: CGFloat
    @State private var hovering = false

    var body: some View {
        Button {
            store.send(.openSample(album.id))
        } label: {
            ZStack(alignment: .bottom) {
                coverImage
                    .scaleEffect(hovering ? 1.06 : 1)
                    .animation(.easeOut(duration: 0.4), value: hovering)
                LinearGradient(stops: [
                    .init(color: Color.clear, location: 0.15),
                    .init(color: galleryTint.overlayNear, location: 0.4),
                    .init(color: galleryTint.overlayFar, location: 1)
                ], startPoint: .top, endPoint: .bottom)
                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(album.name)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Color.white)
                        Text("\(album.count) 张照片 · \(album.days) 天")
                            .font(.system(size: 12))
                            .foregroundStyle(galleryTint.sampleSubtitle)
                    }
                    .shadow(color: Color.black.opacity(0.27), radius: 2, x: 0, y: 1)
                    Spacer(minLength: 0)
                    ZStack {
                        Circle().fill(hovering ? galleryTint.arrowFillHover : galleryTint.arrowFill)
                        Circle().strokeBorder(galleryTint.arrowEdge, lineWidth: 1)
                        galleryGlyph("arrow.right", size: 16).foregroundStyle(Color.white)
                    }
                    .frame(width: arrowSize, height: arrowSize)
                    .padding(.bottom, 4)
                }
                .padding(.vertical, verticalPadding)
                .padding(.horizontal, horizontalPadding)
            }
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(galleryTint.sampleEdge, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("\(album.name)，\(album.count) 张照片，\(album.days) 天")
    }

    private var coverImage: some View {
        GeometryReader { proxy in
            if let image {
                let width = CGFloat(image.width)
                let imageHeight = CGFloat(image.height)
                let scale = max(proxy.size.width / width, proxy.size.height / imageHeight)
                let shown = CGSize(width: width * scale, height: imageHeight * scale)
                Image(decorative: image, scale: 1)
                    .resizable()
                    .frame(width: shown.width, height: shown.height)
                    .offset(x: (proxy.size.width - shown.width) * (position.x - 0.5),
                            y: (proxy.size.height - shown.height) * (position.y - 0.5))
            } else {
                theme.canvas
            }
        }
    }
}

func homeCoverImage(root: URL, name: String) async -> CGImage? {
    let url = root.appending(path: "samples").appending(path: "\(name).webp")
    return await Task.detached(priority: .utility) { () -> CGImage? in
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 800,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }.value
}

@MainActor
func homeDropDirectory(from provider: NSItemProvider) async throws -> URL {
    let url = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, any Error>) in
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            if let url = item as? URL {
                continuation.resume(returning: url)
            } else if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                continuation.resume(returning: url)
            } else {
                continuation.resume(throwing: libraryFailure(
                    code: .unreadable, message: "无法读取文件夹，请点击“选择文件夹”重试", inputChanges: []))
            }
        }
    }
    let values = try await Task.detached(priority: .userInitiated) {
        try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory
    }.value
    try Task.checkCancellation()
    guard values == true else {
        throw libraryFailure(code: .invalid, message: "请拖入照片文件夹", inputChanges: [])
    }
    return url
}
