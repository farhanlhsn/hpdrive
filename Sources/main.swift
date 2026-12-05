// hpdrive: show an Android phone (MTP over USB) as a drive in Finder.
// Idles with no CPU use until a phone is plugged in; reacts to IOKit notifications.
import Foundation
import IOKit
import AppKit

let port: UInt16 = 47811
let stateDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/hpdrive")
let urlFile = stateDir.appendingPathComponent("current-url")
let usbQueue = DispatchQueue(label: "hpdrive.usb")
let workQueue = DispatchQueue(label: "hpdrive.work")

// MARK: - Mounting

/// Mount with the system WebDAV client directly (NetFS adds a ~90 s stall for local URLs).
/// The volume still shows up in Finder's sidebar under its name.
func mount(_ url: URL) -> String? {
    let name = url.lastPathComponent
    let dir = stateDir.appendingPathComponent("mnt").appendingPathComponent(name)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/sbin/mount_webdav")
    p.arguments = ["-S", "-v", name, url.absoluteString, dir.path]
    do { try p.run() } catch { log("mount_webdav: \(error)"); return nil }
    p.waitUntilExit()
    if p.terminationStatus != 0 { log("mount failed (\(p.terminationStatus)) for \(url)"); return nil }
    return dir.path
}

func forceUnmount(_ path: String) {
    if unmount(path, MNT_FORCE) != 0 { log("unmount \(path): \(String(cString: strerror(errno)))") }
    if path.hasPrefix(stateDir.path) { try? FileManager.default.removeItem(atPath: path) } // empty mount dir
}

