// microSAMPLER Editor Librarian - menu-bar app (macOS 13+).
//
// A thin native shell around the bridge: the actual work happens in the
// launchd ROOT daemon this app registers via SMAppService (the frozen
// PyInstaller bridge in Contents/Resources/bridge/, declared by
// Contents/Library/LaunchDaemons/no.dehlimusikk.msmpl.bridge.plist).
// The user approves the background service ONCE in System Settings →
// Login Items; after that the daemon runs whenever the Mac is up, holding
// the USB device only while the editor UI is open (claim-on-demand +
// idle-release, implemented in the bridge's --daemon mode).
//
// Built by make_editor_app.sh with plain swiftc, straight from this file.
import AppKit
import Foundation
import ServiceManagement

let bridgeURL = URL(string: "http://localhost:8765")!               // opened in the browser
// status/release go to explicit IPv4 127.0.0.1 via localSession (direct, IPv4 only)
let statusURL = URL(string: "http://127.0.0.1:8765/api/status")!
let releaseURL = URL(string: "http://127.0.0.1:8765/api/release")!
let bridgePort: UInt16 = 8765
let daemonPlist = "no.dehlimusikk.msmpl.bridge.plist"

// URLSession that bypasses the system/PAC proxy and times out fast: proxy
// discovery plus an IPv6 ::1 attempt for `localhost` can stall ~60 s per request
// on some Macs. Used for the two calls that need a body; plain reachability
// uses a raw socket (bridgeIsUp).
let localSession: URLSession = {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.connectionProxyDictionary = [:]
    cfg.timeoutIntervalForRequest = 4
    return URLSession(configuration: cfg)
}()

