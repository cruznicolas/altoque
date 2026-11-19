// altoque: instant file-name search over the home folder, /Applications and
// every mounted drive, in the manner of Everything (voidtools) on Windows.
//
// One process, no dependencies. It keeps the name, parent, size and date of
// every file in memory, follows changes with FSEvents, scans a drive again
// when it is plugged in and drops it when it is unplugged.
//
//   altoque                 run the window (Cmd+Option+C shows and hides it)
//   altoque --show          the same, with the window open from the start
//   altoque --test <query>  scan, print the matches and exit

import AppKit
import Carbon.HIToolbox
import QuickLookUI
import UniformTypeIdentifiers

// MARK: - Index

/// Guards every Index that is reachable from Root.index or from a result list.
let gLock = NSLock()
let homeDir = NSHomeDirectory()

/// Never listed.
let hiddenNames: Set<String> = [
    ".Spotlight-V100", ".fseventsd", "$RECYCLE.BIN", "System Volume Information",
    ".Trashes", ".Trash", ".TemporaryItems", ".DocumentRevisions-V100", ".DS_Store",
]
/// Listed, but their contents are not.
let opaqueNames: Set<String> = ["node_modules", ".git"]
let bundleExts: Set<String> = ["app", "framework", "bundle", "photoslibrary", "lrdata"]

let flagDir: UInt8 = 1
let flagDead: UInt8 = 2

func fnv(_ parent: Int32, _ p: UnsafePointer<UInt8>, _ len: Int) -> UInt64 {
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    var v = UInt32(bitPattern: parent)
    for _ in 0..<4 { h = (h ^ UInt64(v & 0xff)) &* 0x100_0000_01b3; v >>= 8 }
    for k in 0..<len { h = (h ^ UInt64(p[k])) &* 0x100_0000_01b3 }
    return h
}

func foldString(_ s: String) -> String {
    s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
}

func isOpaqueDir(_ name: String) -> Bool {
    if opaqueNames.contains(name) { return true }
    guard let dot = name.lastIndex(of: ".") else { return false }
    return bundleExts.contains(name[name.index(after: dot)...].lowercased())
}

final class Index {
    let root: String
    let isHome: Bool
    let rootFold: [UInt8]
    /// Names in lower case without accents, NUL-terminated. The search reads this.
    var fold = ContiguousArray<UInt8>()
    /// Names as written on disk, only for the entries where that differs from `fold`.
    var orig = ContiguousArray<UInt8>()
    var foldOff = ContiguousArray<UInt32>()
    var origOff = ContiguousArray<UInt32>()   // .max: same bytes as `fold`
    var parent = ContiguousArray<Int32>()     // -1: the root. A child always has a higher index than its parent.
    var size = ContiguousArray<Int64>()
    var mtime = ContiguousArray<UInt32>()
    var flags = ContiguousArray<UInt8>()
    var dirMap = [UInt64: Int32]()            // fnv(parent, name) -> directory entry

    init(root: String) {
        self.root = root
        isHome = root == homeDir
        rootFold = Array(foldString(root).utf8)
    }

    var count: Int { parent.count }

    @discardableResult
    func add(_ name: UnsafePointer<UInt8>, _ len: Int, _ par: Int32, _ dir: Bool, _ sz: Int64, _ mt: UInt32) -> Int32 {
        let i = Int32(parent.count)
        foldOff.append(UInt32(fold.count))
        var ascii = true, same = true
        for k in 0..<len {
            let c = name[k]
            if c >= 0x80 { ascii = false; break }
            if c >= 65 && c <= 90 { same = false }
        }
        if ascii {
            for k in 0..<len { let c = name[k]; fold.append(c >= 65 && c <= 90 ? c + 32 : c) }
        } else {
            same = false
            let s = String(decoding: UnsafeBufferPointer(start: name, count: len), as: UTF8.self)
            fold.append(contentsOf: foldString(s).utf8)
        }
        fold.append(0)
        if same {
            origOff.append(.max)
        } else {
            origOff.append(UInt32(orig.count))
            orig.append(contentsOf: UnsafeBufferPointer(start: name, count: len))
            orig.append(0)
        }
        parent.append(par); size.append(sz); mtime.append(mt); flags.append(dir ? flagDir : 0)
        if dir { dirMap[fnv(par, name, len)] = i }
        return i
    }

    func name(_ i: Int) -> String {
        let o = origOff[i]
        if o == .max { return fold.withUnsafeBufferPointer { String(cString: $0.baseAddress! + Int(foldOff[i])) } }
        return orig.withUnsafeBufferPointer { String(cString: $0.baseAddress! + Int(o)) }
    }

    /// Path of directory entry `d` (-1: the root).
    func dirPath(_ d: Int32) -> String {
        var parts: [String] = []
        var c = d
        while c >= 0 { parts.append(name(Int(c))); c = parent[Int(c)] }
        return parts.isEmpty ? root : root + "/" + parts.reversed().joined(separator: "/")
    }

    /// Folded path of directory entry `d` with a slash at the end.
    func foldedDirPath(_ d: Int32) -> [CChar] {
        var chain: [Int] = []
        var c = d
        while c >= 0 { chain.append(Int(c)); c = parent[Int(c)] }
        var out = rootFold.map { CChar(bitPattern: $0) }
        out.append(47)
        for i in chain.reversed() {
            var k = Int(foldOff[i])
            while fold[k] != 0 { out.append(CChar(bitPattern: fold[k])); k += 1 }
            out.append(47)
        }
        return out
    }

    func descend(_ name: String, _ par: Int32) -> Bool {
        if isHome && par == -1 && name == "Library" { return false }
        return !isOpaqueDir(name)
    }

    /// After entries were marked dead: marks everything below them too.
    func propagateDead(from start: Int) {
        var i = start + 1
        let n = parent.count
        while i < n {
            let p = parent[i]
            if p >= 0 && flags[Int(p)] & flagDead != 0 { flags[i] |= flagDead }
            i += 1
        }
    }

    // Cache file: magic, then each array as a count and its raw bytes.
    static let magic: UInt64 = 0x3158_4946_4646   // "FFFIX1"

    func save(to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.path + ".tmp"
        guard let f = fopen(tmp, "wb") else { return }
        func put<T>(_ a: ContiguousArray<T>) {
            var n = UInt64(a.count)
            fwrite(&n, 8, 1, f)
            a.withUnsafeBytes { _ = fwrite($0.baseAddress, 1, $0.count, f) }
        }
        var m = Index.magic
        fwrite(&m, 8, 1, f)
        put(fold); put(orig); put(foldOff); put(origOff); put(parent); put(size); put(mtime); put(flags)
        fclose(f)
        rename(tmp, url.path)
    }

    /// Gives back the spare capacity that the arrays got while they grew.
    func trim() {
        fold = ContiguousArray(fold); orig = ContiguousArray(orig)
        foldOff = ContiguousArray(foldOff); origOff = ContiguousArray(origOff)
        parent = ContiguousArray(parent); size = ContiguousArray(size)
        mtime = ContiguousArray(mtime); flags = ContiguousArray(flags)
    }

