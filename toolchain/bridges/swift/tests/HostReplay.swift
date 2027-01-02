import AppKit

nonisolated private func verifyNonisolatedEntrypoints() {
    let _ = TkyLiveAppKitController.runAppKitMainLoop
    TkyLiveAppKitController.postHideWindow()
}

@main
struct HostReplay {
    @MainActor static func main() throws {
        enum Failure: Error { case other }
        for mode in 0...2 {
            let waiter = tky_swift_awaiter_new(nil)!
            let cont = tky_swift_awaiter_continuation(waiter)
            if mode == 0 { tky_swift_cancel_token_cancel(cont.cancel_token) }
            tkyBridgeSwiftAsyncToC(cont) { _ in
                if mode == 1 { throw CancellationError() }
                throw Failure.other
            }
            var out = TkyOutcome(value: tky_swift_val_unit())
            let status = tky_swift_awaiter_wait(waiter, &out)
            precondition(status == (mode == 2 ? TKY_DONE_ERR : TKY_DONE_CANCELLED))
            tky_swift_release(out.value)
            tky_swift_awaiter_free(waiter)
        }
        let slab = try TkySwiftSlab(count: 1)
        slab[0] = 9
        precondition(slab[0] == 9 && slab.byteLength == 8 && !slab.isReleased)
        precondition(slab.withUnsafeRawBytes { $0.count } == 72)
        precondition(slab.withUnsafeInt64Buffer { $0.count } == 1)
        precondition(slab.withUnsafeMutableInt64Buffer { $0.count } == 1)
        let bad = TkyAppKitHost()
        bad.rootView.addSubview(NSView())
        bad.updateFrames([TkyLayoutFrame(nodeId: 4, x: 0, y: 0, width: 1, height: 1)])
        bad.teardown()
        precondition(bad.rootView.subviews.isEmpty)
        precondition(TkyHostedNSView(coder: NSKeyedArchiver(requiringSecureCoding: false)) == nil)
        let button = TkyHostedNSView(nodeId: 1, nodeKindLabel: "button", frame: .zero)
        var events = 0
        button.onClick = { _ in events += 1 }
        button.onKeyDown = { _, _, _ in events += 1 }
        button.mouseUp(with: NSEvent.mouseEvent(with: .leftMouseUp, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1,
            clickCount: 1, pressure: 0)!)
        button.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "a",
            charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)!)
        precondition(events == 2)
        let emptyError = TkyTypedError(tag: 0, message: "").toTkyErrorVal()
        precondition(TkyTypedError.fromTkyErrorVal(emptyError).message == "")
        tky_swift_release(emptyError)
        TkyOwnedVal(takingOwnershipOf: tky_swift_val_int(1)).release()
        do {
            try bad.applyLayoutFrames(from: slab)
            fatalError("misaligned record accepted")
        } catch is TkyTypedError {}
        precondition(!bad.dispatchClick(nodeId: 1))
        precondition(!bad.dispatchText(nodeId: 1, text: "x"))
        precondition(!bad.dispatchKey(nodeId: 1, key: "x", keyCode: 1))
        slab.release()
        slab.release()
        precondition(slab.isReleased && slab.retainCount == 0)
        precondition(slab.withUnsafeRawBytes { $0.isEmpty } && slab.withUnsafeInt64Buffer { $0.isEmpty } && slab.withUnsafeMutableInt64Buffer { $0.isEmpty })
        precondition(slab.headerAddress == 0 && slab.dataAddress == 0 && slab.version == 0)
        tky_swift_release(slab.retainRaw())
        precondition((try? TkySwiftSlab(count: -1)) == nil)
        let empty = try TkySwiftSlab(values: [])
        precondition(empty.count == 0)
        empty.release()
        precondition((try? TkySwiftSlab(takingOwnershipOf: tky_swift_val_int(1))) == nil)
        _ = TkyTypedError.fromTkyErrorVal(tky_swift_val_unit())
        let owned = TkyOwnedVal(retaining: tky_swift_val_int(1))
        tky_swift_release(owned.takeRaw())
        precondition(owned.isReleased)
        tky_swift_release(owned.retainCopy())
        tky_swift_release(owned.takeRaw())
        while let line = readLine() {
            let fields = line.split(separator: " ")
            let host = TkyAppKitHost()
            var clicks = 0
            host.eventHandler = { _ in clicks += 1 }
            var view: TkyHostedNSView?
            for step in fields[0] {
                switch step {
                case "m":
                    let frame = TkyLayoutFrame(nodeId: 1, x: 0, y: 0, width: 5, height: 6)
                    host.mount(tree: TkyViewNode(id: 1, kind: .button, frame: frame))
                    view = host.view(for: 1)
                    host.updateFrames([frame])
                case "c": precondition(host.dispatchClick(nodeId: 1))
                case "t": host.teardown()
                case "s": view!.simulateClick()
                default: fatalError()
                }
            }
            precondition((host.view(for: 1) != nil) == (fields[1] == "1"))
            precondition(clicks == Int(fields[2]))
            host.teardown()
        }

        // GAP-11 & GAP-12 headless verification
        let norm = TkyHotkeyManager.normalizeShortcut("Ctrl+Super+KeyJ")
        precondition(norm?.canonical == "cmd+ctrl+j")
        precondition(TkyHotkeyManager.normalizeShortcut("Option+Command+Digit5")?.canonical == "cmd+alt+5")
        precondition(TkyHotkeyManager.normalizeShortcut("invalid") == nil)

        let hkMgr = TkyHotkeyManager(useSystemCarbon: false)
        var firedHotkeys: [(String, String)] = []
        hkMgr.onHotkey = { id, shortcut in
            firedHotkeys.append((id, shortcut))
        }
        let lease1 = try hkMgr.register(id: "popup", shortcut: "Ctrl+Super+KeyJ")
        do {
            _ = try hkMgr.register(id: "dup", shortcut: "cmd+ctrl+j")
            fatalError("duplicate hotkey accepted")
        } catch TkyHotkeyError.duplicateShortcut {}
        precondition(hkMgr.simulateHotkey(shortcut: "cmd+ctrl+j"))
        precondition(firedHotkeys.count == 1 && firedHotkeys[0].0 == "popup" && firedHotkeys[0].1 == "cmd+ctrl+j")
        precondition(!hkMgr.unregister(leaseToken: lease1 + 99))
        precondition(hkMgr.unregister(leaseToken: lease1))
        precondition(hkMgr.activeCount == 0)

        let md = TkyMarkdownAttributedRenderer.render(
            "# Heading\n**Bold** *Italic* `code` <script>alert(1)</script> [bad](javascript:alert(1)) [ok](https://example.com)\n```tky\nlet x = 1"
        )
        let rendered = md.string
        precondition(rendered.contains("Heading"))
        precondition(rendered.contains("Bold"))
        precondition(rendered.contains("Italic"))
        precondition(rendered.contains("<script>alert(1)</script>"))
        precondition(rendered.contains("let x = 1"))
        var foundBadLink = false
        var foundOkLink = false
        md.enumerateAttribute(.link, in: NSRange(location: 0, length: md.length)) { val, _, _ in
            if let url = val as? URL {
                if url.scheme == "javascript" { foundBadLink = true }
                if url.absoluteString == "https://example.com" { foundOkLink = true }
            }
        }
        precondition(!foundBadLink && foundOkLink)

        let snapJson = """
        {"title":"GlossShift","toggleId":"plain_mode","toggleLabel":"Plain text","toggleOn":false,"statusText":"Ready","isError":false,"leftPane":{"id":"source","title":"Source","content":"Hello","mode":"plain","copyButtonId":"copy_source","copyButtonTitle":"Copy"},"rightPane":{"id":"translation","title":"Translation","content":"# Hi\\n**World**","mode":"markdown","copyButtonId":"copy_translation","copyButtonTitle":"Copy"},"actions":[{"id":"cancel","title":"Cancel","isEnabled":true,"isPrimary":false},{"id":"hide","title":"Hide","isEnabled":true,"isPrimary":false},{"id":"quit","title":"Quit","isEnabled":true,"isPrimary":true}]}
        """
        let snap = try TkyDesktopPanelSnapshot.fromJsonString(snapJson)
        let panel = TkyInteractivePanelView(frame: NSRect(x: 0, y: 0, width: 720, height: 440))
        var panelEvents: [TkyDesktopEvent] = []
        panel.onEvent = { ev in panelEvents.append(ev) }
        panel.applySnapshot(snap)
        precondition(panel.titleLabel.stringValue == "GlossShift")
        precondition(panel.statusLabel.stringValue == "Ready")
        precondition(panel.leftTextView.isSelectable && !panel.leftTextView.isEditable)
        precondition(panel.rightTextView.isSelectable && !panel.rightTextView.isEditable)
        precondition(panel.leftTextView.string == "Hello")
        precondition(panel.rightTextView.string.contains("World"))
        panel.simulateToggle(isOn: true)
        precondition(panel.simulateButtonClick(id: "copy_translation"))
        precondition(panel.simulateButtonClick(id: "cancel"))
        precondition(panel.simulateButtonClick(id: "hide"))
        precondition(panel.simulateButtonClick(id: "quit"))
        precondition(panelEvents == [
            .toggleChanged(id: "plain_mode", isOn: true),
            .buttonClicked(id: "copy_translation"),
            .buttonClicked(id: "cancel"),
            .buttonClicked(id: "hide"),
            .buttonClicked(id: "quit"),
        ])

        // Extended snapshot: subtitle, progress bar, dedicated statusAction separate from footer actions
        let extSnapJson = """
        {"title":"GlossShift","subtitle":"Model: plamo-3-translate-0.8b","toggleId":"plain_mode","toggleLabel":"Plain text","toggleOn":false,"statusText":"Downloading model…","isError":false,"progress":{"permille":420,"detail":"210 MB / 500 MB (42%)"},"statusAction":{"id":"cancel","title":"Cancel","isEnabled":true,"isPrimary":false},"leftPane":{"id":"source","title":"Source","content":"Hello","mode":"plain","copyButtonId":"copy_source","copyButtonTitle":"Copy"},"rightPane":{"id":"translation","title":"Translation","content":"","mode":"markdown","copyButtonId":"copy_translation","copyButtonTitle":"Copy"},"actions":[{"id":"hide","title":"Hide","isEnabled":true,"isPrimary":false},{"id":"quit","title":"Quit","isEnabled":true,"isPrimary":false}]}
        """
        let extSnap = try TkyDesktopPanelSnapshot.fromJsonString(extSnapJson)
        panelEvents.removeAll()
        panel.applySnapshot(extSnap)
        precondition(!panel.subtitleLabel.isHidden && panel.subtitleLabel.stringValue == "Model: plamo-3-translate-0.8b")
        precondition(!panel.progressIndicator.isHidden && !panel.progressIndicator.isIndeterminate && panel.progressIndicator.doubleValue == 420.0)
        precondition(!panel.progressDetailLabel.isHidden && panel.progressDetailLabel.stringValue == "210 MB / 500 MB (42%)")
        precondition(!panel.statusActionButton.isHidden && panel.statusActionButton.isEnabled && panel.actionButtons["cancel"] == nil)
        let hideBtnBefore = panel.actionButtons["hide"]
        precondition(panel.simulateButtonClick(id: "cancel"))
        precondition(panelEvents == [.buttonClicked(id: "cancel")])
        // Verify Auto Layout at standard (560x360) and compact (320x180) sizes,
        // and confirm statusAction sits in statusRow distinctly above footer actions.
        for size in [NSSize(width: 560, height: 360), NSSize(width: 320, height: 180)] {
            panel.frame = NSRect(origin: .zero, size: size)
            panel.layoutSubtreeIfNeeded()
            let cancelFrame = panel.statusActionButton.convert(panel.statusActionButton.bounds, to: panel)
            let hideFrame = hideBtnBefore!.convert(hideBtnBefore!.bounds, to: panel)
            precondition(cancelFrame.width > 0 && cancelFrame.height > 0)
            precondition(hideFrame.width > 0 && hideFrame.height > 0)
            precondition(!cancelFrame.intersects(hideFrame))
            precondition(cancelFrame.minY > hideFrame.maxY)
            let progFrame = panel.progressIndicator.convert(panel.progressIndicator.bounds, to: panel)
            precondition(progFrame.width > 0)
        }
        // Re-applying with same action IDs reuses footer buttons in-place and disables statusAction cleanly
        let cancellingSnap = TkyDesktopPanelSnapshot(
            title: "GlossShift",
            subtitle: "Model: plamo-3-translate-0.8b",
            statusText: "Cancelling…",
            progress: TkyPanelProgress(permille: nil, detail: ""),
            statusAction: TkyActionButtonSpec(id: "cancel", title: "Cancelling…", isEnabled: false),
            leftPane: extSnap.leftPane,
            rightPane: extSnap.rightPane,
            actions: extSnap.actions
        )
        panel.applySnapshot(cancellingSnap)
        precondition(panel.actionButtons["hide"] === hideBtnBefore)
        precondition(!panel.statusActionButton.isEnabled && !panel.simulateButtonClick(id: "cancel"))

        final class Collector: TkyDesktopEventSink, @unchecked Sendable {
            let lock = NSLock()
            var items: [TkyDesktopEvent] = []
            func emit(_ event: TkyDesktopEvent) {
                lock.lock()
                items.append(event)
                lock.unlock()
            }
        }
        let collector = Collector()
        let controller = TkyLiveAppKitController(useSystemCarbon: false, sink: collector)
        controller.configureWindow(TkyDesktopWindowConfig(title: "Test", defaultVisible: false, hideOnClose: true, moveToActiveSpace: true))
        precondition(!controller.isWindowVisible)
        precondition(controller.window is NSPanel)
        if let win = controller.window {
            precondition(win.collectionBehavior == [.moveToActiveSpace, .fullScreenAuxiliary])
            precondition(!win.hidesOnDeactivate)
        }
        // Toggling moveToActiveSpace retires the old NSPanel and recreates an NSWindow.
        controller.configureWindow(TkyDesktopWindowConfig(title: "Test", defaultVisible: false, hideOnClose: true, moveToActiveSpace: false))
        precondition(!(controller.window is NSPanel))
        if let win = controller.window {
            precondition(win.collectionBehavior == [])
        }
        let closeResult = controller.windowShouldClose(controller.window!)
        precondition(!closeResult && !controller.isWindowVisible)
        let t1 = controller.installTray(TkyStatusTrayConfig(tooltip: "T1", title: "T1"))
        let t2 = controller.installTray(TkyStatusTrayConfig(tooltip: "T2", title: "T2"))
        precondition(!controller.removeTray(leaseToken: t1))
        precondition(controller.removeTray(leaseToken: t2))
        controller.teardown()
        precondition(collector.items.contains(.windowClosed))

        let defaultMenu = TkyMenuItemSpec.defaults(appName: "Demo")
        precondition(defaultMenu.count == 4)
        precondition(defaultMenu.map { $0.id } == ["copy", "close_window", "", "quit"])
        let menuJson = """
        [{"id":"copy","title":"Copy","keyEquivalent":"c","modifiers":["cmd"],"isSeparator":false},{"id":"","title":"","keyEquivalent":"","modifiers":[],"isSeparator":true},{"id":"quit","title":"Quit Demo","keyEquivalent":"q","modifiers":["cmd"],"isSeparator":false}]
        """
        let decodedMenu = try TkyMenuItemSpec.arrayFromJsonString(menuJson)
        precondition(decodedMenu.count == 3 && decodedMenu[1].isSeparator && decodedMenu[2].id == "quit")
        let trayJson = """
        {"tooltip":"Demo","title":"D","iconPath":"tray-icon.svg","symbolName":null,"isTemplate":true,"menuItems":[]}
        """
        let decodedTray = try TkyStatusTrayConfig.fromJsonString(trayJson)
        precondition(decodedTray.tooltip == "Demo" && decodedTray.iconPath == "tray-icon.svg" && decodedTray.isTemplate)
        let hotkeysJson = """
        [{"id":"capture","shortcut":"cmd+ctrl+j"},{"id":"toggle","shortcut":"cmd+shift+k"}]
        """
        let decodedHotkeys = try TkyHotkeyRegistrationSpec.arrayFromJsonString(hotkeysJson)
        precondition(decodedHotkeys == [
            TkyHotkeyRegistrationSpec(id: "capture", shortcut: "cmd+ctrl+j"),
            TkyHotkeyRegistrationSpec(id: "toggle", shortcut: "cmd+shift+k"),
        ])
        precondition(TkyStatusTrayConfig.resolveTrayIconPath("") == nil)
        precondition(tkyResolveBundleResourcePath(name: "", ext: "svg") == nil)
        let axStatus = tkyCheckSystemPermissionStatus("accessibility")
        precondition(axStatus == "granted" || axStatus == "denied")
        precondition(tkyCheckSystemPermissionStatus("camera") == "unsupported")
        precondition(tkyRequestSystemPermissionStatus("screen_recording") == "unsupported")
        let onMain = try tkyCheckOsMainThread()
        precondition(onMain == true)
        verifyNonisolatedEntrypoints()
    }
}
