// MTP (Media Transfer Protocol) client over USB, written directly on IOUSBHost.
// No adb, no libusb, no kernel extension.
import Foundation
import IOKit
import IOUSBHost

enum MTPError: Error, CustomStringConvertible {
    case usb(String)
    case proto(String)
    case response(UInt16)
    case disconnected

    var description: String {
        switch self {
        case .usb(let s): return "USB: \(s)"
        case .proto(let s): return "MTP protocol: \(s)"
        case .response(let c): return String(format: "MTP response 0x%04x", c)
        case .disconnected: return "device disconnected"
        }
    }
}

enum Op {
    static let getDeviceInfo: UInt16 = 0x1001, openSession: UInt16 = 0x1002, closeSession: UInt16 = 0x1003
    static let getStorageIDs: UInt16 = 0x1004, getStorageInfo: UInt16 = 0x1005
    static let getObjectHandles: UInt16 = 0x1007, getObjectInfo: UInt16 = 0x1008, getObject: UInt16 = 0x1009
    static let deleteObject: UInt16 = 0x100B, sendObjectInfo: UInt16 = 0x100C, sendObject: UInt16 = 0x100D
    static let getDevicePropValue: UInt16 = 0x1015
    static let moveObject: UInt16 = 0x1019, copyObject: UInt16 = 0x101A, getPartialObject: UInt16 = 0x101B
    static let getObjectPropValue: UInt16 = 0x9803, setObjectPropValue: UInt16 = 0x9804, getObjectPropList: UInt16 = 0x9805
    static let getPartialObject64: UInt16 = 0x95C1
}

enum Prop {
    static let storageID: UInt16 = 0xDC01, format: UInt16 = 0xDC02, size: UInt16 = 0xDC04
    static let fileName: UInt16 = 0xDC07, dateModified: UInt16 = 0xDC09, parent: UInt16 = 0xDC0B
}

let kFormatFolder: UInt16 = 0x3001
let kFormatUndefined: UInt16 = 0x3000
let kRootParent: UInt32 = 0xFFFF_FFFF
let kRespOK: UInt16 = 0x2001

// MARK: - Byte helpers (little endian, PTP strings)

struct ByteReader {
    private let d: [UInt8]
    private var i = 0
    init(_ data: Data) { d = [UInt8](data) }
    var atEnd: Bool { i >= d.count }

    private mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
        guard n >= 0, i + n <= d.count else { throw MTPError.proto("short dataset") }
        defer { i += n }
        return d[i..<(i + n)]
    }
    mutating func u8() throws -> UInt8 { try take(1).first! }
    mutating func u16() throws -> UInt16 { try take(2).reversed().reduce(0) { $0 << 8 | UInt16($1) } }
    mutating func u32() throws -> UInt32 { try take(4).reversed().reduce(0) { $0 << 8 | UInt32($1) } }
    mutating func u64() throws -> UInt64 { try take(8).reversed().reduce(0) { $0 << 8 | UInt64($1) } }
    mutating func skip(_ n: Int) throws { _ = try take(n) }
    mutating func str() throws -> String {
        let n = Int(try u8())
        if n == 0 { return "" }
        let raw = try take(n * 2)
        var units = [UInt16]()
        units.reserveCapacity(n)
        var it = raw.makeIterator()
        while let lo = it.next(), let hi = it.next() { units.append(UInt16(hi) << 8 | UInt16(lo)) }
        if units.last == 0 { units.removeLast() }
        return String(decoding: units, as: UTF16.self)
    }
    mutating func u16Array() throws -> [UInt16] { let n = try u32(); return try (0..<n).map { _ in try u16() } }
    mutating func u32Array() throws -> [UInt32] { let n = try u32(); return try (0..<n).map { _ in try u32() } }

    /// Skip one value of the given PTP datatype.
    mutating func skipValue(_ type: UInt16) throws {
        switch type {
        case 0x0001, 0x0002: try skip(1)
        case 0x0003, 0x0004: try skip(2)
        case 0x0005, 0x0006: try skip(4)
        case 0x0007, 0x0008: try skip(8)
        case 0x0009, 0x000A: try skip(16)
        case 0xFFFF: _ = try str()
        default:
            if type & 0x4000 != 0 {
                let n = try u32()
                for _ in 0..<n { try skipValue(type & ~0x4000) }
            } else { throw MTPError.proto(String(format: "unknown datatype 0x%04x", type)) }
        }
    }
    /// Read an unsigned integer value of the given datatype.
    mutating func uint(_ type: UInt16) throws -> UInt64 {
        switch type {
        case 0x0001, 0x0002: return UInt64(try u8())
        case 0x0003, 0x0004: return UInt64(try u16())
        case 0x0005, 0x0006: return UInt64(try u32())
        case 0x0007, 0x0008: return try u64()
        default: try skipValue(type); return 0
        }
    }
}

