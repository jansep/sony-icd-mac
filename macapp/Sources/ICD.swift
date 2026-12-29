// Sony ICD-PX720 ("Sony IC Recorder (PX)", 054c:0387) USB protocol.
// See ../README.md for how this was reverse engineered.
import Foundation

let ICD_VID: UInt16 = 0x054C
let ICD_PID: UInt16 = 0x0387
let UNIT = 1024

struct ICDError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct Extent: Hashable {
    let start: UInt64   // inclusive flash byte addresses
    let end: UInt64
    var length: UInt64 { end - start + 1 }
    var units: Int { Int(end / 1024 - start / 1024 + 1) }
}

struct FolderInfo: Identifiable, Hashable {
    let number: Int
    let name: String
    let count: Int
    var id: Int { number }
}

struct Recording: Identifiable, Hashable {
    let folder: Int
    let folderName: String
    let number: Int
    let title: String
    let date: Date?
    let extents: [Extent]
    var kbps: Int?

    var id: String { "\(folderName)/\(number)" }
    var size: UInt64 { extents.reduce(0) { $0 + $1.length } }
    var duration: Double? { kbps.map { Double(size) * 8 / Double($0 * 1000) } }
    var filename: String {
        let ok = title.map { $0.isLetter || $0.isNumber || "-_ .".contains($0) ? $0 : "_" }
        let s = String(ok).trimmingCharacters(in: .whitespaces)
        return (s.isEmpty ? String(format: "message_%03d", number) : s) + ".mp3"
    }
}

enum USB {
    static let ctx: OpaquePointer? = {
        var c: OpaquePointer?
        return libusb_init(&c) == 0 ? c : nil
    }()

    static func recorderPresent() -> Bool {
        var list: UnsafeMutablePointer<OpaquePointer?>?
        let n = libusb_get_device_list(ctx, &list)
        guard n > 0, let list else { return false }
        defer { libusb_free_device_list(list, 1) }
        for i in 0..<Int(n) {
            var d = libusb_device_descriptor()
            if let dev = list[i], libusb_get_device_descriptor(dev, &d) == 0,
               d.idVendor == ICD_VID, d.idProduct == ICD_PID { return true }
        }
        return false
    }

    static func name(_ r: Int32) -> String { String(cString: libusb_error_name(r)) }
}

@inline(__always) func be16(_ b: [UInt8], _ o: Int) -> UInt16 { UInt16(b[o]) << 8 | UInt16(b[o + 1]) }
@inline(__always) func be32(_ b: [UInt8], _ o: Int) -> UInt32 { UInt32(be16(b, o)) << 16 | UInt32(be16(b, o + 2)) }
@inline(__always) func be64(_ b: [UInt8], _ o: Int) -> UInt64 { UInt64(be32(b, o)) << 32 | UInt64(be32(b, o + 4)) }

private func cstr(_ b: [UInt8], _ o: Int, _ n: Int) -> String {
    let end = min(o + n, b.count)
    let bytes = b[o..<end].prefix { $0 != 0 }
    return String(bytes: bytes, encoding: .shiftJIS) ?? String(decoding: bytes, as: UTF8.self)
}

func mp3Kbps(_ b: [UInt8], at o: Int) -> Int? {
    let table = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
    guard b.count > o + 3, b[o] == 0xFF, b[o + 1] & 0xE0 == 0xE0 else { return nil }
    let i = Int(b[o + 2] >> 4)
    return i > 0 && i < table.count ? table[i] : nil
}

/// One open session with the recorder. Not thread safe: use from one queue.
final class ICDDevice {
    private var h: OpaquePointer?
    private static let header: [UInt8] = [0x00, 0xE0, 0x00, 0x08, 0x00, 0x46, 0xAB, 0xAB, 0, 0, 0, 0]

    init() throws {
        guard let ctx = USB.ctx else { throw ICDError(message: "USB library failed to start") }
        guard let h = libusb_open_device_with_vid_pid(ctx, ICD_VID, ICD_PID) else {
            throw ICDError(message: "Recorder not found")
        }
        self.h = h
        // macOS leaves vendor-class devices unconfigured; the recorder only works in config 1.
        var cfg: Int32 = 0
        _ = libusb_get_configuration(h, &cfg)
        if cfg != 1 {
            let r = libusb_set_configuration(h, 1)
            if r < 0 { close(); throw ICDError(message: "Could not configure recorder (\(USB.name(r)))") }
        }
        let r = libusb_claim_interface(h, 0)
        if r < 0 {
            close()
            throw ICDError(message: r == -3 ? "Recorder is in use by another program"
                                            : "Could not open recorder (\(USB.name(r)))")
        }
        try drain()
    }

    deinit { close() }

    func close() {
        if let h {
            libusb_release_interface(h, 0)
            libusb_close(h)
        }
        h = nil
    }

    // MARK: transport

