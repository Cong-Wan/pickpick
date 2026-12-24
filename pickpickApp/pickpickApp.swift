// version: 1.1
// author: wilbur
// decription: 应用入口、单窗口生命周期与主菜单

import AppKit
import SwiftUI

@main
@MainActor
final class pickpickApp: NSObject, NSApplicationDelegate {
    private let store: any appController
    private let router: inputRouter
    private var window: NSWindow?

    static func main() {
        let application = NSApplication.shared
        let delegate = pickpickApp()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) {
            application.run()
        }
    }

    override init() {
        let root = Bundle.main.resourceURL ?? Bundle.main.bundleURL
        let store = appStore(resourceRoot: root)
        self.store = store
        self.router = inputRouter(store: store)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMenu()
        showWindow(reopened: false)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showWindow(reopened: true) }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if store.isTrashExecuting {
            router.detach()
            store.requestTermination { reply in
                Task { @MainActor in
                    NSApp.reply(toApplicationShouldTerminate: reply)
                }
            }
            return .terminateLater
        }
        router.detach()
        store.send(.windowClosed)
        return .terminateNow
    }

    private func showWindow(reopened: Bool) {
        if let window {
            router.attach(to: window)
            if reopened { store.send(.windowReopened) }
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1360, height: 860),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "pickpick"
        window.appearance = NSAppearance(named: .aqua)
        window.contentMinSize = NSSize(width: 960, height: 640)
        window.collectionBehavior = [.fullScreenPrimary]
        window.isReleasedWhenClosed = false
        window.delegate = self
        let hosting = NSHostingView(rootView: rootView(store: router.gate))
        hosting.frame = NSRect(x: 0, y: 0, width: 1360, height: 860)
        hosting.autoresizingMask = [.width, .height]
        window.contentView = hosting
        window.setContentSize(NSSize(width: 1360, height: 860))
        window.center()
        self.window = window
        router.attach(to: window)
        window.makeKeyAndOrderFront(nil)
        if reopened { store.send(.windowReopened) }
    }

    private func makeMenu() -> NSMenu {
        let mainMenu = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 pickpick",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 pickpick", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "隐藏其他",
                                         action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "显示全部",
                        action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 pickpick", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        mainMenu.addItem(submenuItem(appMenu, title: "pickpick"))

        let fileMenu = NSMenu(title: "文件")
        let open = fileMenu.addItem(withTitle: "打开文件夹…", action: #selector(openFolder), keyEquivalent: "o")
        open.keyEquivalentModifierMask = [.command]
        open.target = self
        mainMenu.addItem(submenuItem(fileMenu, title: "文件"))

        let editMenu = NSMenu(title: "编辑")
        let undo = editMenu.addItem(withTitle: "撤回", action: #selector(undoStep), keyEquivalent: "z")
        undo.keyEquivalentModifierMask = [.command]
        undo.target = self
        mainMenu.addItem(submenuItem(editMenu, title: "编辑"))

        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        mainMenu.addItem(submenuItem(windowMenu, title: "窗口"))
        NSApp.windowsMenu = windowMenu

        let helpMenu = NSMenu(title: "帮助")
        let shortcuts = helpMenu.addItem(withTitle: "快捷键与手势", action: #selector(showShortcuts), keyEquivalent: "")
        shortcuts.target = self
        mainMenu.addItem(submenuItem(helpMenu, title: "帮助"))
        NSApp.helpMenu = helpMenu

        return mainMenu
    }

    private func submenuItem(_ submenu: NSMenu, title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func openFolder() { router.performMenu(.openFolder) }
    @objc private func undoStep() { router.performMenu(.undo) }
    @objc private func showShortcuts() { router.perform(.help) }
}

extension pickpickApp: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        router.detach()
        store.send(.windowClosed)
    }
}