    static func load(root: String, from url: URL) -> Index? {
        guard let d = try? Data(contentsOf: url, options: .mappedIfSafe), d.count >= 8 else { return nil }
        var pos = 0
        var failed = false
        func u64() -> UInt64 {
            guard pos + 8 <= d.count else { failed = true; return 0 }
            let v = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: pos, as: UInt64.self) }
            pos += 8
            return v
        }
        func get<T>(_: T.Type) -> ContiguousArray<T> {
            let n = Int(u64())
            let bytes = n * MemoryLayout<T>.stride
            guard !failed, n >= 0, pos + bytes <= d.count else { failed = true; return [] }
            let a = ContiguousArray<T>(unsafeUninitializedCapacity: n) { buf, done in
                d.withUnsafeBytes { src in
                    UnsafeMutableRawBufferPointer(buf).copyMemory(from: UnsafeRawBufferPointer(rebasing: src[pos..<pos + bytes]))
                }
                done = n
            }
            pos += bytes
            return a
        }
        guard u64() == magic else { return nil }
        let ix = Index(root: root)
        ix.fold = get(UInt8.self); ix.orig = get(UInt8.self)
        ix.foldOff = get(UInt32.self); ix.origOff = get(UInt32.self)
        ix.parent = get(Int32.self); ix.size = get(Int64.self)
        ix.mtime = get(UInt32.self); ix.flags = get(UInt8.self)
        let n = ix.parent.count
        guard !failed, ix.foldOff.count == n, ix.origOff.count == n, ix.size.count == n,
              ix.mtime.count == n, ix.flags.count == n, ix.fold.last == 0 || n == 0 else { return nil }
        for i in 0..<n where ix.flags[i] & flagDir != 0 {
            let nm = Array(ix.name(i).utf8)
            ix.dirMap[fnv(ix.parent[i], nm, nm.count)] = Int32(i)
        }
        return ix
    }
}

// MARK: - Directory listing

struct Ent { var off: Int; var len: Int; var dir: Bool; var size: Int64; var mtime: UInt32 }

/// Lists one directory with getattrlistbulk: name, type, size and date of every
/// entry come back in a few system calls, with no stat per file.
final class Lister {
    let bufSize = 1 << 18
    let buf = UnsafeMutableRawPointer.allocate(byteCount: 1 << 18, alignment: 8)
    var names = ContiguousArray<UInt8>()
    var ents: [Ent] = []

    private func push(_ name: UnsafePointer<UInt8>, _ len: Int, _ dir: Bool, _ sz: Int64, _ sec: Int) {
        let c = name[0]
        if c == 46 && len > 2 && name[1] == 95 { return }   // "._name": resource-fork companions on ExFAT and FAT
        if c == 46 || c == 36 || c == 83 {   // '.', '$', 'S': the only first letters of hidden names
            if hiddenNames.contains(String(decoding: UnsafeBufferPointer(start: name, count: len), as: UTF8.self)) { return }
        }
        ents.append(Ent(off: names.count, len: len, dir: dir, size: dir ? 0 : sz,
                        mtime: UInt32(clamping: sec)))
        names.append(contentsOf: UnsafeBufferPointer(start: name, count: len))
    }

    func list(_ path: String) -> Bool {
        names.removeAll(keepingCapacity: true)
        ents.removeAll(keepingCapacity: true)
        let fd = open(path, O_RDONLY | O_DIRECTORY)
        if fd < 0 { return false }
        defer { close(fd) }
        var al = attrlist()
        al.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        al.commonattr = 0x8000_0000 | 0x1 | 0x8 | 0x400   // RETURNED_ATTRS, NAME, OBJTYPE, MODTIME
        al.fileattr = 0x200                               // DATALENGTH
        var first = true
        while true {
            let n = getattrlistbulk(fd, &al, buf, bufSize, 0x8)   // FSOPT_PACK_INVAL_ATTRS: fixed layout
            if n < 0 && first { return listSlow(path) }
            if n <= 0 { break }
            first = false
            var p = buf
            for _ in 0..<n {
                let len = Int(p.load(as: UInt32.self))
                let nameOff = Int(p.load(fromByteOffset: 24, as: Int32.self))
                let nameLen = Int(p.load(fromByteOffset: 28, as: UInt32.self)) - 1
                let type = p.load(fromByteOffset: 32, as: UInt32.self)
                let sec = p.loadUnaligned(fromByteOffset: 36, as: Int.self)
                let sz = len >= 60 ? p.loadUnaligned(fromByteOffset: 52, as: Int64.self) : 0
                if nameLen > 0 {
                    push((p + 24 + nameOff).assumingMemoryBound(to: UInt8.self), nameLen, type == 2, sz, sec)
                }
                p += len
            }
        }
        return true
    }

    /// For file systems without getattrlistbulk.
    private func listSlow(_ path: String) -> Bool {
        guard let d = opendir(path) else { return false }
        defer { closedir(d) }
        let dfd = dirfd(d)
        while let e = readdir(d) {
            let len = Int(e.pointee.d_namlen)
            withUnsafePointer(to: &e.pointee.d_name) { raw in
                raw.withMemoryRebound(to: UInt8.self, capacity: len + 1) { name in
                    if name[0] == 46 && (len == 1 || (len == 2 && name[1] == 46)) { return }
                    var st = stat()
                    let ok = name.withMemoryRebound(to: CChar.self, capacity: len + 1) {
                        fstatat(dfd, $0, &st, AT_SYMLINK_NOFOLLOW) == 0
                    }
                    if !ok { return }
                    push(name, len, st.st_mode & S_IFMT == S_IFDIR, st.st_size, st.st_mtimespec.tv_sec)
                }
            }
        }
        return true
    }
}

/// Adds everything below `startPath` (entry `startIdx`) to `ix`.
func scanTree(_ ix: Index, _ ls: Lister, _ startPath: String, _ startIdx: Int32, stop: () -> Bool = { false }) {
    var stack: [(String, Int32)] = [(startPath, startIdx)]
    while let (path, pidx) = stack.popLast() {
        if stop() { return }
        guard ls.list(path) else { continue }
        gLock.lock()
        ls.names.withUnsafeBufferPointer { nb in
            for e in ls.ents {
                let p = nb.baseAddress! + e.off
                let i = ix.add(p, e.len, pidx, e.dir, e.size, e.mtime)
                if e.dir {
                    let s = String(decoding: UnsafeBufferPointer(start: p, count: e.len), as: UTF8.self)
                    if ix.descend(s, pidx) { stack.append((path + "/" + s, i)) }
                }
            }
        }
        gLock.unlock()
    }
}

// MARK: - Roots

func notifyChanged() {
    DispatchQueue.main.async { app?.indexChanged() }
}

let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("altoque")

