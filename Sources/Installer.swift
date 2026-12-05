// One-click install/uninstall when hpdrive.app is opened from Finder.
// The background service is a per-user LaunchAgent that runs this same binary with "run".
import AppKit

let agentLabel = "local.hpdrive"
let agentPlist = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist")
let agentLog = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/hpdrive.log")

@discardableResult
private func launchctl(_ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return -1 }
    p.waitUntilExit()
    return p.terminationStatus
}

private var guiDomain: String { "gui/\(getuid())" }

func installAgent(binary: String) throws {
    launchctl(["bootout", "\(guiDomain)/\(agentLabel)"])
    Thread.sleep(forTimeInterval: 1)
    let plist: [String: Any] = [
        "Label": agentLabel,
        "ProgramArguments": [binary, "run"],
        "RunAtLoad": true,
        "KeepAlive": ["SuccessfulExit": false],
        "LimitLoadToSessionType": "Aqua",
        "StandardOutPath": agentLog.path,
        "StandardErrorPath": agentLog.path,
    ]
    try FileManager.default.createDirectory(at: agentPlist.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: agentPlist, options: .atomic)
    let rc = launchctl(["bootstrap", guiDomain, agentPlist.path])
    guard rc == 0 else { throw NSError(domain: "hpdrive", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "launchctl bootstrap failed (\(rc))"]) }
}

func uninstallAgent() {
    launchctl(["bootout", "\(guiDomain)/\(agentLabel)"])
    try? FileManager.default.removeItem(at: agentPlist)
}

private func installedBinary() -> String? {
    guard let d = try? Data(contentsOf: agentPlist),
          let p = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any],
          let args = p["ProgramArguments"] as? [String] else { return nil }
    return args.first
}

private func agentLoaded() -> Bool { launchctl(["print", "\(guiDomain)/\(agentLabel)"]) == 0 }

@discardableResult
private func alert(_ title: String, _ text: String, buttons: [String] = ["OK"], style: NSAlert.Style = .informational) -> Int {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = text
    a.alertStyle = style
    buttons.forEach { a.addButton(withTitle: $0) }
    NSApp.activate(ignoringOtherApps: true)
    return a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
}

private let howTo = "Plug in your Android phone, unlock it, choose “File transfer” in the USB notification and tap “Allow”. The phone then appears in Finder's sidebar under Locations."

func runInstallerUI() -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let bundle = Bundle.main.bundlePath
    guard let bin = Bundle.main.executablePath else { exit(1) }

    // Running from the disk image (or a translocated copy) would leave the service
    // pointing at a path that disappears.
    if bundle.contains("/AppTranslocation/") || bundle.hasPrefix("/Volumes/") {
        alert("Move hpdrive to Applications first",
              "Drag hpdrive into your Applications folder, then open it from there.", style: .warning)
        exit(0)
    }

    if installedBinary() == bin && agentLoaded() {
        // Make sure it is actually running (the user may have chosen Quit in the menu bar).
        launchctl(["kickstart", "\(guiDomain)/\(agentLabel)"])
        let choice = alert("hpdrive is running",
                           howTo + "\n\nIt starts automatically when you log in.",
                           buttons: ["OK", "Uninstall"])
        if choice == 1 {
            uninstallAgent()
            alert("hpdrive was removed", "The background service is stopped and will not start at login. You can now move hpdrive to the Trash.")
        }
        exit(0)
    }

    do {
        try installAgent(binary: bin)
        alert("hpdrive is installed", howTo + "\n\nIt runs in the background and starts at login. Open hpdrive again to uninstall.")
    } catch {
        alert("Could not install hpdrive", error.localizedDescription, style: .critical)
        exit(1)
    }
    exit(0)
}