    private func ctrlIn(_ req: UInt8, _ len: Int) throws -> [UInt8] {
        guard let h else { throw ICDError(message: "Recorder disconnected") }
        var buf = [UInt8](repeating: 0, count: max(len, 1))
        let r = libusb_control_transfer(h, 0xC1, req, 0xABAB, 0, &buf, UInt16(len), 5000)
        if r < 0 { throw ICDError(message: "USB read failed (\(USB.name(r)))") }
        return Array(buf.prefix(Int(r)))
    }

    private func ctrlOut(_ req: UInt8, _ data: [UInt8]) throws {
        guard let h else { throw ICDError(message: "Recorder disconnected") }
        var d = data
        let r = libusb_control_transfer(h, 0x41, req, 0xABAB, 0, &d, UInt16(d.count), 5000)
        if r < 0 { throw ICDError(message: "USB write failed (\(USB.name(r)))") }
    }

    private func status() throws -> [UInt8] { try ctrlIn(0x01, 4) }

    private func wait(_ a: UInt8, _ b: UInt8, _ what: String) throws -> [UInt8] {
        let t0 = Date()
        while true {
            let s = try status()
            if s.count >= 4, s[0] == a, s[1] == b { return s }
            if Date().timeIntervalSince(t0) > 6 { throw ICDError(message: "Recorder did not respond (\(what))") }
            usleep(10_000)
        }
    }

    private func drain() throws {
        let s = try status()
        if s.count >= 4, s[0] == 0x0F, s[1] == 0x81 { _ = try ctrlIn(0x81, Int(be16(s, 2))) }
    }

    private func send(_ b: [UInt8]) throws {
        _ = try wait(0x00, 0x00, "ready")
        try ctrlOut(0x80, b)
    }

    private func recv() throws -> [UInt8] {
        let s = try wait(0x0F, 0x81, "reply")
        return try ctrlIn(0x81, Int(be16(s, 2)))
    }

    private func bulkIn(_ n: Int, _ sink: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard let h else { throw ICDError(message: "Recorder disconnected") }
        var buf = [UInt8](repeating: 0, count: 0x40000)
        var got = 0
        while got < n {
            var t: Int32 = 0
            let r = libusb_bulk_transfer(h, 0x81, &buf, Int32(min(n - got, buf.count)), &t, 30000)
            if t == 0 { throw ICDError(message: "USB transfer failed (\(USB.name(r)))") }
            try buf.withUnsafeBytes { try sink(UnsafeRawBufferPointer(rebasing: $0.prefix(Int(t)))) }
            got += Int(t)
        }
    }

    private func block(_ n: Int, _ op: UInt8) -> [UInt8] {
        var b = [UInt8](repeating: 0xFF, count: n)
        b.replaceSubrange(0..<12, with: Self.header)
        b[12] = op
        if n >= 0x18 { for i in 0x10..<0x18 { b[i] = 0 } }
        return b
    }