final class Root {
    let path: String
    let queue: DispatchQueue          // every change to `index` happens here
    var index: Index?                 // replaced under gLock
    var stream: FSEventStreamRef?
    var scanning = false
    var gone = false
    var pendingFull = false
    var lastScan: Date?               // end of the last full scan; under gLock
    var lastScanSeconds: Double?      // how long it took; under gLock
    var scanIndex: Index?             // the index a running full scan is filling; under gLock
    var isVolume: Bool { path.hasPrefix("/Volumes/") }
    let lister = Lister()

    init(path: String) {
        self.path = path
        queue = DispatchQueue(label: "altoque.root." + path, qos: .utility)
    }

    var label: String { path == homeDir ? "Home" : (path as NSString).lastPathComponent }
    var cacheURL: URL {
        cacheDir.appendingPathComponent(path.replacingOccurrences(of: "/", with: "_") + ".idx")
    }

    func start() {
        queue.async {
            if let ix = Index.load(root: self.path, from: self.cacheURL) {
                let saved = (try? FileManager.default.attributesOfItem(atPath: self.cacheURL.path))?[.modificationDate] as? Date
                gLock.lock(); self.index = ix; self.lastScan = saved; gLock.unlock()
                notifyChanged()
            }
            self.fullScan()
        }
        startStream()
    }

    func stop() {
        gone = true
        if let s = stream {
            FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s)
            stream = nil
        }
        gLock.lock(); index = nil; gLock.unlock()
    }

    /// Runs on `queue`.
    func fullScan() {
        if gone { return }
        scanning = true
        let started = Date()
        let ix = Index(root: path)
        gLock.lock(); scanIndex = ix; gLock.unlock()
        notifyChanged()
        scanTree(ix, lister, path, -1, stop: { self.gone })
        scanning = false
        gLock.lock(); scanIndex = nil; gLock.unlock()
        if gone { return }
        ix.trim()
        gLock.lock(); index = ix; lastScan = Date(); lastScanSeconds = Date().timeIntervalSince(started); gLock.unlock()
        ix.save(to: cacheURL)
        notifyChanged()
    }

    func scheduleFullScan() {
        if pendingFull { return }
        pendingFull = true
        queue.asyncAfter(deadline: .now() + 5) {
            self.pendingFull = false
            self.fullScan()
        }
    }

    func startStream() {
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        guard let s = FSEventStreamCreate(nil, fsCallback, &ctx, [path] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.5,
                                          UInt32(kFSEventStreamCreateFlagUseCFTypes)) else { return }
        FSEventStreamSetDispatchQueue(s, queue)
        FSEventStreamStart(s)
        stream = s
    }

    /// Runs on `queue`. Brings the entries of one directory in line with the disk.
    func reconcile(_ changed: String) {
        var p = changed
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        guard p == path || p.hasPrefix(path + "/") else { return }
        let comps = p.dropFirst(path.count).split(separator: "/").map(String.init)
        for (k, c) in comps.enumerated() {
            if hiddenNames.contains(c) || isOpaqueDir(c) { return }
            if k == 0 && c == "Library" && path == homeDir { return }
        }

        gLock.lock()
        guard let ix = index else { gLock.unlock(); return }
        var cur: Int32 = -1
        var curPath = path
        for c in comps {
            let u = Array(c.utf8)
            // An unknown directory: its nearest known parent finds it.
            guard let n = ix.dirMap[fnv(cur, u, u.count)], ix.flags[Int(n)] & flagDead == 0 else { break }
            cur = n
            curPath += "/" + c
        }
        var existing = [String: Int32]()
        for i in 0..<ix.count where ix.parent[i] == cur && ix.flags[i] & flagDead == 0 {
            existing[ix.name(i)] = Int32(i)
        }
        gLock.unlock()

        guard lister.list(curPath) else { return }   // gone: the event of its parent removes it

        var newDirs: [(String, Int32)] = []
        gLock.lock()
        lister.names.withUnsafeBufferPointer { nb in
            for e in lister.ents {
                let ptr = nb.baseAddress! + e.off
                let s = String(decoding: UnsafeBufferPointer(start: ptr, count: e.len), as: UTF8.self)
                if let old = existing[s], (ix.flags[Int(old)] & flagDir != 0) == e.dir {
                    ix.size[Int(old)] = e.size
                    ix.mtime[Int(old)] = e.mtime
                    existing[s] = nil
                } else {
                    let i = ix.add(ptr, e.len, cur, e.dir, e.size, e.mtime)
                    if e.dir && ix.descend(s, cur) { newDirs.append((curPath + "/" + s, i)) }
                }
            }
        }
        if !existing.isEmpty {
            var lowest = Int.max
            for (_, i) in existing { ix.flags[Int(i)] |= flagDead; lowest = min(lowest, Int(i)) }
            ix.propagateDead(from: lowest)
        }
        gLock.unlock()
        for (dp, i) in newDirs { scanTree(ix, lister, dp, i, stop: { self.gone }) }
    }
}

let fsCallback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
    let root = Unmanaged<Root>.fromOpaque(info!).takeUnretainedValue()
    if root.gone { return }
    let arr = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
    let lost = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged)
    var full = count > 300
    var dirs = Set<String>()
    for k in 0..<min(count, arr.count) {
        if flags[k] & lost != 0 { full = true }
        dirs.insert(arr[k])
    }
    if full {
        root.scheduleFullScan()
    } else {
        for d in dirs { root.reconcile(d) }
        notifyChanged()
    }
}

