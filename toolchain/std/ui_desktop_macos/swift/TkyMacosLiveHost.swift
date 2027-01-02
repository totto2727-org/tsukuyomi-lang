// Generic live macOS AppKit host and OS permissions foreign bindings for std/ui_desktop_macos.

import AppKit
import ApplicationServices
import Foundation

public func tky_macos_run_appkit_main_loop<Caps: TkyDesktopEventSinkCapProxy>(
    _ appConfigJson: String,
    _ appMenuJson: String,
    _ trayConfigJson: String,
    _ hotkeysJson: String,
    _ initialSnapshotJson: String,
    caps: Caps,
    isCancelled: () -> Bool
) async throws {
    if isCancelled() {
        throw CancellationError()
    }
    let appConfig = try TkyDesktopAppConfig.fromJsonString(appConfigJson)
    let menuItems: [TkyMenuItemSpec]? = appMenuJson.isEmpty
        ? nil
        : try TkyMenuItemSpec.arrayFromJsonString(appMenuJson)
    let trayConfig: TkyStatusTrayConfig? = trayConfigJson.isEmpty
        ? nil
        : try TkyStatusTrayConfig.fromJsonString(trayConfigJson)
    let hotkeys: [TkyHotkeyRegistrationSpec] = hotkeysJson.isEmpty
        ? []
        : try TkyHotkeyRegistrationSpec.arrayFromJsonString(hotkeysJson)
    let initialSnapshot: TkyDesktopPanelSnapshot? = initialSnapshotJson.isEmpty
        ? nil
        : try TkyDesktopPanelSnapshot.fromJsonString(initialSnapshotJson)

    let sink = TkyClosureEventSink { ev in
        do {
            try caps.DesktopEventSink_onDesktopEvent(ev.kind, ev.identifier, ev.payload)
        } catch {
            // Record sink failure to stderr without leaking event payload text.
            let msg = "tky_macos_live_host: event sink delivery failed (kind=\(ev.kind))\n"
            if let data = msg.data(using: .utf8) {
                FileHandle.standardError.write(data)
            }
        }
    }

    try await Task.detached(priority: .userInitiated) {
        try TkyLiveAppKitController.runAppKitMainLoop(
            config: appConfig,
            useSystemCarbon: true,
            sink: sink
        ) { controller in
            if let items = menuItems, !items.isEmpty {
                controller.installAppMenu(appName: appConfig.appName, items: items)
            }
            if let tray = trayConfig {
                _ = controller.installTray(tray)
            }
            if let snapshot = initialSnapshot {
                controller.panelView.applySnapshot(snapshot)
            }
            for entry in hotkeys {
                do {
                    _ = try controller.registerHotkey(id: entry.id, shortcut: entry.shortcut)
                } catch {
                    controller.eventPump.enqueue(.menuAction(id: "hotkey_register_failed:" + entry.id))
                    break
                }
            }
        }
    }.value
}

public func tky_macos_post_snapshot_json(_ json: String) -> Bool {
    do {
        try TkyLiveAppKitController.postSnapshotJson(json)
        return true
    } catch {
        return false
    }
}

public func tky_macos_post_reveal_window() {
    TkyLiveAppKitController.postRevealWindow()
}

public func tky_macos_post_hide_window() {
    TkyLiveAppKitController.postHideWindow()
}

public func tky_macos_post_stop_main_loop() {
    TkyLiveAppKitController.postStopMainLoop()
}

public func tky_macos_resolve_bundle_resource_path(_ name: String, _ ext: String) -> String {
    return tkyResolveBundleResourcePath(name: name, ext: ext) ?? ""
}

public func tky_macos_check_os_main_thread() throws -> Bool {
    return try tkyCheckOsMainThread()
}

public func tky_macos_check_system_permission(_ kindName: String) -> String {
    return tkyCheckSystemPermissionStatus(kindName)
}

public func tky_macos_request_system_permission(_ kindName: String) -> String {
    return tkyRequestSystemPermissionStatus(kindName)
}