struct ByteWriter {
    var data = Data()
    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func str(_ s: String) {
        if s.isEmpty { u8(0); return }
        let units = Array(s.utf16.prefix(254))
        u8(UInt8(units.count + 1))
        units.forEach { u16($0) }
        u16(0)
    }
}

/// MTP date string "YYYYMMDDThhmmss[.s][Z|+hhmm]" -> Date (device local time when no zone).
func parseMTPDate(_ s: String) -> Date? {
    let digits = s.filter { $0.isNumber }
    guard digits.count >= 14 else { return nil }
    let a = Array(digits)
    func num(_ r: Range<Int>) -> Int { Int(String(a[r])) ?? 0 }
    var c = DateComponents()
    c.year = num(0..<4); c.month = num(4..<6); c.day = num(6..<8)
    c.hour = num(8..<10); c.minute = num(10..<12); c.second = num(12..<14)
    c.timeZone = s.hasSuffix("Z") ? TimeZone(identifier: "UTC") : TimeZone.current
    return Calendar(identifier: .gregorian).date(from: c)
}

// MARK: - Model

struct MTPObject {
    var handle: UInt32
    var storage: UInt32
    var parent: UInt32
    var name: String
    var format: UInt16
    var size: UInt64
    var modified: Date?
    var isFolder: Bool { format == kFormatFolder }
}

struct StorageInfo {
    var id: UInt32
    var capacity: UInt64
    var free: UInt64
    var description: String
}

/// Something that supplies the bytes of an upload.
protocol ByteSource {
    var size: UInt64 { get }
    /// Fill up to `max` bytes; return the count. Returning 0 before `size` bytes is an error.
    func read(into buf: UnsafeMutableRawPointer, max: Int) throws -> Int
}

// MARK: - Device

final class MTPDevice {
    private var intf: IOUSBHostInterface?
    private var inPipe: IOUSBHostPipe!
    private var eventPipe: IOUSBHostPipe?
    private let eventBuf = NSMutableData(length: 64)!
    /// Called (on the USB queue) for device events such as ObjectAdded (0x4002) or ObjectRemoved (0x4003).
    var onEvent: ((UInt16, [UInt32]) -> Void)?
    private var outPipe: IOUSBHostPipe!
    private var maxPacket = 512
    private let chunk = 512 * 1024
    private var inBuf: NSMutableData!
    /// One persistent send buffer (like inBuf). Creating a new NSData per USB request made
    /// IOUSBHost set up fresh memory each time, which piled up as GBs during big uploads.
    private var outBuf: NSMutableData!
    private var tid: UInt32 = 0
    private var needsResync = false

    /// Serialises every transaction: MTP allows only one at a time.
    let lock = NSLock()
    private(set) var alive = true

    private(set) var ops = Set<UInt16>()
    private(set) var manufacturer = ""
    private(set) var model = ""
    private(set) var friendlyName = ""
    private(set) var vendorExtension = ""

