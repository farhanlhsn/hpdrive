// Path-based view of the phone on top of MTP handles, with a short-lived listing cache.
import Foundation

struct Entry {
    var name: String
    var storage: UInt32      // 0 = virtual root listing several storages
    var handle: UInt32       // kRootParent = root of `storage`
    var isDir: Bool
    var size: UInt64
    var modified: Date?
    var junk: Bool = false   // macOS metadata kept in memory, never sent to the phone
}

enum FSError: Error {
    case notFound, exists, notDir, isDir, forbidden, badRequest, unsupported
}

/// Finder/WebDAV metadata files: kept in memory only, never written to the phone.
func isJunkName(_ n: String) -> Bool {
    n.hasPrefix("._") || n == ".DS_Store" || n == ".localized" || n == ".hidden"
}

final class PhoneFS {
    let dev: MTPDevice
    private(set) var storages: [StorageInfo]
    private let ttl: TimeInterval = 30 // listings are also dropped on every device event
    private var cache = [String: (time: Date, items: [Entry])]()
    private var overlay = [String: (data: Data, time: Date)]()
    private var overlayBytes = 0
    private let lock = NSLock()

    init(dev: MTPDevice, storages: [StorageInfo]) {
        self.dev = dev
        self.storages = storages
    }

    var root: Entry {
        if storages.count == 1 {
            return Entry(name: "", storage: storages[0].id, handle: kRootParent, isDir: true, size: 0, modified: nil)
        }
        return Entry(name: "", storage: 0, handle: kRootParent, isDir: true, size: 0, modified: nil)
    }

    func refreshStorageInfo() {
        storages = storages.map { (try? dev.storageInfo($0.id)) ?? $0 }
    }

    private func key(_ e: Entry) -> String { "\(e.storage):\(e.handle)" }

    // MARK: Listing

    func list(_ dir: Entry, path: [String]) throws -> [Entry] {
        guard dir.isDir else { throw FSError.notDir }
        var items: [Entry]
        if dir.storage == 0 {
            var used = Set<String>()
            items = storages.map { s in
                var n = s.description.isEmpty ? "Storage" : s.description
                if used.contains(n) { n += String(format: " %04x", s.id >> 16) }
                used.insert(n)
                return Entry(name: n, storage: s.id, handle: kRootParent, isDir: true, size: 0, modified: nil)
            }
        } else {
            let k = key(dir)
            lock.lock()
            let hit = cache[k]
            lock.unlock()
            if let hit, Date().timeIntervalSince(hit.time) < ttl {
                items = hit.items
            } else {
                items = try dev.children(storage: dir.storage, parent: dir.handle).map {
                    Entry(name: $0.name, storage: $0.storage, handle: $0.handle, isDir: $0.isFolder, size: $0.size, modified: $0.modified)
                }
                lock.lock()
                if cache.count > 512 { cache.removeAll() }
                cache[k] = (Date(), items)
                lock.unlock()
            }
        }
        // add in-memory metadata files of this folder
        let prefix = path.joined(separator: "/") + "/"
        lock.lock()
        for (p, v) in overlay where p.hasPrefix(prefix) && !p.dropFirst(prefix.count).contains("/") {
            items.append(Entry(name: String(p.dropFirst(prefix.count)), storage: dir.storage, handle: 0, isDir: false,
                               size: UInt64(v.data.count), modified: v.time, junk: true))
        }
        lock.unlock()
        return items
    }

    func invalidate(_ dir: Entry) {
        lock.lock(); cache[key(dir)] = nil; lock.unlock()
    }

    func invalidateAll() {
        lock.lock(); cache.removeAll(); lock.unlock()
    }

    /// Walk a path from the root. Returns nil when missing.
    func resolve(_ path: [String]) throws -> Entry? {
        var cur = root
        for (i, seg) in path.enumerated() {
            guard cur.isDir else { return nil }
            guard let next = try list(cur, path: Array(path[..<i])).first(where: { $0.name == seg }) else { return nil }
            cur = next
        }
        return cur
    }

    // MARK: Overlay (macOS metadata)

