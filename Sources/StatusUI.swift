// Menu bar item and notifications. Everything here runs on the main thread.
import AppKit
import UserNotifications

enum PhoneState: Equatable {
    case idle
    case waiting(String)               // phone found, storage hidden until unlocked + "Allow"
    case connected(String, URL)        // served, not mounted (ejected by the user)
    case mounted(String, URL, String)  // name, server URL, mount point
}

final class StatusUI: NSObject, NSMenuDelegate {
    static let shared = StatusUI()
    private var item: NSStatusItem?
    private(set) var state: PhoneState = .idle
    private let canNotify = Bundle.main.bundleIdentifier != nil

    var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    func install() {
        let it = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        it.menu = menu
        item = it
        refreshIcon()
        if canNotify {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    /// Thread-safe entry point for the daemon.
    func set(_ s: PhoneState) {
        DispatchQueue.main.async {
            let old = self.state
            self.state = s
            self.refreshIcon()
            switch (old, s) {
            case (_, .waiting(let n)) where old != s:
                self.notify("Allow access on your phone", "Unlock \(n), choose “File transfer” and tap “Allow”.")
            case (.waiting, .mounted(let n, _, _)), (.idle, .mounted(let n, _, _)):
                self.notify("\(n) is ready", "Your phone is in Finder under Locations.")
            default: break
            }
        }
    }

    private func refreshIcon() {
        guard let b = item?.button else { return }
        let symbol: String
        switch state {
        case .idle: symbol = "iphone.slash"
        case .waiting: symbol = "iphone.badge.exclamationmark"
        case .connected, .mounted: symbol = "iphone"
        }
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "hpdrive")
            ?? NSImage(systemSymbolName: "iphone", accessibilityDescription: "hpdrive")
        img?.isTemplate = true
        b.image = img
        b.toolTip = statusText
    }

    private var statusText: String {
        switch state {
        case .idle: return "No phone connected"
        case .waiting(let n): return "\(n): unlock it and tap “Allow”"
        case .connected(let n, _): return "\(n): connected, not mounted"
        case .mounted(let n, _, _): return "\(n): in Finder"
        }
    }

    private func notify(_ title: String, _ body: String) {
        guard canNotify else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "hpdrive.state", content: c, trigger: nil))
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        // The user may have ejected the volume from Finder: reconcile with reality.
        if case .mounted(let n, let url, _) = state, existingMounts(of: url).isEmpty { state = .connected(n, url) }
        if case .connected(let n, let url) = state, let mp = existingMounts(of: url).first { state = .mounted(n, url, mp) }
        refreshIcon()

        menu.removeAllItems()
        let head = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        menu.addItem(.separator())
        switch state {
        case .mounted:
            menu.addItem(action("Open in Finder", #selector(openFinder)))
            menu.addItem(action("Eject", #selector(eject)))
        case .connected:
            menu.addItem(action("Show in Finder", #selector(remount)))
        case .waiting:
            let hint = NSMenuItem(title: "Choose “File transfer”, then tap “Allow”", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        case .idle:
            let hint = NSMenuItem(title: "Plug in an Android phone with a USB cable", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        }
        menu.addItem(.separator())
        menu.addItem(action("Check for Updates…", #selector(checkUpdates)))
        menu.addItem(action("Show Log", #selector(showLog)))
        let about = NSMenuItem(title: "hpdrive \(version)", action: nil, keyEquivalent: "")
        about.isEnabled = false
        menu.addItem(about)
        menu.addItem(action("Quit hpdrive", #selector(quit)))
    }

    private func action(_ title: String, _ sel: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.target = self
        return i
    }

    @objc private func openFinder() {
        if case .mounted(_, _, let mp) = state { NSWorkspace.shared.open(URL(fileURLWithPath: mp)) }
    }

    @objc private func eject() {
        guard case .mounted(let n, let url, let mp) = state else { return }
        DispatchQueue.global().async {
            if unmount(mp, 0) != 0 { forceUnmount(mp) } else { try? FileManager.default.removeItem(atPath: mp) }
            self.set(.connected(n, url))
        }
    }

    @objc private func remount() {
        guard case .connected(let n, let url) = state else { return }
        DispatchQueue.global().async {
            if let mp = mount(url) {
                self.set(.mounted(n, url, mp))
                DispatchQueue.main.async { NSWorkspace.shared.open(URL(fileURLWithPath: mp)) }
            }
        }
    }

    @objc private func showLog() {
        let log = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/hpdrive.log")
        if FileManager.default.fileExists(atPath: log.path) { NSWorkspace.shared.open(log) }
    }

    @objc private func checkUpdates() {
        let api = URL(string: "https://api.github.com/repos/farhanlhsn/hpdrive/releases/latest")!
        URLSession.shared.dataTask(with: api) { data, _, _ in
            let tag = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["tag_name"] as? String
            DispatchQueue.main.async { self.showUpdate(latest: tag.map { $0.hasPrefix("v") ? String($0.dropFirst()) : $0 }) }
        }.resume()
    }

    private func showUpdate(latest: String?) {
        let a = NSAlert()
        if let l = latest, l.compare(version, options: .numeric) == .orderedDescending {
            a.messageText = "hpdrive \(l) is available"
            a.informativeText = "You have \(version). Download the new version from GitHub, then replace hpdrive in Applications."
            a.addButton(withTitle: "Download")
            a.addButton(withTitle: "Later")
            NSApp.activate(ignoringOtherApps: true)
            if a.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(URL(string: "https://github.com/farhanlhsn/hpdrive/releases/latest")!)
            }
        } else {
            a.messageText = latest == nil ? "Could not check for updates" : "hpdrive is up to date"
            a.informativeText = latest == nil ? "GitHub could not be reached. Try again later." : "You have the latest version (\(version))."
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
        }
    }

    @objc private func quit() {
        // A clean exit: launchd (KeepAlive SuccessfulExit=false) restarts hpdrive only after a crash,
        // so it stays off until the next login or until the app is opened again.
        if case .mounted(_, _, let mp) = state { forceUnmount(mp) }
        try? FileManager.default.removeItem(at: urlFile)
        exit(0)
    }
}