/// Home, /Applications and every writable local volume under /Volumes.
func rootPaths() -> [String] {
    var out = [homeDir, "/Applications"]
    for name in (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? [] {
        let p = "/Volumes/" + name
        var st = statfs()
        guard statfs(p, &st) == 0 else { continue }
        let mnt = withUnsafePointer(to: &st.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        // Not the startup disk link, not a disk image, not a network share.
        guard mnt == p, st.f_flags & UInt32(MNT_RDONLY) == 0, st.f_flags & UInt32(MNT_LOCAL) != 0 else { continue }
        out.append(p)
    }
    return out
}

// MARK: - Search

/// A search stops when this moves on.
var currentGen = 0

enum SortKey: Int { case name, path, size, date }

/// Words are ANDed. A word with * or ? is a pattern for the whole name. A word
/// with a slash looks at the full path. Quotes keep spaces. Case and accents
/// are ignored.
func performSearch(_ indexes: [Index], _ query: String, sort: SortKey, ascending: Bool, gen: Int) -> [UInt64]? {
    var tokens: [String] = []
    var cur = ""
    var quoted = false
    for ch in query {
        if ch == "\"" { quoted.toggle() }
        else if ch == " " && !quoted { if !cur.isEmpty { tokens.append(cur); cur = "" } }
        else { cur.append(ch) }
    }
    if !cur.isEmpty { tokens.append(cur) }

    var nameTerms: [UnsafeMutablePointer<CChar>] = []
    var globTerms: [UnsafeMutablePointer<CChar>] = []
    var pathTerms: [UnsafeMutablePointer<CChar>] = []
    var pathGlobs: [UnsafeMutablePointer<CChar>] = []
    for tok in tokens {
        let f = foldString(tok)
        let glob = f.contains("*") || f.contains("?")
        if f.contains("/") {
            if glob { pathGlobs.append(strdup("*" + f + "*")) } else { pathTerms.append(strdup(f)) }
        } else if glob {
            globTerms.append(strdup(f))
        } else {
            nameTerms.append(strdup(f))
        }
    }
    let pbufSize = 8192
    let pbuf = UnsafeMutablePointer<CChar>.allocate(capacity: pbufSize)
    defer {
        for p in nameTerms + globTerms + pathTerms + pathGlobs { free(p) }
        pbuf.deallocate()
    }
    let needPath = !pathTerms.isEmpty || !pathGlobs.isEmpty

    gLock.lock()
    defer { gLock.unlock() }

    // The arrays do not move while the lock is held.
    let foldBase = indexes.map { $0.fold.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress)?.assumingMemoryBound(to: CChar.self) } }
    let foldOffs = indexes.map { $0.foldOff.withUnsafeBufferPointer { $0.baseAddress } }

    var out: [UInt64] = []
    for (slot, ix) in indexes.enumerated() {
        let n = ix.count
        guard n > 0, let fb = foldBase[slot], let ob = foldOffs[slot] else { continue }
        let fl = ix.flags.withUnsafeBufferPointer { $0.baseAddress! }
        let pa = ix.parent.withUnsafeBufferPointer { $0.baseAddress! }
        let hi = UInt64(slot) << 32
        var lastParent: Int32 = -2
        var lastDir: [CChar] = []
        var i = 0
        while i < n {
            defer { i += 1 }
            if i & 0xFFFF == 0 && gen != currentGen { return nil }
            if fl[i] & flagDead != 0 { continue }
            let nm = fb + Int(ob[i])
            var ok = true
            for t in nameTerms where strstr(nm, t) == nil { ok = false; break }
            if !ok { continue }
            for t in globTerms where fnmatch(t, nm, 0) != 0 { ok = false; break }
            if !ok { continue }
            if needPath {
                if pa[i] != lastParent { lastParent = pa[i]; lastDir = ix.foldedDirPath(lastParent) }
                let dl = lastDir.count, nl = strlen(nm)
                if dl + nl + 1 > pbufSize { continue }
                lastDir.withUnsafeBufferPointer { _ = memcpy(pbuf, $0.baseAddress!, dl) }
                memcpy(pbuf + dl, nm, nl + 1)
                for t in pathTerms where strstr(pbuf, t) == nil { ok = false; break }
                if !ok { continue }
                for t in pathGlobs where fnmatch(t, pbuf, 0) != 0 { ok = false; break }
                if !ok { continue }
            }
            out.append(hi | UInt64(i))
        }
    }
    if gen != currentGen { return nil }

    @inline(__always) func namePtr(_ r: UInt64) -> UnsafePointer<CChar> {
        let s = Int(r >> 32)
        return foldBase[s]! + Int(foldOffs[s]![Int(r & 0xFFFF_FFFF)])
    }
    switch sort {
    case .name:
        out.sort { let c = strcmp(namePtr($0), namePtr($1)); return ascending ? c < 0 : c > 0 }
    case .size, .date:
        var pairs: [(Int64, UInt64)] = []
        pairs.reserveCapacity(out.count)
        for r in out {
            let ix = indexes[Int(r >> 32)], i = Int(r & 0xFFFF_FFFF)
            pairs.append((sort == .size ? ix.size[i] : Int64(ix.mtime[i]), r))
        }
        if ascending { pairs.sort { $0.0 < $1.0 } } else { pairs.sort { $0.0 > $1.0 } }
        out = pairs.map { $0.1 }
    case .path:
        var dirs: [UInt64: String] = [:]
        var keyed: [(String, UInt64)] = []
        keyed.reserveCapacity(out.count)
        for r in out {
            let slot = Int(r >> 32), i = Int(r & 0xFFFF_FFFF)
            let ix = indexes[slot]
            let key = UInt64(slot) << 32 | UInt64(UInt32(bitPattern: ix.parent[i]))
            let dir: String
            if let d = dirs[key] { dir = d } else {
                dir = String(cString: ix.foldedDirPath(ix.parent[i]) + [0])
                dirs[key] = dir
            }
            keyed.append((dir, r))
        }
        keyed.sort {
            if $0.0 != $1.0 { return ascending ? $0.0 < $1.0 : $0.0 > $1.0 }
            let c = strcmp(namePtr($0.1), namePtr($1.1))
            return ascending ? c < 0 : c > 0
        }
        out = keyed.map { $0.1 }
    }
    return out
}

struct RowInfo { var name: String; var dir: String; var size: Int64; var mtime: UInt32; var isDir: Bool }

func rowInfo(_ indexes: [Index], _ r: UInt64) -> RowInfo? {
    let slot = Int(r >> 32), i = Int(r & 0xFFFF_FFFF)
    guard slot < indexes.count else { return nil }
    let ix = indexes[slot]
    gLock.lock()
    defer { gLock.unlock() }
    guard i < ix.count else { return nil }
    return RowInfo(name: ix.name(i), dir: ix.dirPath(ix.parent[i]), size: ix.size[i], mtime: ix.mtime[i],
                   isDir: ix.flags[i] & flagDir != 0)
}

// MARK: - Window