/// Find where a URL is already mounted (e.g. after a restart of this program).
func existingMounts(of url: URL) -> [String] {
    var mnt: UnsafeMutablePointer<statfs>?
    let n = getmntinfo(&mnt, MNT_NOWAIT)
    guard n > 0, let mnt else { return [] }
    let target = url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    var out = [String]()
    for i in 0..<Int(n) {
        var s = mnt[i]
        let from = withUnsafeBytes(of: &s.f_mntfromname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        let on = withUnsafeBytes(of: &s.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        if from.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == target { out.append(on) }
    }
    return out
}

// MARK: - Phone session

final class Session {
    let service: io_service_t
    var dev: MTPDevice?
    var server: DAVServer?
    var mountPoint: String?
    var gone = false

    init(service: io_service_t) { self.service = service; IOObjectRetain(service) }

    func run() {
        // The interface may briefly be busy (e.g. another app probing it): retry.
        for attempt in 0..<10 where !gone {
            do {
                let d = try MTPDevice(service: service, queue: usbQueue) { [weak self] in
                    workQueue.async { self?.teardown(reason: "phone unplugged") }
                }
                try d.openSession()
                dev = d
                break
            } catch {
                if attempt == 9 { log("cannot open phone: \(error)"); return }
                Thread.sleep(forTimeInterval: 1)
            }
        }
        guard let dev, !gone else { return }
        log("connected: \(dev.manufacturer) \(dev.model)")

        var name = dev.friendlyName.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { name = "\(dev.manufacturer.capitalized) \(dev.model)".trimmingCharacters(in: .whitespaces) }
        if name.isEmpty { name = "Android" }
        name = name.replacingOccurrences(of: "/", with: "-")

        // Storage stays empty until the phone is unlocked and "Allow" is tapped.
        var ids = [UInt32]()
        var told = false
        while !gone && dev.alive {
            ids = (try? dev.storageIDs()) ?? []
            if !ids.isEmpty { break }
            if !told {
                log("waiting: unlock the phone and allow access to phone data")
                StatusUI.shared.set(.waiting(name))
                told = true
            }
            Thread.sleep(forTimeInterval: 2)
        }
        guard !gone, dev.alive else { return }
        let storages = ids.compactMap { try? dev.storageInfo($0) }

        let fs = PhoneFS(dev: dev, storages: storages)
        // The phone tells us when files change (new photo, delete on the phone...):
        // drop cached listings then, instead of re-reading folders on a short timer.
        dev.onEvent = { code, _ in
            switch code {
            case 0x4002, 0x4003, 0x4007, 0x400C, 0x4004, 0x4005: fs.invalidateAll()
            default: break
            }
            if debugLog { log(String(format: "event 0x%04x", code)) }
        }
        dev.startEvents()
        let srv = DAVServer(port: port, volumeName: name, fs: fs)
        do { try srv.start() } catch { log("\(error)"); return }
        server = srv
        let url = srv.mountURL
        try? url.absoluteString.write(to: urlFile, atomically: true, encoding: .utf8)

        for stale in existingMounts(of: url) { forceUnmount(stale) }
        mountPoint = mount(url)
        if let mp = mountPoint {
            log("mounted at \(mp)")
            StatusUI.shared.set(.mounted(name, url, mp))
        } else {
            StatusUI.shared.set(.connected(name, url))
        }
        if gone { teardown(reason: "phone unplugged") }
    }

    func teardown(reason: String) {
        if gone && dev == nil && server == nil { return }
        gone = true
        log(reason)
        if let mp = mountPoint { forceUnmount(mp); mountPoint = nil }
        if let url = server?.mountURL { for m in existingMounts(of: url) { forceUnmount(m) } }
        server?.stop(); server = nil
        dev?.close(); dev = nil
        try? FileManager.default.removeItem(at: urlFile)
        IOObjectRelease(service)
        StatusUI.shared.set(.idle)
    }
}

var current: Session?

func handleNewInterfaces(_ iter: io_iterator_t) {
    while case let s = IOIteratorNext(iter), s != 0 {
        workQueue.async {
            defer { IOObjectRelease(s) }
            if let c = current, !c.gone, c.dev?.alive == true { return } // one phone at a time
            let sess = Session(service: s)
            current = sess
            sess.run()
        }
    }
}

// MARK: - Entry

let args = CommandLine.arguments.dropFirst()
let inAppBundle = Bundle.main.bundlePath.hasSuffix(".app")
switch args.first {
case "mount":
    guard let s = try? String(contentsOf: urlFile, encoding: .utf8), let url = URL(string: s) else {
        print("No phone connected. Plug it in, unlock it and choose 'File transfer'."); exit(1)
    }
    if let mp = existingMounts(of: url).first { print("Already mounted at \(mp)"); exit(0) }
    if let mp = mount(url) { print("Mounted at \(mp)"); exit(0) }
    exit(1)
case "status":
    if let s = try? String(contentsOf: urlFile, encoding: .utf8), let url = URL(string: s) {
        print("Phone connected: \(url.lastPathComponent)")
        print(existingMounts(of: url).first.map { "Mounted at \($0)" } ?? "Not mounted (run: hpdrive mount)")
    } else { print("No phone connected.") }
    exit(0)
case "install":
    do { try installAgent(binary: Bundle.main.executablePath ?? CommandLine.arguments[0]); print("Installed and started (\(agentLabel)).") }
    catch { print("Install failed: \(error)"); exit(1) }
    exit(0)
case "uninstall":
    uninstallAgent(); print("Uninstalled."); exit(0)
case "run":
    break
case nil where !inAppBundle:
    break // plain binary started without arguments: run the daemon
case nil:
    runInstallerUI() // opened from Finder
default:
    print("Usage: hpdrive [run|mount|status|install|uninstall]"); exit(1)
}

signal(SIGPIPE, SIG_IGN)
try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
try? FileManager.default.removeItem(at: urlFile)

for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        // unmount without waiting on a possibly busy work queue
        if let c = current, let mp = c.mountPoint { forceUnmount(mp) }
        try? FileManager.default.removeItem(at: urlFile)
        exit(0)
    }
    src.resume()
    _ = Unmanaged.passRetained(src)
}

// Android exposes MTP as a USB interface named "MTP" (iPhones and cameras say PTP, so they are left alone).
let match = IOServiceMatching("IOUSBHostInterface") as NSMutableDictionary
match["IOPropertyMatch"] = ["kUSBString": "MTP"]
let notifyPort = IONotificationPortCreate(kIOMainPortDefault)
IONotificationPortSetDispatchQueue(notifyPort, .main)
var iterator: io_iterator_t = 0
let kr = IOServiceAddMatchingNotification(notifyPort, kIOFirstMatchNotification, match, { _, iter in
    handleNewInterfaces(iter)
}, nil, &iterator)
guard kr == KERN_SUCCESS else { log("IOKit notification failed: \(kr)"); exit(1) }
handleNewInterfaces(iterator)
log("hpdrive ready (waiting for an Android phone)")

// Menu bar item + notifications. The IOKit notifications above run on the main
// queue, which NSApplication keeps serving.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
StatusUI.shared.install()
app.run()
