// version: 1.3
// author: wilbur
// decription: 窗口级键盘、触控板手势与鼠标多击序列的统一路由

import AppKit
import Foundation

struct inputContext: Equatable, Sendable {
    let route: appRoute
    let dialog: appDialog?
    let libraryId: String?
    let revision: UUID?
    let groupId: String?
    let headIds: [String]
    let previewId: String?
    let undoStepId: UUID?
}

private enum inputKey: Equatable {
    case escape, tab, enter, space, backspace, left, right, up, down
    case text(Character)
    case other
}

private enum inputClickKind {
    case none, control, canvas
}

private struct inputSwipe {
    var accumulated: CGFloat = 0
    var triggered = false
    var last: TimeInterval = 0
    var startRoute: appRoute?
}

struct inputScroll {
    let deltaX: CGFloat
    let deltaY: CGFloat
    let precise: Bool
    let inverted: Bool
    let phase: NSEvent.Phase
    let momentum: NSEvent.Phase
    let flags: NSEvent.ModifierFlags
    let timestamp: TimeInterval
}

@MainActor
final class inputRouter {
    let gate: inputGate

    private let store: any appController
    private weak var window: NSWindow?
    private var monitors: [Any] = []

    private var heldKeys: [UInt16: UInt64] = [:]
    private var generation: UInt64 = 0
    private var lastRoute: appRoute?
    private var lastDialog: appDialog?

    private var clickKind: inputClickKind = .none
    private var pressContext: inputContext?
    private var pressToken: UInt64 = 0
    private var pressOpen = false
    private var committed = false

    private var swipe = inputSwipe()

    init(store: any appController) {
        self.store = store
        let gate = inputGate(base: store)
        self.gate = gate
        gate.router = self
    }