    init(service: io_service_t, queue: DispatchQueue, onGone: @escaping () -> Void) throws {
        let terminated: UInt32 = 0xE000_0010 // kIOMessageServiceIsTerminated
        let i: IOUSBHostInterface
        do {
            i = try IOUSBHostInterface(__ioService: service, options: [], queue: queue) { [weak self] _, type, _ in
                if type == terminated {
                    self?.alive = false
                    onGone()
                }
            }
        } catch { throw MTPError.usb("cannot open MTP interface: \(error.localizedDescription)") }
        intf = i
        for a in 1...15 {
            if outPipe == nil, let p = try? i.copyPipe(withAddress: a), p.descriptors.pointee.descriptor.bmAttributes & 3 == 2 {
                outPipe = p
                maxPacket = max(64, Int(p.descriptors.pointee.descriptor.wMaxPacketSize & 0x7FF))
            }
            if eventPipe == nil, let p = try? i.copyPipe(withAddress: 0x80 | a), p.descriptors.pointee.descriptor.bmAttributes & 3 == 3 {
                eventPipe = p
            }
            if inPipe == nil, let p = try? i.copyPipe(withAddress: 0x80 | a), p.descriptors.pointee.descriptor.bmAttributes & 3 == 2 {
                inPipe = p
            }
        }
        guard inPipe != nil, outPipe != nil else { i.destroy(); throw MTPError.usb("bulk endpoints not found") }
        // Plain buffers: IOUSBHost ioData buffers cannot change length.
        inBuf = NSMutableData(length: chunk)
        outBuf = NSMutableData(capacity: chunk)!
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        if alive, intf != nil { _ = try? rawTransact(Op.closeSession, [], send: nil, receive: nil, timeout: 2) }
        alive = false
        intf?.destroy()
        intf = nil
    }


    // MARK: Session

    /// Listen on the interrupt endpoint for device events. Costs nothing while idle:
    /// one request stays queued in the USB stack until the phone reports a change.
    func startEvents() {
        guard let p = eventPipe, alive else { return }
        eventBuf.length = 64
        do {
            try p.enqueueIORequest(with: eventBuf, completionTimeout: 0) { [weak self] status, n in
                guard let self, self.alive, status == kIOReturnSuccess else { return }
                if n >= 8 {
                    let b = UnsafeRawPointer(self.eventBuf.bytes)
                    let code = b.loadUnaligned(fromByteOffset: 6, as: UInt16.self).littleEndian
                    var params = [UInt32]()
                    var off = 12
                    while off + 4 <= n { params.append(b.loadUnaligned(fromByteOffset: off, as: UInt32.self).littleEndian); off += 4 }
                    self.onEvent?(code, params)
                }
                self.startEvents()
            }
        } catch {
            log("event listener stopped: \(error.localizedDescription)")
        }
    }

    func openSession() throws {
        lock.lock(); defer { lock.unlock() }
        tid = 0
        let r = try rawTransact(Op.openSession, [1], send: nil, receive: nil, timeout: 10)
        guard r.code == kRespOK || r.code == 0x201E else { throw MTPError.response(r.code) }
        try loadDeviceInfo()
    }

    private func loadDeviceInfo() throws {
        var data = Data()
        let r = try rawTransact(Op.getDeviceInfo, [], send: nil, receive: { data.append(contentsOf: $0) }, timeout: 10)
        guard r.code == kRespOK else { throw MTPError.response(r.code) }
        var rd = ByteReader(data)
        _ = try rd.u16(); _ = try rd.u32(); _ = try rd.u16()
        vendorExtension = try rd.str()
        _ = try rd.u16()
        ops = Set(try rd.u16Array())
        _ = try rd.u16Array(); let props = try rd.u16Array()
        _ = try rd.u16Array(); _ = try rd.u16Array()
        manufacturer = try rd.str(); model = try rd.str()
        if props.contains(0xD402) {
            var name = Data()
            if let r2 = try? rawTransact(Op.getDevicePropValue, [0xD402], send: nil, receive: { name.append(contentsOf: $0) }, timeout: 5),
               r2.code == kRespOK, var nr = Optional(ByteReader(name)) {
                friendlyName = (try? nr.str()) ?? ""
            }
        }
    }

    // MARK: Transport

    private func check<T>(_ what: String, _ body: () throws -> T) throws -> T {
        do { return try body() } catch let e as MTPError { throw e } catch {
            needsResync = true
            throw alive ? MTPError.usb("\(what): \(error.localizedDescription)") : MTPError.disconnected
        }
    }