/// A non-activating panel takes the keyboard even when the front app refuses
/// to give up activation (Edge does this), so the hotkey always lands in the
/// search field.
final class Win: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    // Quick Look asks the responder chain of the key window who feeds it.
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = app
        panel.delegate = app
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }
}

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate,
                 NSSearchFieldDelegate, NSMenuDelegate, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    var window: Win!
    let field = NSSearchField()
    let table = NSTableView()
    let status = NSTextField(labelWithString: "")
    /// Entries per root and memory, small, at the right of the status line.
    let stats = NSTextField(labelWithString: "")
    let openWithMenu = NSMenu(title: "Open With")
    var openWithTargets: [URL] = []
    var previewURLs: [URL] = []
    var roots: [Root] = []

    var results: [UInt64] = []
    var resultIndexes: [Index] = []
    // Every show starts with the newest files first. A header click lasts until the window hides.
    var sortKey = SortKey.date
    var ascending = false
    let searchQueue = DispatchQueue(label: "altoque.search", qos: .userInitiated)
    var refreshPending = false
    var icons: [String: NSImage] = [:]
    var hotKey: EventHotKeyRef?

    let dateFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .short; f.timeStyle = .short; return f
    }()
    let sizeFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter(); f.countStyle = .file; return f
    }()
    let countFormatter: NumberFormatter = {
        let f = NumberFormatter(); f.numberStyle = .decimal; return f
    }()

    func applicationDidFinishLaunching(_ note: Notification) {
        buildMenu()
        buildWindow()
        registerHotKey()
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [unowned self] in self.keyDown($0) }
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(volumesChanged), name: NSWorkspace.didMountNotification, object: nil)
        nc.addObserver(self, selector: #selector(volumeLeaving(_:)), name: NSWorkspace.willUnmountNotification, object: nil)
        nc.addObserver(self, selector: #selector(volumesChanged), name: NSWorkspace.didUnmountNotification, object: nil)
        volumesChanged()
        if CommandLine.arguments.contains("--show") { show() }
        if let k = CommandLine.arguments.firstIndex(of: "--snapshot"), CommandLine.arguments.count > k + 2 {
            snapshot(to: CommandLine.arguments[k + 1], query: CommandLine.arguments[k + 2])
        }
        // The safety net for changes that FSEvents did not report.
        Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [unowned self] _ in
            self.nextFullScan = Date().addingTimeInterval(6 * 3600)
            for r in self.roots { r.queue.async { r.fullScan() } }
        }
    }

    /// Draws the window into a PNG without showing it, then exits.
    func snapshot(to file: String, query: String) {
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [unowned self] t in
            gLock.lock()
            let ready = self.roots.allSatisfy { $0.index != nil && !$0.scanning }
            gLock.unlock()
            guard ready else { return }
            t.invalidate()
            self.field.stringValue = query
            self.window.orderBack(nil)   // visible, so index changes refresh the list as they do in use
            self.search(scrollToTop: true)
            let wait = Double(ProcessInfo.processInfo.environment["ALTOQUE_SNAPSHOT_DELAY"] ?? "") ?? 1.5
            print("ready")
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                for row in 0..<min(self.results.count, 20) { print(self.path(row: row) ?? "?") }
                self.table.selectRowIndexes([1], byExtendingSelection: false)
                let view = self.window.contentView!
                // The window, not the view, paints the background; without this the PNG is transparent.
                view.wantsLayer = true
                view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
                view.layoutSubtreeIfNeeded()
                let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: file))
                var usage = rusage()
                getrusage(RUSAGE_SELF, &usage)
                print("\(self.status.stringValue)  peak \(usage.ru_maxrss / 1_048_576) MB")
                print("stats: \(self.stats.attributedStringValue.string)")
                print(self.stats.toolTip ?? "")
                exit(0)
            }
        }
    }

    // MARK: Volumes

    @objc func volumesChanged() {
        let want = rootPaths()
        for r in roots where !want.contains(r.path) { r.stop() }
        roots.removeAll { $0.gone }
        for p in want where !roots.contains(where: { $0.path == p }) {
            let r = Root(path: p)
            roots.append(r)
            r.start()
        }
        indexChanged()
    }

    /// Lets go of the drive before the eject, so nothing of ours keeps it busy.
    @objc func volumeLeaving(_ note: Notification) {
        guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
        for r in roots where r.path == url.path { r.stop() }
        roots.removeAll { $0.gone }
        indexChanged()
    }

    // MARK: Search

    func indexChanged() {
        if refreshPending { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.refreshPending = false
            if self.window.isVisible { self.search(scrollToTop: false) } else { self.updateStatus() }
        }
    }

    func search(scrollToTop: Bool) {
        gLock.lock()
        let indexes = roots.compactMap { $0.index }
        gLock.unlock()
        currentGen += 1
        let gen = currentGen, query = field.stringValue, key = sortKey, asc = ascending
        searchQueue.async {
            guard let found = performSearch(indexes, query, sort: key, ascending: asc, gen: gen) else { return }
            DispatchQueue.main.async {
                guard gen == currentGen else { return }
                let old = scrollToTop ? [] : self.table.selectedRowIndexes
                let marks = [self.anchorRow, self.leadRow]
                let oldResults = self.results, oldIndexes = self.resultIndexes
                self.results = found
                self.resultIndexes = indexes
                self.table.reloadData()
                if scrollToTop {
                    self.table.scrollRowToVisible(0)
                } else if !old.isEmpty {
                    // An index refresh must not drop the rows the user picked: find them again by identity.
                    let (rows, moved) = self.remap(old, marks, from: oldResults, oldIndexes, to: found, indexes)
                    self.table.selectRowIndexes(rows, byExtendingSelection: false)
                    self.anchorRow = moved[0]; self.leadRow = moved[1]
                }
                self.updateStatus()
            }
        }
    }

    /// Finds the old selected rows in the new result list. Same index objects: compare the
    /// entry numbers. New index objects (a rescan or a drive change): compare the paths.
    func remap(_ old: IndexSet, _ marks: [Int], from oldResults: [UInt64], _ oldIndexes: [Index],
               to found: [UInt64], _ indexes: [Index]) -> (IndexSet, [Int]) {
        let same = oldIndexes.count == indexes.count && zip(oldIndexes, indexes).allSatisfy { $0 === $1 }
        let valid = old.filter { $0 < oldResults.count }
        var rows = IndexSet()
        var moved = [-1, -1]
        if same {
            var where_ = [UInt64: Int]()
            for o in valid { where_[oldResults[o]] = o }
            let markIds = marks.map { $0 >= 0 && $0 < oldResults.count ? oldResults[$0] : UInt64.max }
            for (row, r) in found.enumerated() where where_[r] != nil {
                rows.insert(row)
                for k in 0..<2 where markIds[k] == r { moved[k] = row }
            }
        } else {
            func p(_ list: [UInt64], _ ix: [Index], _ i: Int) -> String? {
                rowInfo(ix, list[i]).map { $0.dir + "/" + $0.name }
            }
            var want = Set(valid.compactMap { p(oldResults, oldIndexes, $0) })
            let markPaths = marks.map { $0 >= 0 && $0 < oldResults.count ? p(oldResults, oldIndexes, $0) : nil }
            for row in found.indices where !want.isEmpty {
                guard let path = p(found, indexes, row), want.remove(path) != nil else { continue }
                rows.insert(row)
                for k in 0..<2 where markPaths[k] == path { moved[k] = row }
            }
        }
        return (rows, moved)
    }

    func updateStatus() {
        var s = (countFormatter.string(from: results.count as NSNumber) ?? "\(results.count)")
            + (results.count == 1 ? " object" : " objects")
        let picked = table.selectedRowIndexes.count
        if picked > 1 { s += "   ·   " + (countFormatter.string(from: picked as NSNumber) ?? "\(picked)") + " selected" }
        status.stringValue = s
        updateStats()
    }

    /// One group of the stats line: the Mac (home and /Applications) or one external drive.
    struct StatGroup {
        var name: String
        var entries = 0
        var scanned = 0          // entries a running full scan has reached
        var scanning = false
    }

    /// "✓ Ready  ·  Mac 102k, live  ·  ⏏︎ USB 561k, live  ·  54 MB", with every root in detail
    /// (last full scan, how long it took) in the tooltip. FSEvents keep the index current between
    /// full scans, so the time of the last full scan says nothing about freshness.
    func updateStats() {
        var groups: [StatGroup] = [StatGroup(name: "Mac")]
        var long: [String] = []
        let ago = RelativeDateTimeFormatter()
        ago.unitsStyle = .short
        gLock.lock()
        for r in roots {
            var g = StatGroup(name: "⏏︎ " + r.label)
            let k = r.isVolume ? groups.count : 0
            if r.isVolume { groups.append(g) } else { g = groups[0] }
            var line = r.path + ": "
            if let ix = r.index {
                let live = ix.flags.withUnsafeBufferPointer { b in b.reduce(0) { $0 + ($1 & flagDead == 0 ? 1 : 0) } }
                g.entries += live
                line += (countFormatter.string(from: live as NSNumber) ?? "\(live)") + " entries"
            }
            if let s = r.scanIndex {
                g.scanning = true
                g.scanned += s.count
                line += ", full scan running (\(countFormatter.string(from: s.count as NSNumber) ?? "\(s.count)") so far)"
            }
            if let t = r.lastScan {
                line += ", last full scan " + dateFormatter.string(from: t) + " (" + ago.localizedString(for: t, relativeTo: Date()) + ")"
            }
            if let secs = r.lastScanSeconds {
                line += ", took " + duration(secs)
            }
            groups[k] = g
            long.append(line)
        }
        gLock.unlock()

        let busy = groups.contains { $0.scanning }
        let mb = footprintMB()
        var parts: [String] = []
        for g in groups where g.entries > 0 || g.scanning {
            if g.scanning {
                parts.append("\(g.name) scanning \(compact(g.scanned))…")
            } else {
                parts.append("\(g.name) \(compact(g.entries)), live")
            }
        }
        if groups.count == 1 { parts.append("no external drive") }
        parts.append("\(mb) MB")

        let font = stats.font!
        let text = NSMutableAttributedString(
            string: busy ? "⟳ Indexing" : "✓ Ready",
            attributes: [.font: NSFont.systemFont(ofSize: font.pointSize, weight: .semibold),
                         .foregroundColor: busy ? NSColor.systemOrange : NSColor.systemGreen])
        text.append(NSAttributedString(string: "   ·   " + parts.joined(separator: "   ·   "),
                                       attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        stats.attributedStringValue = text

        long.append("")
        long.append(busy ? "Indexing: results can be incomplete until the scan ends."
                         : "Ready: every location is scanned; changes are followed live (about 2 s).")
        long.append("Next full rescan of everything: " + shortTime(nextFullScan) + " (every 6 hours).")
        long.append("\(mb) MB in memory.")
        stats.toolTip = long.joined(separator: "\n")

        // While a scan runs, count up once a second.
        if busy && window.isVisible && !statsTick {
            statsTick = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                self.statsTick = false
                self.updateStatus()
            }
        }
    }

    /// "7:13 PM" today, "14-11-26, 9:42 PM" on another day.
    func shortTime(_ d: Date) -> String {
        if Calendar.current.isDateInToday(d) {
            return DateFormatter.localizedString(from: d, dateStyle: .none, timeStyle: .short)
        }
        return dateFormatter.string(from: d)
    }

    var nextFullScan = Date().addingTimeInterval(6 * 3600)

    var statsTick = false

    func duration(_ s: Double) -> String {
        s < 0.1 ? "<0.1 s" : s < 10 ? String(format: "%.1f s", s) : s < 120 ? "\(Int(s.rounded())) s" : "\(Int(s / 60)) min"
    }

    func compact(_ n: Int) -> String {
        switch n {
        case ..<1000: return "\(n)"
        case ..<10_000: return String(format: "%.1fk", Double(n) / 1000)
        case ..<1_000_000: return "\(n / 1000)k"
        default: return String(format: "%.1fM", Double(n) / 1_000_000)
        }
    }

    /// The figure Activity Monitor shows as Memory.
    func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : 0
    }

    func controlTextDidChange(_ note: Notification) { search(scrollToTop: true) }

    func tableViewSelectionDidChange(_ note: Notification) {
        updateStatus()
        if previewVisible {
            previewURLs = targetPaths().map { URL(fileURLWithPath: $0) }
            QLPreviewPanel.shared().reloadData()
        }
    }

    // MARK: Show and hide

    func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { app?.toggle() }
            return noErr
        }, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: 0x4646_4E44, id: 1)
        let err = RegisterEventHotKey(UInt32(kVK_ANSI_C), UInt32(cmdKey | optionKey), id,
                                      GetApplicationEventTarget(), 0, &hotKey)
        if err != noErr { FileHandle.standardError.write("altoque: Cmd+Option+C is taken (\(err))\n".data(using: .utf8)!) }
    }

    func toggle() {
        if window.isVisible && window.isKeyWindow { hide() } else { show() }
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        sortKey = .date
        ascending = false
        table.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]   // runs the search
        search(scrollToTop: true)
    }

    func hide() {
        if previewVisible { QLPreviewPanel.shared().orderOut(nil) }
        window.orderOut(nil)
        NSApp.hide(nil)
    }

    var previewVisible: Bool { QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible }

    /// Hides when the user goes to another app. The Quick Look panel and the
    /// Open With chooser take the focus without that meaning "go away".
    func windowDidResignKey(_ note: Notification) {
        DispatchQueue.main.async {
            guard self.window.isVisible, NSApp.modalWindow == nil, !self.window.isKeyWindow else { return }
            if self.previewVisible && QLPreviewPanel.shared().isKeyWindow { return }
            self.hide()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { hide(); return false }

    // MARK: Keys

    func keyDown(_ e: NSEvent) -> NSEvent? {
        let cmd = e.modifierFlags.contains(.command)
        let shift = e.modifierFlags.contains(.shift)
        // In the Quick Look panel: arrows walk the list, Space and Cmd+Y close it.
        if e.window is QLPreviewPanel {
            switch Int(e.keyCode) {
            case kVK_Space:
                togglePreview(nil); return nil
            case kVK_ANSI_Y where cmd:
                togglePreview(nil); return nil
            case kVK_DownArrow: move(1); return nil
            case kVK_UpArrow: move(-1); return nil
            default: return e
            }
        }
        guard e.window === window else { return e }
        let listFocused = window.firstResponder === table
        switch Int(e.keyCode) {
        case kVK_Escape:
            hide(); return nil
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if cmd { reveal(nil) } else { openSelected(nil) }
            return nil
        case kVK_DownArrow: move(1, extend: shift); return nil
        case kVK_UpArrow: move(-1, extend: shift); return nil
        case kVK_PageDown: move(pageRows, extend: shift); return nil
        case kVK_PageUp: move(-pageRows, extend: shift); return nil
        case kVK_ANSI_Y where cmd:
            togglePreview(nil); return nil
        case kVK_Space where listFocused:
            togglePreview(nil); return nil
        case kVK_Delete where cmd && listFocused:
            moveToTrash(nil); return nil
        case kVK_ANSI_C where cmd && shift:
            copyFullName(nil); return nil
        case kVK_ANSI_C where cmd && !fieldHasTextSelection:
            copyName(nil); return nil
        case kVK_ANSI_A where cmd && window.firstResponder === table:
            table.selectAll(nil); return nil
        case kVK_ANSI_W where cmd:
            hide(); return nil
        default:
            // Letters typed while the list has the focus go to the search field.
            if window.firstResponder === table, !cmd, let ch = e.characters, !ch.isEmpty {
                window.makeFirstResponder(field)
                field.currentEditor()?.moveToEndOfDocument(nil)
            }
            return e
        }
    }

    var pageRows: Int { max(1, Int(table.enclosingScrollView!.contentView.bounds.height / (table.rowHeight + table.intercellSpacing.height)) - 1) }

    /// True while the search field has selected text, so Cmd+C copies that text.
    var fieldHasTextSelection: Bool {
        guard let ed = field.currentEditor() as? NSTextView, window.firstResponder === ed else { return false }
        return ed.selectedRange().length > 0
    }

    /// Fixed end and moving end of a Shift+arrow selection.
    var anchorRow = -1, leadRow = -1

    func move(_ delta: Int, extend: Bool = false) {
        guard !results.isEmpty else { return }
        let sel = table.selectedRowIndexes
        let cur = sel.contains(leadRow) ? leadRow : table.selectedRow
        let next = cur < 0 ? (delta > 0 ? 0 : results.count - 1) : min(max(cur + delta, 0), results.count - 1)
        if extend {
            if !sel.contains(anchorRow) { anchorRow = cur < 0 ? next : cur }
            table.selectRowIndexes(IndexSet(min(anchorRow, next)...max(anchorRow, next)), byExtendingSelection: false)
        } else {
            anchorRow = next
            table.selectRowIndexes([next], byExtendingSelection: false)
        }
        leadRow = next
        table.scrollRowToVisible(next)
    }

    // MARK: Actions

    /// The rows an action applies to: the clicked row, the selection, or the first row.
    func targetPaths() -> [String] {
        var rows = table.selectedRowIndexes
        let clicked = table.clickedRow
        if clicked >= 0 && !rows.contains(clicked) { rows = [clicked] }
        if rows.isEmpty && !results.isEmpty { rows = [0] }
        return rows.compactMap { path(row: $0) }
    }

    func path(row: Int) -> String? {
        guard row >= 0, row < results.count, let info = rowInfo(resultIndexes, results[row]) else { return nil }
        return info.dir + "/" + info.name
    }

    @objc func openSelected(_ sender: Any?) {
        let paths = targetPaths()
        guard !paths.isEmpty else { return }
        for p in paths { NSWorkspace.shared.open(URL(fileURLWithPath: p)) }
        hide()
    }

    @objc func reveal(_ sender: Any?) {
        let urls = targetPaths().map { URL(fileURLWithPath: $0) }
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
        hide()
    }

    func copyLines(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }

    /// The full path of each target, as Everything's "Copy Full Name to Clipboard".
    @objc func copyFullName(_ sender: Any?) { copyLines(targetPaths()) }

    @objc func copyName(_ sender: Any?) { copyLines(targetPaths().map { ($0 as NSString).lastPathComponent }) }

    /// The folder that holds each target, once per folder.
    @objc func copyPath(_ sender: Any?) {
        var seen = Set<String>()
        copyLines(targetPaths().map { ($0 as NSString).deletingLastPathComponent }.filter { seen.insert($0).inserted })
    }

    /// The files themselves, to paste in Finder or attach in a mail.
    @objc func copyFile(_ sender: Any?) {
        let urls = targetPaths().map { NSURL(fileURLWithPath: $0) }
        guard !urls.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(urls)
    }

    @objc func moveToTrash(_ sender: Any?) {
        let urls = targetPaths().map { URL(fileURLWithPath: $0) }
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.recycle(urls) { _, err in
            if let err { FileHandle.standardError.write("altoque: trash failed: \(err)\n".data(using: .utf8)!) }
        }
    }

    // MARK: Open With

    /// Fills the Open With submenu each time it opens: the default app first, then
    /// every other app that can open the first target.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === openWithMenu else { return }
        menu.removeAllItems()
        openWithTargets = targetPaths().map { URL(fileURLWithPath: $0) }
        guard let first = openWithTargets.first else { return }
        let ws = NSWorkspace.shared
        let def = ws.urlForApplication(toOpen: first)
        var apps: [URL] = def.map { [$0] } ?? []
        var seen = Set(apps.map { Bundle(url: $0)?.bundleIdentifier ?? $0.path })
        let others = ws.urlsForApplications(toOpen: first).filter {
            seen.insert(Bundle(url: $0)?.bundleIdentifier ?? $0.path).inserted
        }
        apps += others.sorted {
            FileManager.default.displayName(atPath: $0.path).localizedCaseInsensitiveCompare(
                FileManager.default.displayName(atPath: $1.path)) == .orderedAscending
        }
        for (k, a) in apps.prefix(25).enumerated() {
            var title = (FileManager.default.displayName(atPath: a.path) as NSString).deletingPathExtension
            if k == 0 && def != nil { title += " (default)" }
            let item = NSMenuItem(title: title, action: #selector(openWith(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = a
            let icon = ws.icon(forFile: a.path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            menu.addItem(item)
            if k == 0 && def != nil && apps.count > 1 { menu.addItem(.separator()) }
        }
        menu.addItem(.separator())
        let other = NSMenuItem(title: "Other…", action: #selector(openWithOther(_:)), keyEquivalent: "")
        other.target = self
        menu.addItem(other)
    }

    @objc func openWith(_ sender: NSMenuItem) {
        guard let appURL = sender.representedObject as? URL, !openWithTargets.isEmpty else { return }
        NSWorkspace.shared.open(openWithTargets, withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
        hide()
    }

    @objc func openWithOther(_ sender: Any?) {
        let targets = openWithTargets
        guard !targets.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseDirectories = false
        panel.prompt = "Open"
        panel.message = "Choose an app to open " + (targets.count == 1 ? targets[0].lastPathComponent : "\(targets.count) items")
        guard panel.runModal() == .OK, let appURL = panel.url else { return }
        NSWorkspace.shared.open(targets, withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
        hide()
    }

    // MARK: Quick Look

    @objc func togglePreview(_ sender: Any?) {
        let panel = QLPreviewPanel.shared()!
        if panel.isVisible {
            panel.orderOut(nil)
            window.makeKeyAndOrderFront(nil)
        } else {
            previewURLs = targetPaths().map { URL(fileURLWithPath: $0) }
            guard !previewURLs.isEmpty else { return }
            panel.makeKeyAndOrderFront(nil)
            panel.reloadData()
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewURLs.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        previewURLs[index] as NSURL
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    func icon(_ info: RowInfo) -> NSImage {
        let ext = (info.name as NSString).pathExtension.lowercased()
        let key = info.isDir ? (ext == "app" ? "/app" : "/dir") : ext
        if let i = icons[key] { return i }
        let type: UTType = info.isDir ? (ext == "app" ? .applicationBundle : .folder)
                                      : (UTType(filenameExtension: ext) ?? .data)
        let i = NSWorkspace.shared.icon(for: type)
        icons[key] = i
        return i
    }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let id = column?.identifier, row < results.count else { return nil }
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? makeCell(id)
        guard let info = rowInfo(resultIndexes, results[row]) else { cell.textField?.stringValue = ""; return cell }
        switch id.rawValue {
        case "name":
            cell.textField?.stringValue = info.name
            cell.imageView?.image = icon(info)
        case "path":
            cell.textField?.stringValue = info.dir
        case "size":
            cell.textField?.stringValue = info.isDir ? "" : sizeFormatter.string(fromByteCount: info.size)
        default:
            cell.textField?.stringValue = info.mtime == 0 ? ""
                : dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(info.mtime)))
        }
        return cell
    }

    func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let text = NSTextField(labelWithString: "")
        text.font = .systemFont(ofSize: 12)
        text.lineBreakMode = id.rawValue == "path" ? .byTruncatingMiddle : .byTruncatingTail
        text.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(text)
        cell.textField = text
        var lead = cell.leadingAnchor
        var gap: CGFloat = 2
        if id.rawValue == "name" {
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(image)
            cell.imageView = image
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 16),
                image.heightAnchor.constraint(equalToConstant: 16),
            ])
            lead = image.trailingAnchor
            gap = 5
        }
        if id.rawValue == "size" { text.alignment = .right }
        if id.rawValue != "name" { text.textColor = .secondaryLabelColor }
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: lead, constant: gap),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
        guard let d = tableView.sortDescriptors.first, let k = d.key else { return }
        sortKey = ["name": .name, "path": .path, "size": .size, "date": .date][k] ?? .date
        ascending = d.ascending
        search(scrollToTop: true)
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        path(row: row).map { NSURL(fileURLWithPath: $0) }
    }

    // MARK: Construction

    func buildMenu() {
        // No menu bar is shown, but the field needs these for Cmd+X, C, V, A and Z.
        let main = NSMenu()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let item = NSMenuItem()
        item.submenu = edit
        main.addItem(NSMenuItem())
        main.addItem(item)
        NSApp.mainMenu = main
    }

    func buildWindow() {
        window = Win(contentRect: NSRect(x: 0, y: 0, width: 980, height: 580),
                     styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
                     backing: .buffered, defer: false)
        window.hidesOnDeactivate = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(b)?.isHidden = true
        }
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.collectionBehavior = [.moveToActiveSpace]
        window.minSize = NSSize(width: 480, height: 240)

        field.placeholderString = "Search"
        field.font = .systemFont(ofSize: 14)
        field.delegate = self
        field.sendsWholeSearchString = false
        field.focusRingType = .none

        let columns: [(String, String, CGFloat, CGFloat)] = [
            ("name", "Name", 330, 120), ("path", "Path", 380, 100),
            ("size", "Size", 80, 60), ("date", "Date Modified", 140, 90),
        ]
        for (id, title, width, minWidth) in columns {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title
            c.width = width
            c.minWidth = minWidth
            c.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: id == "name" || id == "path")
            table.addTableColumn(c)
        }
        let keyName = ["name", "path", "size", "date"][sortKey.rawValue]
        table.sortDescriptors = [NSSortDescriptor(key: keyName, ascending: ascending)]
        table.dataSource = self
        table.delegate = self
        table.style = .plain
        table.rowHeight = 20
        table.allowsMultipleSelection = true
        table.usesAlternatingRowBackgroundColors = false
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.autosaveName = "results"
        table.autosaveTableColumns = true
        table.target = self
        table.doubleAction = #selector(openSelected(_:))
        table.setDraggingSourceOperationMask([.copy, .link], forLocal: false)
        // Right-click menu after Everything's. The shortcuts shown are handled in keyDown.
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, _ key: String = "", _ mods: NSEvent.ModifierFlags = []) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = mods
            item.target = self
            menu.addItem(item)
        }
        add("Open", #selector(openSelected(_:)), "\r")
        let openWith = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
        openWithMenu.delegate = self
        openWith.submenu = openWithMenu
        menu.addItem(openWith)
        add("Open Path", #selector(reveal(_:)), "\r", .command)
        add("Quick Look", #selector(togglePreview(_:)), "y", .command)
        menu.addItem(.separator())
        add("Copy Name", #selector(copyName(_:)), "c", .command)
        add("Copy Full Name", #selector(copyFullName(_:)), "c", [.command, .shift])
        add("Copy Path", #selector(copyPath(_:)))
        add("Copy File", #selector(copyFile(_:)))
        menu.addItem(.separator())
        add("Move to Trash", #selector(moveToTrash(_:)), "\u{8}", .command)
        table.menu = menu

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.drawsBackground = false

        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stats.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        stats.textColor = .secondaryLabelColor
        stats.alignment = .right
        stats.lineBreakMode = .byTruncatingHead
        stats.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        let content = NSView()
        for v in [field, scroll, status, stats] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            field.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            field.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            field.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -4),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            status.trailingAnchor.constraint(lessThanOrEqualTo: stats.leadingAnchor, constant: -16),
            status.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -5),
            stats.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            stats.firstBaselineAnchor.constraint(equalTo: status.firstBaselineAnchor),
        ])
        window.contentView = content
        window.setFrameAutosaveName("main")
        if !window.setFrameUsingName("main") { window.center() }
    }
}

// MARK: - Start

var app: App?
setvbuf(stdout, nil, _IOLBF, 0)

func runTest(_ words: [String]) {
    setvbuf(stdout, nil, _IOLBF, 0)
    var indexes: [Index] = []
    for p in rootPaths() {
        let t = Date()
        let ix = Index(root: p)
        scanTree(ix, Lister(), p, -1)
        indexes.append(ix)
        print(String(format: "%@: %d entries in %.1f s", p, ix.count, Date().timeIntervalSince(t)))
    }
    let query = words.joined(separator: " ")
    for (label, key, asc) in [("date", SortKey.date, false), ("name", SortKey.name, true)] {
        let t = Date()
        let found = performSearch(indexes, query, sort: key, ascending: asc, gen: currentGen) ?? []
        print(String(format: "\"%@\" by %@: %d matches in %.0f ms", query, label, found.count, Date().timeIntervalSince(t) * 1000))
        for r in found.prefix(12) {
            guard let i = rowInfo(indexes, r) else { continue }
            print("  \(i.dir)/\(i.name)  \(i.isDir ? "dir" : String(i.size))  \(Date(timeIntervalSince1970: TimeInterval(i.mtime)))")
        }
    }
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    print("peak memory: \(usage.ru_maxrss / 1_048_576) MB")
}

if CommandLine.arguments.count >= 2 && CommandLine.arguments[1] == "--test" {
    runTest(Array(CommandLine.arguments.dropFirst(2)))
    exit(0)
}

let delegate = App()
app = delegate
NSApplication.shared.delegate = delegate
NSApp.setActivationPolicy(.accessory)
NSApp.run()