    func attach(to window: NSWindow) {
        detach()
        self.window = window
        heldKeys.removeAll()
        clickKind = .none
        pressContext = nil
        pressOpen = false
        committed = false
        swipe = inputSwipe()
        let mask: NSEvent.EventTypeMask = [.keyDown, .keyUp, .leftMouseDown, .leftMouseUp, .scrollWheel]
        let monitor = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            guard let self else { return event }
            switch event.type {
            case .keyDown: return handleKeyDown(event)
            case .keyUp: return handleKeyUp(event)
            case .leftMouseDown: return handleMouseDown(event)
            case .leftMouseUp: return handleMouseUp(event)
            case .scrollWheel: return handleScrollEvent(event)
            default: return event
            }
        })
        guard let monitor else { return }
        monitors.append(monitor)
    }

    func detach() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
        window = nil
    }

    func performMenu(_ action: appAction) {
        if let event = NSApp.currentEvent, event.type == .keyDown {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            guard !event.isARepeat, modifiers == .command, window?.isKeyWindow == true else { return }
        }
        perform(action)
    }

    func perform(_ action: appAction) {
        let state = store.state
        if let dialog = state.dialog {
            switch dialog {
            case .mode(.candidate):
                if state.progress != nil {
                    guard action == .cancel || action == .dismissNotice else { return }
                } else {
                    switch action {
                    case .dismissDialog, .cancel, .chooseMode, .dismissNotice: break
                    default: return
                    }
                }
            case .trashManifest:
                switch action {
                case .dismissDialog, .cancel, .dismissNotice, .toggleTrashPhoto, .toggleTrashGroup,
                     .trashRequestConfirm, .trashClearDeleteMark, .trashClearSelectedMarks,
                     .trashClearConflictMark, .trashReturnToPreview:
                    break
                default: return
                }
            case .trashConfirm:
                switch action {
                case .dismissDialog, .cancel, .dismissNotice, .trashBackToManifest, .trashConfirmSubmit:
                    break
                default: return
                }
            case .trashExecuting:
                guard action == .dismissNotice else { return }
            case .trashResult:
                switch action {
                case .dismissDialog, .cancel, .dismissNotice, .trashDismissResult, .trashReturnToPreview,
                     .trashRestoreFiles:
                    break
                default: return
                }
            default:
                switch action {
                case .dismissDialog, .cancel, .chooseMode, .chooseTemplate, .dismissNotice: break
                default: return
                }
            }
        } else if state.progress != nil, state.route != .analysis {
            guard action == .cancel || action == .dismissNotice else { return }
        } else {
            switch state.route {
            case .buffer:
                switch action {
                case .undo: guard state.canUndo else { return }
                case .back, .dismissNotice: break
                default: return
                }
            case .analysis:
                guard action == .cancel || action == .dismissNotice else { return }
            case .failure:
                switch action {
                case .back, .retry, .reimport, .cancel, .dismissNotice: break
                default: return
                }
            case .home, .preview, .groups, .review:
                if case .undo = action, !state.canUndo { return }
            }
        }
        store.send(action)
    }

    func forwardFromView(_ action: appAction) {
        if clickKind == .control, pressOpen, let pressContext {
            guard pressContext == currentContext() else { return }
            if committed, isSequenceSensitive(action) { return }
            if isSequenceSensitive(action) { committed = true }
            perform(action)
            return
        }
        perform(action)
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window, window.isKeyWindow else { return event }
        guard !isTextEditing(window) else { return event }
        syncGeneration()
        guard let key = keyToken(event) else { return event }
        let flags = event.modifierFlags
        let action = action(for: key, flags: flags)
        if event.isARepeat {
            guard let action, isRepeatable(action), heldKeys[event.keyCode] == generation else {
                return ownsKey(action, flags: flags) ? nil : event
            }
            perform(action)
            return nil
        }
        heldKeys[event.keyCode] = generation
        if menuHandles(event) { return event }
        guard let action else { return event }
        perform(action)
        return nil
    }

    private func handleKeyUp(_ event: NSEvent) -> NSEvent? {
        heldKeys[event.keyCode] = nil
        return event
    }

    private func action(for key: inputKey, flags: NSEvent.ModifierFlags) -> appAction? {
        let state = store.state
        guard !flags.contains(.control), !flags.contains(.option) else { return nil }
        let command = flags.contains(.command)
        let shift = flags.contains(.shift)

        if state.dialog != nil {
            guard !command else { return nil }
            switch state.dialog {
            case .template(let left, let right):
                switch key {
                case .left: return .chooseTemplate(left)
                case .right: return .chooseTemplate(right)
                case .escape: return .dismissDialog
                default: return nil
                }
            case .trashManifest:
                return key == .escape ? .dismissDialog : nil
            case .trashConfirm:
                return key == .escape ? .trashBackToManifest : nil
            case .trashResult:
                return key == .escape ? .trashDismissResult : nil
            case .trashExecuting:
                return nil
            default:
                break
            }
            return key == .escape ? dialogDismiss(state) : nil
        }

        if command {
            if case .text(let character) = key, !shift {
                if character == "z", state.route == .review || state.route == .buffer { return .undo }
                if character == "o" { return .openFolder }
            }
            return nil
        }
        if state.route == .buffer {
            switch key {
            case .tab, .other: return nil
            default: return .back
            }
        }

        switch key {
        case .escape: return state.route == .analysis || state.progress != nil ? .cancel : .back
        case .text("?"): return .help
        default: break
        }

        guard state.route == .preview || state.route == .review else { return nil }
        switch key {
        case .text("+"), .text("="): return .zoom(0.5)
        case .text("-"): return .zoom(-0.5)
        case .text("r"): return .fit
        default: break
        }

        if state.route == .preview {
            switch key {
            case .left: return .movePhoto(-1)
            case .right: return .movePhoto(1)
            case .space: return .toggleLike
            default: return nil
            }
        }

        if state.isComparing {
            switch key {
            case .left: return .decide(.keepLeft)
            case .right: return .decide(.keepRight)
            case .space: return .decide(.keepBoth)
            case .backspace: return .decide(.deleteBoth)
            default: return nil
            }
        }

        switch key {
        case .left, .text("a"): return .decide(.delete)
        case .right, .text("d"): return .decide(.keep)
        case .space: return .decide(.likeAndKeep)
        default: return nil
        }
    }

    private func dialogDismiss(_ state: appState) -> appAction {
        if case .mode(.candidate) = state.dialog, state.progress != nil { return .cancel }
        return .dismissDialog
    }

    private func keyToken(_ event: NSEvent) -> inputKey? {
        guard let characters = event.charactersIgnoringModifiers,
              let scalar = characters.unicodeScalars.first else { return nil }
        switch scalar.value {
        case 0x1B: return .escape
        case 0x09: return .tab
        case 0x0D, 0x03: return .enter
        case 0x20: return .space
        case 0x08, 0x7F: return .backspace
        case 0xF700: return .up
        case 0xF701: return .down
        case 0xF702: return .left
        case 0xF703: return .right
        case 0xF704...0xF7FF: return .other
        default:
            guard let first = characters.lowercased().first else { return nil }
            return .text(first)
        }
    }

    private func isTextEditing(_ window: NSWindow) -> Bool {
        guard let responder = window.firstResponder else { return false }
        if let client = responder as? NSTextInputClient, client.hasMarkedText() { return true }
        return responder is NSTextView
    }

    private func ownsKey(_ action: appAction?, flags: NSEvent.ModifierFlags) -> Bool {
        action != nil || flags.contains(.command) || flags.contains(.control)
    }

    private func isRepeatable(_ action: appAction) -> Bool {
        switch action {
        case .movePhoto, .zoom: return true
        default: return false
        }
    }

    private func isSequenceSensitive(_ action: appAction) -> Bool {
        switch action {
        case .decide, .toggleLike, .chooseTemplate, .undo, .trashRequestConfirm, .trashConfirmSubmit:
            return true
        default: return false
        }
    }

    private func syncGeneration() {
        let state = store.state
        if state.route != lastRoute || state.dialog != lastDialog {
            lastRoute = state.route
            lastDialog = state.dialog
            generation &+= 1
        }
    }

    private func menuHandles(_ event: NSEvent) -> Bool {
        guard let menu = NSApp.mainMenu else { return false }
        let meaningful: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        let flags = event.modifierFlags.intersection(meaningful)
        let characters = event.charactersIgnoringModifiers?.lowercased() ?? ""
        func scan(_ menu: NSMenu) -> Bool {
            for item in menu.items where item.isEnabled && !item.keyEquivalent.isEmpty {
                if item.keyEquivalent.lowercased() == characters,
                   item.keyEquivalentModifierMask.intersection(meaningful) == flags { return true }
            }
            return menu.items.contains { item in
                guard let submenu = item.submenu else { return false }
                return scan(submenu)
            }
        }
        return scan(menu)
    }

    private func handleMouseDown(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window, event.buttonNumber == 0 else { return event }
        let canvas = isCanvas(window, event)
        guard event.clickCount == 1 else {
            return clickKind == .control || !canvas ? nil : event
        }
        clickKind = canvas ? .canvas : .control
        pressContext = canvas ? nil : currentContext()
        pressToken &+= 1
        pressOpen = !canvas
        committed = false
        return event
    }

    private func handleMouseUp(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window, event.buttonNumber == 0 else { return event }
        if event.clickCount >= 2 { return clickKind == .control || !isCanvas(window, event) ? nil : event }
        guard clickKind == .control, pressOpen else { return event }
        let token = pressToken
        DispatchQueue.main.async { [weak self] in
            guard let self, pressToken == token else { return }
            pressOpen = false
        }
        return event
    }

    private func isCanvas(_ window: NSWindow, _ event: NSEvent) -> Bool {
        window.contentView?.hitTest(event.locationInWindow).map { $0.accessibilityIdentifier() } == "photoCanvas"
    }

    private func currentContext() -> inputContext {
        let state = store.state
        return inputContext(route: state.route,
                            dialog: state.dialog,
                            libraryId: state.library?.manifest.libraryId,
                            revision: state.library?.revision,
                            groupId: state.selectedGroupId,
                            headIds: Array(state.pendingIds.prefix(2)),
                            previewId: state.viewer.photoId,
                            undoStepId: state.selectedGroupId.flatMap { state.reviews.groups[$0]?.history.last?.id })
    }

    private func handleScrollEvent(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window, window.isKeyWindow else { return event }
        handleScroll(inputScroll(deltaX: event.scrollingDeltaX,
                                 deltaY: event.scrollingDeltaY,
                                 precise: event.hasPreciseScrollingDeltas,
                                 inverted: event.isDirectionInvertedFromDevice,
                                 phase: event.phase,
                                 momentum: event.momentumPhase,
                                 flags: event.modifierFlags,
                                 timestamp: event.timestamp))
        return event
    }

    func handleScroll(_ scroll: inputScroll) {
        guard let action = swipeAction(scroll) else { return }
        perform(action)
    }

    private func swipeAction(_ scroll: inputScroll) -> appAction? {
        let flags = scroll.flags
        guard !flags.contains(.control), !flags.contains(.command) else { return nil }
        guard scroll.momentum == [] else { return nil }

        let phase = scroll.phase
        let fresh = phase.contains(.began) || (phase == [] && scroll.timestamp - swipe.last > 0.230)
        if fresh {
            swipe.accumulated = 0
            swipe.triggered = false
            swipe.startRoute = store.state.route
        }
        swipe.last = scroll.timestamp
        if phase.contains(.ended) || phase.contains(.cancelled) {
            swipe.accumulated = 0
            return nil
        }
        guard !swipe.triggered else { return nil }

        let state = store.state
        guard state.dialog == nil, state.progress == nil,
              swipe.startRoute == state.route, state.route == .review || state.route == .buffer else {
            swipe.accumulated = 0
            return nil
        }
        let unit: CGFloat = scroll.precise ? 1 : 16
        let direction: CGFloat = scroll.inverted ? -1 : 1
        let fingerX = scroll.deltaX * unit * direction
        let fingerY = scroll.deltaY * unit * direction
        let horizontal = abs(fingerX) > abs(fingerY)
        let vertical = abs(fingerY) > abs(fingerX)
        if horizontal {
            if fingerX * swipe.accumulated < 0 { swipe.accumulated = 0 }
            swipe.accumulated += fingerX
        }

        switch state.route {
        case .buffer:
            if vertical {
                swipe.triggered = true
                return .back
            }
            guard horizontal, abs(swipe.accumulated) >= 48 else { return nil }
            swipe.triggered = true
            return .back
        case .review:
            guard !state.isComparing, !state.pendingIds.isEmpty, horizontal else { return nil }
            if swipe.accumulated >= 48 {
                swipe.triggered = true
                return .decide(.delete)
            }
            if swipe.accumulated <= -48 {
                swipe.triggered = true
                return .decide(.keep)
            }
            return nil
        default:
            return nil
        }
    }
}

@MainActor
final class inputGate: appController {
    private let base: any appController
    weak var router: inputRouter?

    init(base: any appController) {
        self.base = base
    }

    var state: appState { base.state }
    var albums: [sampleAlbum] { base.albums }
    var resourceRoot: URL { base.resourceRoot }
    var isTrashExecuting: Bool { base.isTrashExecuting }

    func requestTermination(_ reply: @escaping @MainActor @Sendable (Bool) -> Void) {
        base.requestTermination(reply)
    }

    func send(_ action: appAction) {
        guard let router else {
            base.send(action)
            return
        }
        router.forwardFromView(action)
    }

    func importDrop(_ load: @escaping @MainActor () async throws -> URL) {
        base.importDrop(load)
    }

    func image(for request: displayRequest) async throws -> displayImage {
        try await base.image(for: request)
    }
}