    /// Make the send buffer full-size and return where to stage bytes. Call before staging:
    /// growing an NSMutableData zero-fills, so it must never grow after bytes are staged.
    private func stage() -> UnsafeMutableRawPointer {
        outBuf.length = chunk
        return outBuf.mutableBytes
    }

    /// Send the first `count` staged bytes (shrinking the length keeps them intact).
    private func bulkOut(_ count: Int, timeout: TimeInterval) throws {
        outBuf.length = count
        var n = 0
        try autoreleasepool {
            try check("write") { try outPipe.__sendIORequest(with: outBuf, bytesTransferred: &n, completionTimeout: timeout) }
        }
        if n != count { needsResync = true; throw MTPError.usb("short write \(n)/\(count)") }
    }

    private func bulkIn(timeout: TimeInterval) throws -> Int {
        inBuf.length = chunk
        var n = 0
        try autoreleasepool {
            try check("read") { try inPipe.__sendIORequest(with: inBuf, bytesTransferred: &n, completionTimeout: timeout) }
        }
        return n
    }

    private func writeHeader(_ p: UnsafeMutableRawPointer, length: UInt32, type: UInt16, code: UInt16, tid: UInt32) {
        p.storeBytes(of: length.littleEndian, as: UInt32.self)
        p.storeBytes(of: type.littleEndian, toByteOffset: 4, as: UInt16.self)
        p.storeBytes(of: code.littleEndian, toByteOffset: 6, as: UInt16.self)
        p.storeBytes(of: tid.littleEndian, toByteOffset: 8, as: UInt32.self)
    }

    /// After an error the device may still be mid-transaction: ask it to cancel
    /// (PTP class request), clear stalls and throw away anything still queued.
    private func resync() {
        needsResync = false
        if let i = intf {
            let ifn = UInt16(i.interfaceDescriptor.pointee.bInterfaceNumber)
            let payload = NSMutableData(length: 6)!
            payload.mutableBytes.storeBytes(of: UInt16(0x4001).littleEndian, as: UInt16.self)
            payload.mutableBytes.storeBytes(of: tid.littleEndian, toByteOffset: 2, as: UInt32.self)
            let cancel = IOUSBDeviceRequest(bmRequestType: 0x21, bRequest: 0x64, wValue: 0, wIndex: ifn, wLength: 6)
            _ = try? i.__send(cancel, data: payload, bytesTransferred: nil, completionTimeout: 2)
        }
        _ = try? inPipe.clearStall()
        _ = try? outPipe.clearStall()
        for _ in 0..<256 {
            inBuf.length = chunk
            var n = 0
            if (try? inPipe.__sendIORequest(with: inBuf, bytesTransferred: &n, completionTimeout: 0.3)) == nil { break }
        }
    }