    private func put(_ b: inout [UInt8], _ o: Int, _ v: UInt64, _ len: Int) {
        for i in 0..<len { b[o + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt64(len - 1 - i))) }
    }

    private func check(_ r: [UInt8], _ at: Int, _ what: String) throws {
        guard r.count > at, r[at] == 0 else {
            throw ICDError(message: "\(what) failed (status \(r.count > at ? String(r[at]) : "?"))")
        }
    }

    private func query(_ sub: UInt16) throws -> [UInt8] {
        var b = block(0x18, 0x09)
        put(&b, 0x0D, UInt64(sub), 2)
        try send(b)
        return try recv()
    }

    // MARK: commands

    func identify() throws -> String {
        let r = try query(0x0001)
        try check(r, 0x0F, "Identify")
        return cstr(r, 0x24, 16)
    }

    func folders() throws -> [FolderInfo] {
        let r = try query(0x2000)
        try check(r, 0x0F, "Folder list")
        let n = Int(be16(r, 0x20))
        return (0..<n).compactMap { k in
            let o = 0x24 + k * 0x40
            guard o + 0x40 <= r.count else { return nil }
            return FolderInfo(number: k + 1, name: cstr(r, o + 2, 62), count: Int(be16(r, o)))
        }
    }

    private func toc(_ folder: Int) throws -> [UInt8] {
        let r = try query(0x1000 | UInt16(folder))
        guard r.first == 0x0F else {
            try check(r, 0x0F, "Message table")
            throw ICDError(message: "Message table: no data")
        }
        let size = Int(be32(r, 0x10))
        var data = [UInt8]()
        data.reserveCapacity(size)
        try bulkIn(size) { data.append(contentsOf: $0) }
        try check(try recv(), 0x0F, "Message table")
        return data
    }

    func recordings(in f: FolderInfo) throws -> [Recording] {
        guard f.count > 0 else { return [] }
        let t = try toc(f.number)
        var out: [Recording] = []
        for m in 1...f.count {
            var extents: [Extent] = []
            var i = Int(be16(t, (m - 1) * 4))
            while i < 256 {
                let s = be64(t, 0xE00 + i * 16), e = be64(t, 0xE00 + i * 16 + 8)
                extents.append(Extent(start: s, end: e & 0x7FFF_FFFF_FFFF_FFFF))
                if e >> 63 == 1 { break }
                i += 1
            }
            let rec = Int(t[0xA00 + (f.number - 1) * 100 + (m - 1)])
            let r0 = 0x1E00 + rec * 0x200
            var dc = DateComponents()
            dc.year = Int(be16(t, r0 + 0x1C4)); dc.month = Int(t[r0 + 0x1C6]); dc.day = Int(t[r0 + 0x1C7])
            dc.hour = Int(t[r0 + 0x1C8]); dc.minute = Int(t[r0 + 0x1C9]); dc.second = Int(t[r0 + 0x1CA])
            let date = (1...12).contains(dc.month ?? 0) ? Calendar.current.date(from: dc) : nil
            var r = Recording(folder: f.number, folderName: f.name, number: m,
                              title: cstr(t, r0 + 4, 0x102), date: date, extents: extents)
            if let first = extents.first {
                let head = try readUnits(folder: f.number, message: m, first: 1, last: 1)
                r.kbps = mp3Kbps(head, at: Int(first.start % 1024))
            }
            out.append(r)
        }
        return out
    }

    /// Read 1 KiB units first...last (1-based) of a message, streamed to sink.
    func readUnits(folder: Int, message: Int, first: Int, last: Int,
                   sink: (UnsafeRawBufferPointer) throws -> Void) throws {
        let size = (last - first + 1) * UNIT
        var b = block(0x28, 0x11)
        put(&b, 0x0E, UInt64(folder), 2)
        put(&b, 0x10, UInt64(message), 2)
        put(&b, 0x12, 0, 2)
        put(&b, 0x14, UInt64(first), 4)
        put(&b, 0x18, UInt64(last), 4)
        put(&b, 0x20, UInt64(size), 8)
        try send(b)
        let r = try recv()
        guard r.first == 0x0F else {
            try check(r, 0x0D, "Read audio")
            throw ICDError(message: "Read audio: no data")
        }
        try bulkIn(size, sink)
        try check(try recv(), 0x0D, "Read audio")
    }

    func readUnits(folder: Int, message: Int, first: Int, last: Int) throws -> [UInt8] {
        var out = [UInt8]()
        try readUnits(folder: folder, message: message, first: first, last: last) { out.append(contentsOf: $0) }
        return out
    }

    /// Read bytes [offset, offset+length) of the recording's MP3 stream (random access, for preview).
    func read(_ r: Recording, offset: UInt64, length: Int) throws -> Data {
        var out = Data()
        var pos = offset
        let stop = min(offset + UInt64(length), r.size)
        var logical: UInt64 = 0
        var unitBase = 1
        for e in r.extents {
            defer { logical += e.length; unitBase += e.units }
            guard pos < stop, pos < logical + e.length, stop > logical else { continue }
            let pStart = e.start + (pos - logical)
            let pEnd = e.start + (min(stop, logical + e.length) - logical) - 1
            let u0 = unitBase + Int(pStart / 1024 - e.start / 1024)
            let u1 = unitBase + Int(pEnd / 1024 - e.start / 1024)
            let units = try readUnits(folder: r.folder, message: r.number, first: u0, last: u1)
            let skip = Int(pStart % 1024)
            let n = Int(pEnd - pStart + 1)
            out.append(contentsOf: units[skip..<min(skip + n, units.count)])
            pos += UInt64(n)
        }
        return out
    }

    /// Download the whole recording to url. progress returns false to cancel.
    func download(_ r: Recording, to url: URL, progress: (UInt64) -> Bool) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        var unitNo = 1
        var done: UInt64 = 0
        for e in r.extents {
            var skip = Int(e.start % 1024)
            var written: UInt64 = 0
            var u = 0
            while u < e.units {
                let k = min(4096, e.units - u)
                try readUnits(folder: r.folder, message: r.number, first: unitNo + u, last: unitNo + u + k - 1) { chunk in
                    var c = chunk
                    if skip > 0 {
                        let s = min(skip, c.count)
                        c = UnsafeRawBufferPointer(rebasing: c[s...])
                        skip -= s
                    }
                    let remain = Int(e.length - written)
                    if c.count > remain { c = UnsafeRawBufferPointer(rebasing: c[..<remain]) }
                    if c.count > 0 {
                        try fh.write(contentsOf: Data(c))
                        written += UInt64(c.count)
                        done += UInt64(c.count)
                    }
                }
                u += k
                if !progress(done) { throw ICDError(message: "Cancelled") }
            }
            unitNo += e.units
        }
    }
}