    func overlayGet(_ path: [String]) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return overlay[path.joined(separator: "/")]?.data
    }

    func overlayPut(_ path: [String], _ data: Data) {
        lock.lock(); defer { lock.unlock() }
        let k = path.joined(separator: "/")
        overlayBytes -= overlay[k]?.data.count ?? 0
        if overlayBytes + data.count > 8 << 20 { overlay.removeAll(); overlayBytes = 0 }
        overlay[k] = (data, Date())
        overlayBytes += data.count
    }

    func overlayRemove(prefix path: [String]) {
        lock.lock(); defer { lock.unlock() }
        let k = path.joined(separator: "/")
        for p in overlay.keys where p == k || p.hasPrefix(k + "/") {
            overlayBytes -= overlay[p]!.data.count
            overlay[p] = nil
        }
    }

    func overlayMove(_ from: [String], _ to: [String]) {
        lock.lock(); defer { lock.unlock() }
        let f = from.joined(separator: "/"), t = to.joined(separator: "/")
        for p in overlay.keys where p == f || p.hasPrefix(f + "/") {
            overlay[t + p.dropFirst(f.count)] = overlay[p]
            overlay[p] = nil
        }
    }

    // MARK: Mutations

    /// Upload a new file into `dir`, replacing an existing file of the same name safely.
    func write(dir: Entry, name: String, existing: Entry?, source: ByteSource) throws {
        guard dir.storage != 0 else { throw FSError.forbidden }
        defer { invalidate(dir) }
        if let ex = existing {
            if ex.isDir { throw FSError.isDir }
            if ex.size == 0 {
                try dev.delete(ex.handle)
            } else {
                // upload under a temporary name first, so a failed upload keeps the old file
                let tmp = ".hpdrive-\(UInt32.random(in: 0...UInt32.max))-\(name)"
                let h = try upload(dir: dir, name: tmp, source: source)
                try dev.delete(ex.handle)
                try dev.rename(h, to: name)
                return
            }
        }
        _ = try upload(dir: dir, name: name, source: source)
    }

    /// Large files are sent in pieces (Android edit extension) so other Finder
    /// requests are not stuck behind one long transfer.
    private func upload(dir: Entry, name: String, source: ByteSource) throws -> UInt32 {
        let piece = 16 << 20
        if source.size > UInt64(piece), dev.canEditPartial {
            let h = try dev.upload(storage: dir.storage, parent: dir.handle, name: name, source: DataSource(Data()))
            do {
                try dev.beginEdit(h)
                var off: UInt64 = 0
                while off < source.size {
                    let n = Int(min(UInt64(piece), source.size - off))
                    try dev.sendPartial(h, offset: off, source: LimitedSource(source, n))
                    off += UInt64(n)
                }
                try dev.endEdit(h)
                return h
            } catch {
                _ = try? dev.endEdit(h)
                _ = try? dev.delete(h)
                throw error
            }
        }
        return try dev.upload(storage: dir.storage, parent: dir.handle, name: name, source: source)
    }

    func mkdir(dir: Entry, name: String) throws {
        guard dir.storage != 0 else { throw FSError.forbidden }
        _ = try dev.makeFolder(storage: dir.storage, parent: dir.handle, name: name)
        invalidate(dir)
    }

    func delete(_ e: Entry, parent: Entry) throws {
        guard e.handle != kRootParent, e.storage != 0 else { throw FSError.forbidden }
        try dev.delete(e.handle)
        invalidate(parent)
        if e.isDir { invalidate(e) }
    }

    func move(_ e: Entry, from src: Entry, to dst: Entry, name: String) throws {
        guard e.handle != kRootParent, dst.storage != 0 else { throw FSError.forbidden }
        defer { invalidate(src); invalidate(dst) }
        if src.storage == dst.storage && src.handle == dst.handle {
            if name != e.name { try dev.rename(e.handle, to: name) }
            return
        }
        guard dev.canMove, e.storage == dst.storage else { throw FSError.unsupported }
        try dev.move(e.handle, storage: dst.storage, parent: dst.handle)
        if name != e.name { try dev.rename(e.handle, to: name) }
    }

    func copy(_ e: Entry, to dst: Entry, name: String) throws {
        guard e.handle != kRootParent, dst.storage != 0, dev.canCopy else { throw FSError.unsupported }
        defer { invalidate(dst) }
        let h = try dev.copy(e.handle, storage: dst.storage, parent: dst.handle)
        if name != e.name { try dev.rename(h, to: name) }
    }
}

/// Exposes the next `n` bytes of another source.
final class LimitedSource: ByteSource {
    private let src: ByteSource
    private var left: Int
    let size: UInt64
    init(_ s: ByteSource, _ n: Int) { src = s; left = n; size = UInt64(n) }
    func read(into buf: UnsafeMutableRawPointer, max: Int) throws -> Int {
        let n = try src.read(into: buf, max: min(max, left))
        left -= n
        return n
    }
}