    /// One complete MTP transaction. Caller must hold `lock`.
    private func rawTransact(_ code: UInt16, _ params: [UInt32], send: ByteSource?,
                             receive: ((UnsafeRawBufferPointer) throws -> Void)?, timeout: TimeInterval) throws -> MTPResponse {
        guard alive, intf != nil else { throw MTPError.disconnected }
        if needsResync { resync() }
        tid &+= 1
        let t = tid
        // Command phase
        var base = stage()
        writeHeader(base, length: UInt32(12 + 4 * params.count), type: 1, code: code, tid: t)
        for (k, v) in params.enumerated() { base.storeBytes(of: v.littleEndian, toByteOffset: 12 + 4 * k, as: UInt32.self) }
        try bulkOut(12 + 4 * params.count, timeout: 10)

        // Data out phase
        if let src = send {
            let total = 12 + src.size
            var remaining = src.size
            var first = true
            while true {
                base = stage()
                var filled = 0
                if first {
                    writeHeader(base, length: total > 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(total), type: 2, code: code, tid: t)
                    filled = 12
                    first = false
                }
                while filled < chunk && remaining > 0 {
                    let want = Int(min(UInt64(chunk - filled), remaining))
                    let n = try src.read(into: base + filled, max: want)
                    if n <= 0 { needsResync = true; throw MTPError.proto("upload source ended early") }
                    filled += n
                    remaining -= UInt64(n)
                }
                try bulkOut(filled, timeout: 30)
                if remaining == 0 {
                    if filled % maxPacket == 0 { try bulkOut(0, timeout: 10) }
                    break
                }
            }
        }

        // Data in phase (if the device sends one) and response
        var sinkError: Error? = nil
        func deliver(_ b: UnsafeRawBufferPointer) {
            guard sinkError == nil, let r = receive else { return }
            do { try r(b) } catch { sinkError = error } // keep reading: the device must finish its data phase
        }
        var first = true
        var expected: UInt64? = nil
        var received: UInt64 = 0
        var inData = false
        while true {
            let n = try bulkIn(timeout: inData ? 30 : max(timeout, 30))
            if n == 0 { continue } // zero-length packet terminating a data phase
            let p = UnsafeRawPointer(inBuf.bytes)
            if first || !inData {
                guard n >= 12 else { needsResync = true; throw MTPError.proto("short container") }
                let len = p.loadUnaligned(as: UInt32.self).littleEndian
                let type = p.loadUnaligned(fromByteOffset: 4, as: UInt16.self).littleEndian
                let rcode = p.loadUnaligned(fromByteOffset: 6, as: UInt16.self).littleEndian
                if type == 3 {
                    var params = [UInt32]()
                    var off = 12
                    while off + 4 <= min(n, Int(len)) {
                        params.append(p.loadUnaligned(fromByteOffset: off, as: UInt32.self).littleEndian)
                        off += 4
                    }
                    if let e = sinkError { throw e }
                    return MTPResponse(code: rcode, params: params)
                }
                guard type == 2 else { needsResync = true; throw MTPError.proto("unexpected container type \(type)") }
                first = false
                inData = true
                expected = len == 0xFFFF_FFFF ? nil : UInt64(len) - 12
                deliver(UnsafeRawBufferPointer(start: p + 12, count: n - 12))
                received += UInt64(n - 12)
            } else {
                deliver(UnsafeRawBufferPointer(start: p, count: n))
                received += UInt64(n)
            }
            if let e = expected, received >= e { inData = false; continue }
            if expected == nil && n < chunk { inData = false; continue }
        }
    }

    /// Public transaction entry: takes the lock.
    @discardableResult
    func transact(_ code: UInt16, _ params: [UInt32] = [], send: ByteSource? = nil,
                  receive: ((UnsafeRawBufferPointer) throws -> Void)? = nil, timeout: TimeInterval = 30) throws -> MTPResponse {
        lock.lock(); defer { lock.unlock() }
        let r = try rawTransact(code, params, send: send, receive: receive, timeout: timeout)
        return r
    }

    private func ok(_ code: UInt16, _ params: [UInt32] = [], send: ByteSource? = nil, timeout: TimeInterval = 30) throws -> [UInt32] {
        let r = try transact(code, params, send: send, timeout: timeout)
        guard r.code == kRespOK else { throw MTPError.response(r.code) }
        return r.params
    }

    private func fetch(_ code: UInt16, _ params: [UInt32] = []) throws -> Data {
        var d = Data()
        let r = try transact(code, params, receive: { d.append(contentsOf: $0) })
        guard r.code == kRespOK else { throw MTPError.response(r.code) }
        return d
    }

    // MARK: Storage

    func storageIDs() throws -> [UInt32] {
        var rd = ByteReader(try fetch(Op.getStorageIDs))
        return try rd.u32Array().filter { $0 & 0xFFFF != 0 } // low half 0 = not mounted
    }

    func storageInfo(_ id: UInt32) throws -> StorageInfo {
        var rd = ByteReader(try fetch(Op.getStorageInfo, [id]))
        _ = try rd.u16(); _ = try rd.u16(); _ = try rd.u16()
        let cap = try rd.u64(), free = try rd.u64()
        _ = try rd.u32()
        let desc = try rd.str()
        return StorageInfo(id: id, capacity: cap, free: free, description: desc)
    }

    // MARK: Objects