// Is the bridge accepting connections on 127.0.0.1:bridgePort? Raw socket -
// instant and direct, skipping proxy, DNS and IPv6.
func bridgeIsUp() -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    if fd < 0 { return false }
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = bridgePort.bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    return withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    let menu = NSMenu()
    let deviceLine = NSMenuItem(title: "Bridge: checking…", action: nil, keyEquivalent: "")
    let serviceLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    var service: SMAppService { SMAppService.daemon(plistName: daemonPlist) }

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let img = NSImage(systemSymbolName: "pianokeys",
                             accessibilityDescription: "microSAMPLER") {
            statusItem.button?.image = img
        } else {
            statusItem.button?.title = "♪"
        }

        menu.delegate = self
        let open = NSMenuItem(title: "Open Editor", action: #selector(openEditor), keyEquivalent: "o")
        open.target = self
        menu.addItem(open)
        deviceLine.isEnabled = false
        menu.addItem(deviceLine)
        let release = NSMenuItem(title: "Release Device", action: #selector(releaseDevice), keyEquivalent: "")
        release.target = self
        menu.addItem(release)
        menu.addItem(NSMenuItem.separator())
        serviceLine.target = self
        menu.addItem(serviceLine)
        menu.addItem(NSMenuItem.separator())
        let quit = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem.menu = menu

        ensureService(interactive: true)
    }

    // ── background service lifecycle ─────────────────────────────────────────
    func ensureService(interactive: Bool) {
        // SMAppService needs the app at a stable path; a translocated or
        // ad-hoc location makes register() fail confusingly - so explain it first.
        // App Translocation: a quarantined app can run from a randomized
        // read-only path even though its file sits in /Applications (e.g. a
        // zip unpacked in place); the fix is de-quarantining.
        if interactive && Bundle.main.bundlePath.contains("/AppTranslocation/") {
            alert("One more step",
                  "macOS is running a temporary copy of this app (quarantine translocation), so the background service can’t be installed yet.\n\nIn Terminal, run:\nxattr -d com.apple.quarantine \"/Applications/microSAMPLER Editor Librarian.app\"\n\nIf that says “Operation not permitted”, first enable Terminal under System Settings → Privacy & Security → App Management, then run it again. Reopen this app afterwards.")
            return
        }
        if interactive && !Bundle.main.bundlePath.hasPrefix("/Applications") {
            alert("Move to Applications",
                  "Please move “microSAMPLER Editor Librarian” into the Applications folder, then open it again.\n\nmacOS only allows background services from apps installed in /Applications.")
            return
        }
        switch service.status {
        case .enabled:
            if interactive { reloadIfStaleThenOpen() }
        case .requiresApproval:
            if interactive { promptApproval() }
        default:   // .notRegistered / .notFound
            do {
                try service.register()
                if service.status == .enabled {
                    if interactive { openWhenBridgeUp() }
                } else if interactive {
                    promptApproval()
                }
            } catch {
                // For daemons, register() throws "Operation not permitted"
                // while user approval is pending: the registration landed and
                // status is .requiresApproval. That's the normal first-run
                // path.
                if service.status == .requiresApproval {
                    if interactive { promptApproval() }
                } else if interactive {
                    alert("Could not install the background service",
                          "\(error.localizedDescription)\n\nIf the app was just downloaded, move it to /Applications and open it again.")
                }
            }
        }
    }

    // The service is .enabled, but the running daemon may be a PREVIOUS app
    // version's binary: SMAppService keeps the old daemon running when the app
    // is updated, and we skip register() when already enabled - so a stale daemon
    // keeps running old code against the new on-disk bundle, which fails in
    // confusing ways (e.g. a replaced PyInstaller archive → zlib import errors).
    // Compare the running daemon's reported version to ours and reload it on a
    // mismatch; otherwise just open the editor.
    func reloadIfStaleThenOpen() {
        let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        localSession.dataTask(with: statusURL) { data, _, _ in
            var stale = false
            if let appVer = appVer, let d = data,
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let daemonVer = obj["version"] as? String {
                stale = daemonVer != appVer   // only reload when we can confirm a mismatch
            }
            DispatchQueue.main.async {
                if stale { self.reloadDaemon() } else { self.openWhenBridgeUp() }
            }
        }.resume()
    }

    func reloadDaemon() {
        // unregister + re-register makes launchd load the NEW binary; the old
        // daemon gets SIGTERM and releases the USB device cleanly on the way out.
        try? service.unregister()
        do {
            try service.register()
        } catch {
            // a throw here can mean approval is pending; the status check below handles it
        }
        switch service.status {
        case .enabled:        openWhenBridgeUp()
        case .requiresApproval: promptApproval()
        default:              openWhenBridgeUp()   // give the fresh daemon a chance
        }
    }

    func promptApproval() {
        alert("Approve the background service",
              "macOS needs a one-time approval for the microSAMPLER bridge.\n\nIn System Settings → General → Login Items & Extensions, enable “microSAMPLER Editor Librarian”, then reopen this app.")
        SMAppService.openSystemSettingsLoginItems()
    }

    @objc func toggleService() {
        if service.status == .enabled {
            let a = NSAlert()
            a.messageText = "Uninstall the background service?"
            a.informativeText = "The bridge daemon will be removed. The editor stops working until you install it again (just reopen this app)."
            a.addButton(withTitle: "Uninstall")
            a.addButton(withTitle: "Cancel")
            if a.runModal() == .alertFirstButtonReturn {
                do { try service.unregister() }
                catch { alert("Uninstall failed", error.localizedDescription) }
            }
        } else {
            ensureService(interactive: true)
        }
    }

    // ── menu actions ─────────────────────────────────────────────────────────
    @objc func openEditor() {
        if service.status == .enabled {
            openWhenBridgeUp()   // reachability-gated: opens the browser once the bridge answers
        } else {
            ensureService(interactive: true)
        }
    }

    /// Open the editor in a Chromium "app mode" window when one is installed
    /// (own window with just the page - app-like, keeps Web MIDI + downloads);
    /// otherwise the default browser. Runs off the main thread: each `open`
    /// probe waits for exit, and the menu bar has to stay responsive through a
    /// LaunchServices stall.
    func openUI() {
        DispatchQueue.global(qos: .userInitiated).async {
            for app in ["Google Chrome", "Microsoft Edge", "Brave Browser", "Chromium"] {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                p.arguments = ["-na", app, "--args", "--app=" + bridgeURL.absoluteString]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                do { try p.run() } catch { continue }
                p.waitUntilExit()
                if p.terminationStatus == 0 { return }
            }
            DispatchQueue.main.async { NSWorkspace.shared.open(bridgeURL) }
        }
    }

    @objc func releaseDevice() {
        var req = URLRequest(url: releaseURL)
        req.httpMethod = "POST"
        localSession.dataTask(with: req).resume()
    }

    func openWhenBridgeUp() {
        // poll status until the freshly-registered daemon answers, then open
        pollBridge(attempt: 0)
    }

    func pollBridge(attempt: Int) {
        if attempt > 60 {   // ~18 s - daemon should be up long before this
            // The daemon stayed silent. On a fresh install or version update
            // the usual cause is a PENDING Login-Items approval - a (re)registered
            // daemon launches only once approved - so steer there, away from a
            // dead browser page. Only fall back to the log
            // hint when the service is already approved (.enabled) yet silent.
            if service.status == .requiresApproval {
                promptApproval()
            } else {
                alert("Background service isn’t responding",
                      "The microSAMPLER bridge is installed but isn’t answering on port 8765.\n\nIf you just installed or updated the app, approve it in System Settings → General → Login Items & Extensions, then reopen this app.\n\nIf it’s already approved, check /Library/Logs/DehliMusikk/msmpl-bridge.log.")
            }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let up = bridgeIsUp()
            DispatchQueue.main.async {
                if up {
                    self.openUI()
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        self.pollBridge(attempt: attempt + 1)
                    }
                }
            }
        }
    }

    // ── live status in the menu ──────────────────────────────────────────────
    func menuWillOpen(_ menu: NSMenu) {
        switch service.status {
        case .enabled:
            serviceLine.title = "Uninstall Background Service…"
        case .requiresApproval:
            serviceLine.title = "Approve Background Service…"
        default:
            serviceLine.title = "Install Background Service"
        }
        serviceLine.action = #selector(toggleService)

        deviceLine.title = "Bridge: checking…"
        localSession.dataTask(with: statusURL) { data, _, _ in
            var line = "Bridge: not running"
            if let d = data,
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                if obj["connected"] as? Bool == true {
                    line = "Device: connected"
                } else if let err = obj["error"] as? String, !err.isEmpty {
                    line = "Device: unavailable"
                } else {
                    line = "Device: released (idle)"
                }
            }
            DispatchQueue.main.async { self.deviceLine.title = line }
        }.resume()
    }

    func alert(_ title: String, _ text: String) {
        // an .accessory (menu-bar) app sits in the background - unless it
        // activates, first-run alerts can appear behind other windows
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)      // menu-bar only (also LSUIElement)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
