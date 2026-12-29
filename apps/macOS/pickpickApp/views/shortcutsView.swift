// version: 1.1
// author: wilbur
// decription: 快捷键与手势说明弹窗内容

import SwiftUI

private struct shortcutEntry: Identifiable, Sendable {
    let id: String
    let text: String
    let keys: [String]
}

private struct shortcutSection: Identifiable, Sendable {
    let id: String
    let title: String
    let entries: [shortcutEntry]
}

private let shortcutSections: [shortcutSection] = [
    shortcutSection(id: "general", title: "通用", entries: [
        shortcutEntry(id: "open", text: "选择文件夹", keys: ["⌘", "O"]),
        shortcutEntry(id: "help", text: "快捷键与手势", keys: ["?"]),
        shortcutEntry(id: "back", text: "返回或关闭", keys: ["Esc"]),
        shortcutEntry(id: "cancel", text: "扫描、复核或分析期间取消", keys: ["Esc"]),
        shortcutEntry(id: "zoom", text: "放大 / 缩小 / 适应窗口", keys: ["+", "−", "R"]),
        shortcutEntry(id: "rotate", text: "旋转 90° 用工具栏按钮，放大后拖拽平移", keys: [])
    ]),
    shortcutSection(id: "preview", title: "预览", entries: [
        shortcutEntry(id: "move", text: "上一张 / 下一张", keys: ["←", "→"]),
        shortcutEntry(id: "like", text: "切换喜欢 · 画布双击 · 双指双击", keys: ["空格"])
    ]),
    shortcutSection(id: "normal", title: "正常组", entries: [
        shortcutEntry(id: "delete", text: "标记待删除 · 双指左滑", keys: ["←", "A"]),
        shortcutEntry(id: "keep", text: "保留 · 双指右滑", keys: ["→", "D"]),
        shortcutEntry(id: "likeKeep", text: "喜欢并保留 · 画布双击 · 双指双击", keys: ["空格"])
    ]),
    shortcutSection(id: "similar", title: "相似组", entries: [
        shortcutEntry(id: "side", text: "保留左侧 / 保留右侧", keys: ["←", "→"]),
        shortcutEntry(id: "both", text: "两张都保留", keys: ["空格"]),
        shortcutEntry(id: "none", text: "两张都标记待删除", keys: ["⌫"]),
        shortcutEntry(id: "pane", text: "单侧标记待删除等于保留另一侧", keys: [])
    ]),
    shortcutSection(id: "undo", title: "撤回", entries: [
        shortcutEntry(id: "undo", text: "撤回上一步（挑选与缓冲页，有历史时）", keys: ["⌘", "Z"]),
        shortcutEntry(id: "template", text: "模板窗口选择左侧 / 右侧", keys: ["←", "→"]),
        shortcutEntry(id: "templateCancel", text: "模板窗口取消", keys: ["Esc"]),
        shortcutEntry(id: "buffer", text: "缓冲页点击空白、按其他普通按键或新手势返回分组", keys: [])
    ])
]

struct shortcutsView: View {
    let store: any appController
    let metrics: windowMetrics

    @State private var contentHeight: CGFloat = 0

    private var cardWidth: CGFloat { min(474, metrics.size.width * 0.94) }
    private var maxHeight: CGFloat { metrics.size.height * 0.9 }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                head
                ForEach(shortcutSections) { section($0) }
                foot
                    .padding(.top, 21)
            }
            .padding(26)
            .frame(width: cardWidth, alignment: .leading)
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { contentHeight = proxy.size.height }
                        .onChange(of: proxy.size.height) { _, value in contentHeight = value }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: cardWidth, height: min(contentHeight > 0 ? contentHeight : 420, maxHeight))
        .background(theme.surface)
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color.white.opacity(0.85), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: viewerColor(0x192740, opacity: 0.2), radius: 40, x: 0, y: 24)
        .shadow(color: viewerColor(0x192740, opacity: 0.08), radius: 6, x: 0, y: 3)
    }

    private var head: some View {
        HStack(spacing: 12) {
            Text("快捷键与手势")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(theme.text)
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
    }

    private func section(_ item: shortcutSection) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(item.title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.accent)
                .padding(.bottom, 5)
            ForEach(item.entries) { entry in
                HStack(spacing: 5) {
                    Text(entry.text)
                        .font(.system(size: 13))
                        .foregroundStyle(theme.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ForEach(entry.keys, id: \.self) { key in
                        viewerKeycap(text: key)
                    }
                }
                .frame(height: 30)
            }
        }
        .padding(.top, 14)
        .padding(.bottom, 11)
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.divider).frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.title)
    }

    private var foot: some View {
        HStack(alignment: .top, spacing: 8) {
            galleryGlyph("trackpad", size: 15)
                .foregroundStyle(theme.secondary)
                .padding(.top, 2)
            Text("手势方向按 macOS 自然滚动设置；双指双击不可用时可用空格或鼠标双击。弹窗期间输入只作用于当前弹窗。")
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
        }
    }
}