    /// Children of `parent` (kRootParent = storage root).
    func children(storage: UInt32, parent: UInt32) throws -> [MTPObject] {
        if ops.contains(Op.getObjectPropList), let list = try? childrenViaPropList(storage: storage, parent: parent) {
            return list
        }
        var rd = ByteReader(try fetch(Op.getObjectHandles, [storage, 0, parent]))
        return try rd.u32Array().compactMap { try? objectInfo($0) }
    }

    private func childrenViaPropList(storage: UInt32, parent: UInt32) throws -> [MTPObject] {
        let handle: UInt32 = parent == kRootParent ? 0 : parent
        var rd = ByteReader(try fetch(Op.getObjectPropList, [handle, 0, 0xFFFF_FFFF, 0, 1]))
        let count = try rd.u32()
        var objs = [UInt32: MTPObject]()
        var order = [UInt32]()
        for _ in 0..<count {
            let h = try rd.u32(), prop = try rd.u16(), type = try rd.u16()
            if objs[h] == nil {
                objs[h] = MTPObject(handle: h, storage: 0, parent: 0, name: "", format: kFormatUndefined, size: 0, modified: nil)
                order.append(h)
            }
            switch prop {
            case Prop.fileName where type == 0xFFFF: objs[h]!.name = try rd.str()
            case Prop.dateModified where type == 0xFFFF: objs[h]!.modified = parseMTPDate(try rd.str())
            case Prop.size: objs[h]!.size = try rd.uint(type)
            case Prop.format: objs[h]!.format = UInt16(truncatingIfNeeded: try rd.uint(type))
            case Prop.storageID: objs[h]!.storage = UInt32(truncatingIfNeeded: try rd.uint(type))
            case Prop.parent: objs[h]!.parent = UInt32(truncatingIfNeeded: try rd.uint(type))
            default: try rd.skipValue(type)
            }
        }
        let wantParent: UInt32 = parent == kRootParent ? 0 : parent
        return order.compactMap { objs[$0] }.filter {
            $0.handle != parent && $0.storage == storage && ($0.parent == wantParent || ($0.parent == kRootParent && parent == kRootParent)) && !$0.name.isEmpty
        }
    }

    func objectInfo(_ h: UInt32) throws -> MTPObject {
        var rd = ByteReader(try fetch(Op.getObjectInfo, [h]))
        let storage = try rd.u32(), format = try rd.u16()
        _ = try rd.u16()
        var size = UInt64(try rd.u32())
        try rd.skip(2 + 4 * 6)
        let parent = try rd.u32()
        try rd.skip(2 + 4 + 4)
        let name = try rd.str()
        _ = try rd.str()
        let mod = parseMTPDate(try rd.str())
        if size == 0xFFFF_FFFF, ops.contains(Op.getObjectPropValue) {
            var r2 = ByteReader(try fetch(Op.getObjectPropValue, [h, UInt32(Prop.size)]))
            size = try r2.u64()
        }
        return MTPObject(handle: h, storage: storage, parent: parent, name: name, format: format, size: size, modified: mod)
    }

    var supportsPartial64: Bool { ops.contains(Op.getPartialObject64) }
    var supportsPartial: Bool { ops.contains(Op.getPartialObject) }

    /// Read `length` bytes at `offset`. Holds the device only for this piece.
    func readPartial(_ h: UInt32, offset: UInt64, length: UInt32, sink: @escaping (UnsafeRawBufferPointer) throws -> Void) throws {
        let r: MTPResponse
        if supportsPartial64 {
            r = try transact(Op.getPartialObject64, [h, UInt32(offset & 0xFFFF_FFFF), UInt32(offset >> 32), length], receive: sink)
        } else {
            r = try transact(Op.getPartialObject, [h, UInt32(offset), length], receive: sink)
        }
        guard r.code == kRespOK else { throw MTPError.response(r.code) }
    }

    func readWhole(_ h: UInt32, sink: @escaping (UnsafeRawBufferPointer) throws -> Void) throws {
        let r = try transact(Op.getObject, [h], receive: sink, timeout: 60)
        guard r.code == kRespOK else { throw MTPError.response(r.code) }
    }

    private func objectInfoDataset(storage: UInt32, parent: UInt32, name: String, format: UInt16, size: UInt64) -> Data {
        var w = ByteWriter()
        w.u32(storage); w.u16(format); w.u16(0)
        w.u32(size > 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(size))
        w.u16(0); w.u32(0); w.u32(0); w.u32(0); w.u32(0); w.u32(0); w.u32(0)
        w.u32(parent)
        w.u16(format == kFormatFolder ? 1 : 0); w.u32(0); w.u32(0)
        w.str(name)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        let now = f.string(from: Date())
        w.str(now); w.str(now); w.str("")
        return w.data
    }

    /// Create a file and stream its content. The device is held for the whole upload.
    func upload(storage: UInt32, parent: UInt32, name: String, source: ByteSource) throws -> UInt32 {
        lock.lock(); defer { lock.unlock() }
        let info = DataSource(objectInfoDataset(storage: storage, parent: parent, name: name, format: kFormatUndefined, size: source.size))
        let r = try rawTransact(Op.sendObjectInfo, [storage, parent], send: info, receive: nil, timeout: 30)
        guard r.code == kRespOK, r.params.count >= 3 else { throw MTPError.response(r.code) }
        let r2 = try rawTransact(Op.sendObject, [], send: source, receive: nil, timeout: 120)
        guard r2.code == kRespOK else { throw MTPError.response(r2.code) }
        return r.params[2]
    }

    func makeFolder(storage: UInt32, parent: UInt32, name: String) throws -> UInt32 {
        let info = DataSource(objectInfoDataset(storage: storage, parent: parent, name: name, format: kFormatFolder, size: 0))
        let p = try ok(Op.sendObjectInfo, [storage, parent], send: info)
        guard p.count >= 3 else { throw MTPError.proto("no handle for new folder") }
        return p[2]
    }

    func delete(_ h: UInt32) throws { _ = try ok(Op.deleteObject, [h, 0], timeout: 120) }

    func rename(_ h: UInt32, to name: String) throws {
        var w = ByteWriter(); w.str(name)
        _ = try ok(Op.setObjectPropValue, [h, UInt32(Prop.fileName)], send: DataSource(w.data))
    }

    // Android edit extension: write into an existing object piece by piece.
    var canEditPartial: Bool { ops.isSuperset(of: [0x95C2, 0x95C4, 0x95C5]) }
    func beginEdit(_ h: UInt32) throws { _ = try ok(0x95C4, [h]) }
    func endEdit(_ h: UInt32) throws { _ = try ok(0x95C5, [h], timeout: 60) }
    func sendPartial(_ h: UInt32, offset: UInt64, source: ByteSource) throws {
        _ = try ok(0x95C2, [h, UInt32(offset & 0xFFFF_FFFF), UInt32(offset >> 32), UInt32(source.size)], send: source, timeout: 60)
    }

    var canMove: Bool { ops.contains(Op.moveObject) }
    var canCopy: Bool { ops.contains(Op.copyObject) }

    func move(_ h: UInt32, storage: UInt32, parent: UInt32) throws {
        _ = try ok(Op.moveObject, [h, storage, parent == kRootParent ? 0 : parent], timeout: 300)
    }

    func copy(_ h: UInt32, storage: UInt32, parent: UInt32) throws -> UInt32 {
        let p = try ok(Op.copyObject, [h, storage, parent == kRootParent ? 0 : parent], timeout: 600)
        guard let nh = p.first else { throw MTPError.proto("no handle for copy") }
        return nh
    }
}

struct MTPResponse { let code: UInt16; let params: [UInt32] }

/// In-memory upload source.
final class DataSource: ByteSource {
    private let d: Data
    private var pos = 0
    init(_ d: Data) { self.d = d }
    var size: UInt64 { UInt64(d.count) }
    func read(into buf: UnsafeMutableRawPointer, max: Int) throws -> Int {
        let n = min(max, d.count - pos)
        if n <= 0 { return 0 }
        d.withUnsafeBytes { buf.copyMemory(from: $0.baseAddress! + pos, byteCount: n) }
        pos += n
        return n
    }
}
