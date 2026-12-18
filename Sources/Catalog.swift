// Drive catalog: remembers what is on every backup drive, so it can be searched
// while the drive sits on a shelf. A drive is listed each time it is plugged in
// (read-only, nothing is ever written to it) and after every offload to it.
//
// Storage: one pair of files per drive in the catalog folder (a synced folder —
// iCloud Drive, Dropbox — so every Mac shares it; default Application Support):
//   <volume UUID>.json        drive name, sizes, when it was listed, top folders
//   <volume UUID>.list.lzfse  one line per file: path \t size \t mtime (unix s)
// One file per drive means two Macs never write the same file at the same time.

import SwiftUI
import Combine
import AppKit
import DiskArbitration

struct DriveFolder: Codable, Hashable {
    var name: String
    var files: Int
    var bytes: Int64
}

struct DriveInfo: Codable, Identifiable, Hashable {
    var uuid: String
    var name: String
    var capacity: Int64
    var free: Int64
    var files: Int
    var bytes: Int64
    var indexedAt: Date
    var indexedOn: String
    /// Top-level folders with their sizes.
    var folders: [DriveFolder]
    /// Folders holding a Day Offload contact sheet (drive-relative paths).
    var sheets: [String]
    var ignored: Bool?
    var id: String { uuid }
}

struct CatalogHit: Identifiable {
    let id = UUID()
    let uuid: String
    /// Drive-relative path of the file or folder.
    let path: String
    let isFolder: Bool
    let files: Int
    let bytes: Int64
    let mtime: Date?
    var name: String { (path as NSString).lastPathComponent }
    var parent: String { (path as NSString).deletingLastPathComponent }
}

/// Plain functions that run off the main thread (indexing, loading, searching).
enum CatalogIO {
    static let defaultFolder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Day Offload/Drive Catalog")

    static var folder: URL {
        if let p = UserDefaults.standard.string(forKey: "catalogFolder") { return URL(fileURLWithPath: p) }
        return defaultFolder
    }

    static func infoURL(_ uuid: String, in f: URL = folder) -> URL { f.appendingPathComponent("\(uuid).json") }
    static func listURL(_ uuid: String, in f: URL = folder) -> URL { f.appendingPathComponent("\(uuid).list.lzfse") }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]; return e
    }()
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    static func loadAll(in f: URL = folder) -> [DriveInfo] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: f.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.compactMap { n in
            guard let d = try? Data(contentsOf: f.appendingPathComponent(n)) else { return nil }
            return try? decoder.decode(DriveInfo.self, from: d)
        }
    }

    static func save(_ info: DriveInfo, list: Data?) throws {
        let f = folder
        try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
        if let list {
            let packed = try (list as NSData).compressed(using: .lzfse) as Data
            try packed.write(to: listURL(info.uuid, in: f), options: .atomic)
        }
        try encoder.encode(info).write(to: infoURL(info.uuid, in: f), options: .atomic)
    }

    /// Mounted volume for a UUID, if that drive is plugged in now.
    static func mounted(_ uuid: String) -> URL? {
        let vols = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeUUIDStringKey],
                                                         options: [.skipHiddenVolumes]) ?? []
        return vols.first { volumeID($0) == uuid }
    }

    static func isDiskImage(_ vol: URL) -> Bool {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, vol as CFURL),
              let desc = DADiskCopyDescription(disk) as? [String: Any] else { return false }
        return (desc[kDADiskDescriptionDeviceModelKey as String] as? String)?.contains("Disk Image") == true
    }

    /// External, local, not a disk image, not a camera card.
    static func shouldList(_ vol: URL, dests: [String], known: Set<String> = []) -> Bool {
        skipReason(vol, dests: dests, known: known) == nil
    }

    /// Why a mounted volume isn't listed automatically (nil = list it).
    /// `known`: drives already in the catalog — someone chose to list them, so the
    /// "might be a card" guess no longer applies to them.
    static func skipReason(_ vol: URL, dests: [String], known: Set<String> = [], force: Bool = false) -> SkipReason? {
        guard vol.path.hasPrefix("/Volumes/") else { return .system }
        let keys: Set<URLResourceKey> = [.volumeIsRootFileSystemKey, .volumeIsLocalKey, .volumeIsInternalKey]
        guard let v = try? vol.resourceValues(forKeys: keys) else { return .unreadable }
        if v.volumeIsRootFileSystem == true { return .system }
        guard let id = volumeID(vol) else { return .noID }
        // A drive we can't read yet (e.g. macOS is still asking for removable-volume access)
        // is not listed: unreadable must never count as "not a card".
        if !force && !known.contains(id) {
            if v.volumeIsLocal == false { return .network }
            if isDiskImage(vol) { return .diskImage }
        }
        guard let signs = cameraSigns(vol) else { return .unreadable }
        if force || known.contains(id) { return nil }
        if v.volumeIsInternal == true { return .internalDisk }
        if signs { return .card }
        // Camera-type media (.mov, .mp4, .wav…) near the top: could be a card, could be a
        // drive of footage. Not listed by itself; "List it" in the Drives tab settles it.
        if looksLikeCard(vol, dests: dests) { return .maybeCard }
        return nil
    }

    enum SkipReason: String {
        case system, noID, unreadable, network, diskImage, internalDisk, card, maybeCard
        /// Shown in the Drives tab (nil = don't show this volume at all).
        var text: String? {
            switch self {
            case .system: return nil
            case .noID: return "macOS gives this drive's format no ID, so it can't be tracked"
            case .unreadable: return "Day Offload can't read it — check Removable Volumes access in System Settings › Privacy & Security"
            case .network, .diskImage: return nil  // not backup drives: not worth a row
            case .internalDisk: return "macOS reports it as an internal disk"
            case .card: return "looks like a camera card"
            case .maybeCard: return "has video or audio clips near the top, so it might be a camera card"
            }
        }
        /// A "List it" button makes sense (the drive can be read and tracked).
        var canForce: Bool { ![.system, .noID, .unreadable].contains(self) }
    }

    /// Files only a camera writes at the top of its card.
    static let cardOnlyExtensions: Set<String> = ["braw", "r3d", "mxf", "ari", "arx", "crm", "insv", "lrv", "mts", "m2ts"]

    /// True if the volume's top level looks like a camera card, nil if it can't be read.
    /// Unlike `looksLikeCard` this ignores the backup-drive memory (`notCardVolumes`, saved
    /// destinations): a card that was once picked by mistake is still a card.
    static func cameraSigns(_ vol: URL) -> Bool? {
        let fm = FileManager.default
        guard let top = try? fm.contentsOfDirectory(atPath: vol.path) else { return nil }
        let names = top.filter { !$0.hasPrefix(".") }
        // Day Offload / Stow records near the top: a backup drive.
        if names.contains("_offload_manifest.csv") || names.contains("_verification") { return false }
        for n in names {
            var dir: ObjCBool = false
            guard fm.fileExists(atPath: vol.appendingPathComponent(n).path, isDirectory: &dir), dir.boolValue else { continue }
            let sub = (try? fm.contentsOfDirectory(atPath: vol.appendingPathComponent(n).path)) ?? []
            if sub.contains("_offload_manifest.csv") || sub.contains("_verification") { return false }
        }
        for n in names {
            if cameraFolders.contains(n.uppercased()) || n.uppercased().hasSuffix(".RDM") { return true }
            if cardOnlyExtensions.contains((n as NSString).pathExtension.lowercased()) { return true }
        }
        return false
    }

    /// Lists every file on the drive. Read-only. Hidden files, Day Offload thumbnails and
    /// unfinished `.partial` copies are left out; app/library bundles count as one item.
    /// Returns nil if the drive went away or `cancelled()` became true.
    /// Why the last `index` call returned nil (shown in the Drives tab instead of failing silently).
    nonisolated(unsafe) static var lastFailure: String?

    static func index(_ vol: URL, progress: (Int) -> Void, cancelled: () -> Bool) -> (DriveInfo, Data)? {
        lastFailure = nil
        guard let uuid = volumeID(vol) else { lastFailure = "macOS gives this drive no ID"; return nil }
        guard (try? FileManager.default.contentsOfDirectory(atPath: vol.path)) != nil else {
            lastFailure = "Day Offload can't read it — allow Removable Volumes for Day Offload in System Settings › Privacy & Security (each dev build asks again)"
            return nil
        }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .totalFileAllocatedSizeKey,
                                      .contentModificationDateKey]
        guard let e = FileManager.default.enumerator(at: vol, includingPropertiesForKeys: keys,
                                                     options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                     errorHandler: { _, _ in true }) else { lastFailure = "couldn't open the drive"; return nil }
        let base = vol.standardizedFileURL.path
        // Never hold up an eject: EjectWatch flags the drive the moment macOS asks to unmount it,
        // this walk stops within one file, and the enumerator (and its open folders) is released.
        EjectWatch.shared.begin(base)
        defer { EjectWatch.shared.end(base) }
        func stop() -> Bool {
            if EjectWatch.shared.isEjecting(base) { lastFailure = "the drive is being ejected"; return true }
            if cancelled() { lastFailure = "stopped"; return true }
            return false
        }
        var out = Data(); out.reserveCapacity(4 << 20)
        var files = 0, total: Int64 = 0
        var top: [String: DriveFolder] = [:]
        var sheets: [String] = []
        let tab = UInt8(ascii: "\t"), nl = UInt8(ascii: "\n")

        func rel(_ u: URL) -> String {
            let p = u.standardizedFileURL.path
            let r = p.hasPrefix(base + "/") ? String(p.dropFirst(base.count + 1)) : u.lastPathComponent
            // HFS+ stores decomposed Unicode (e.g. Japanese dakuten): store composed so search matches what's typed.
            return r.precomposedStringWithCanonicalMapping
                .replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
        }
        func packageSize(_ u: URL) -> Int64 {
            var s: Int64 = 0
            if let pe = FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey], options: [],
                                                       errorHandler: { _, _ in true }) {
                for case let f as URL in pe {
                    if stop() { break }
                    s += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                }
            }
            return s
        }

        var seen = 0
        for case let url as URL in e {
            if stop() { return nil }
            seen += 1
            if seen % 2000 == 0 {
                if !FileManager.default.fileExists(atPath: base) { lastFailure = "the drive was unplugged"; return nil }
                progress(files)
            }
            let name = url.lastPathComponent
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            let isPackage = v.isPackage == true
            if v.isDirectory == true && !isPackage {
                if name == "_thumbnails" { e.skipDescendants() }
                continue
            }
            if name.hasSuffix(".partial") { continue }
            let r = rel(url)
            if name == "_contact_sheet.html" { sheets.append((r as NSString).deletingLastPathComponent) }
            let size = isPackage ? packageSize(url) : Int64(v.fileSize ?? 0)
            let mtime = Int64(v.contentModificationDate?.timeIntervalSince1970 ?? 0)
            out.append(contentsOf: Array(r.utf8)); out.append(tab)
            out.append(contentsOf: Array(String(size).utf8)); out.append(tab)
            out.append(contentsOf: Array(String(mtime).utf8)); out.append(nl)
            files += 1; total += size
            let parts = r.split(separator: "/", maxSplits: 1)
            let first = parts.count > 1 ? String(parts[0]) : "(top level files)"
            top[first, default: DriveFolder(name: first, files: 0, bytes: 0)].files += 1
            top[first]!.bytes += size
        }
        if stop() { return nil }
        if !FileManager.default.fileExists(atPath: base) { lastFailure = "the drive was unplugged"; return nil }
        let rv = try? vol.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeLocalizedNameKey])
        let info = DriveInfo(uuid: uuid, name: rv?.volumeLocalizedName ?? vol.lastPathComponent,
                             capacity: Int64(rv?.volumeTotalCapacity ?? 0), free: Int64(rv?.volumeAvailableCapacity ?? 0),
                             files: files, bytes: total, indexedAt: Date(), indexedOn: Host.current().localizedName ?? "",
                             folders: top.values.sorted { $0.bytes > $1.bytes }, sheets: sheets.sorted(), ignored: nil)
        return (info, out)
    }

    struct FolderView {
        var folders: [CatalogHit] = []
        var files: [CatalogHit] = []
        var moreFolders = 0, moreFiles = 0
    }

    /// The direct contents of a folder (drive-relative path, "" for the top), from the list:
    /// subfolders with their total file count and size, then files.
    static func children(of path: String, uuid: String, raw: Data, cap: Int = 500) -> FolderView {
        let prefix = Array((path.isEmpty ? "" : path + "/").utf8)
        var folders: [String: (files: Int, bytes: Int64, mtime: Int64)] = [:]
        var files: [CatalogHit] = []
        raw.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            guard let base = b.baseAddress else { return }
            let n = b.count, p = prefix.count
            var s = 0
            while s < n {
                let nl = memchr(base + s, 10, n - s).map { base.distance(to: UnsafeRawPointer($0)) } ?? n
                defer { s = nl + 1 }
                guard nl - s > p, prefix.withUnsafeBytes({ memcmp(base + s, $0.baseAddress!, p) == 0 }) || p == 0 else { continue }
                guard let line = String(bytes: UnsafeRawBufferPointer(start: base + s + p, count: nl - s - p), encoding: .utf8) else { continue }
                let f = line.split(separator: "\t", omittingEmptySubsequences: false)
                guard f.count >= 3 else { continue }
                let size = Int64(f[1]) ?? 0, mtime = Int64(f[2]) ?? 0
                if let slash = f[0].firstIndex(of: "/") {
                    let name = String(f[0][..<slash])
                    var e = folders[name] ?? (0, 0, 0)
                    e.files += 1; e.bytes += size; e.mtime = max(e.mtime, mtime)
                    folders[name] = e
                } else {
                    files.append(CatalogHit(uuid: uuid, path: path.isEmpty ? String(f[0]) : path + "/" + f[0], isFolder: false,
                                            files: 1, bytes: size, mtime: Date(timeIntervalSince1970: TimeInterval(mtime))))
                }
            }
        }
        var v = FolderView()
        let fs = folders.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
        v.folders = fs.prefix(cap).map { k, e in
            CatalogHit(uuid: uuid, path: path.isEmpty ? k : path + "/" + k, isFolder: true, files: e.files, bytes: e.bytes,
                       mtime: Date(timeIntervalSince1970: TimeInterval(e.mtime)))
        }
        v.moreFolders = max(fs.count - cap, 0)
        files.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        v.moreFiles = max(files.count - cap, 0)
        v.files = Array(files.prefix(cap))
        return v
    }

    /// The decompressed list, plus a copy with A–Z folded to a–z (same byte offsets) for searching.
    static func loadList(_ uuid: String) -> (raw: Data, lower: Data)? {
        guard let packed = try? Data(contentsOf: listURL(uuid)),
              let raw = try? (packed as NSData).decompressed(using: .lzfse) as Data else { return nil }
        var lower = raw
        lower.withUnsafeMutableBytes { (b: UnsafeMutableRawBufferPointer) in
            for i in 0..<b.count where b[i] >= 65 && b[i] <= 90 { b[i] += 32 }
        }
        return (raw, lower)
    }

    static func fold(_ s: String) -> String {
        String(s.precomposedStringWithCanonicalMapping.map { c in
            c.isASCII ? Character(c.lowercased()) : c
        })
    }

    /// Every file or folder whose path matches all the words. A file whose own name matches
    /// is a file hit; otherwise the hit is the first folder on its path that makes the match,
    /// and that folder's files are added up into one row.
    static func search(_ query: String, uuid: String, list: (raw: Data, lower: Data), limit: Int) -> [CatalogHit] {
        let words = query.split(separator: " ").map { fold(String($0)) }.filter { !$0.isEmpty }
        guard let first = words.first else { return [] }
        let firstBytes = Array(first.utf8)
        var hits: [CatalogHit] = []
        var folderIndex: [String: Int] = [:]
        list.lower.withUnsafeBytes { (lo: UnsafeRawBufferPointer) in
            list.raw.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard let lb = lo.baseAddress, let rb = raw.baseAddress else { return }
                let n = lo.count
                var pos = 0
                while pos < n {
                    guard let m = firstBytes.withUnsafeBytes({ memmem(lb + pos, n - pos, $0.baseAddress!, $0.count) }) else { break }
                    let at = lb.distance(to: UnsafeRawPointer(m))
                    var s = at; while s > 0 && lo[s - 1] != 10 { s -= 1 }
                    var end = at; while end < n && lo[end] != 10 { end += 1 }
                    pos = end + 1
                    guard let line = String(bytes: UnsafeRawBufferPointer(start: rb + s, count: end - s), encoding: .utf8) else { continue }
                    let f = line.split(separator: "\t", omittingEmptySubsequences: false)
                    guard f.count >= 3 else { continue }
                    let path = String(f[0])
                    let lowered = fold(path)
                    guard words.allSatisfy({ lowered.contains($0) }) else { continue }
                    let size = Int64(f[1]) ?? 0
                    let mtime = Int64(f[2]).map { Date(timeIntervalSince1970: TimeInterval($0)) }
                    // Shortest leading part of the path that contains every word.
                    let comps = path.split(separator: "/").map(String.init)
                    var k = comps.count
                    var acc = ""
                    for (i, c) in comps.enumerated() {
                        acc += (i == 0 ? "" : "/") + fold(c)
                        if words.allSatisfy({ acc.contains($0) }) { k = i + 1; break }
                    }
                    if k >= comps.count {
                        if hits.count < limit {
                            hits.append(CatalogHit(uuid: uuid, path: path, isFolder: false, files: 1, bytes: size, mtime: mtime))
                        }
                    } else {
                        let folder = comps[0..<k].joined(separator: "/")
                        if let i = folderIndex[folder] {
                            let h = hits[i]
                            hits[i] = CatalogHit(uuid: uuid, path: folder, isFolder: true, files: h.files + 1,
                                                 bytes: h.bytes + size, mtime: max(h.mtime ?? .distantPast, mtime ?? .distantPast))
                        } else if hits.count < limit {
                            folderIndex[folder] = hits.count
                            hits.append(CatalogHit(uuid: uuid, path: folder, isFolder: true, files: 1, bytes: size, mtime: mtime))
                        }
                    }
                }
            }
        }
        // Folders first (a project folder is usually what's being looked for), then files.
        return hits.sorted { ($0.isFolder ? 0 : 1, $0.path) < ($1.isFolder ? 0 : 1, $1.path) }
    }
}

/// Runs headless from the launchd mount helper: list backup drives that were just plugged
/// in while the app is closed. Skips drives listed in the last 10 minutes.
/// Listens for macOS asking to unmount a drive (Finder eject, diskutil, the menu bar) and
/// makes any listing of that drive stop and let go before the unmount goes ahead, so
/// Day Offload never causes "the disk wasn't ejected because a program may be using it".
final class EjectWatch: @unchecked Sendable {
    static let shared = EjectWatch()
    private let lock = NSLock()
    /// Drives macOS asked to unmount, and when. Kept for a minute so a queued listing
    /// of the same drive doesn't start again while the eject is going through.
    private var ejecting: [String: Date] = [:]
    private var listing = Set<String>()
    private var session: DASession?
    private let queue = DispatchQueue(label: "co.move-ment.dayoffload.ejectwatch")

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard session == nil, let s = DASessionCreate(kCFAllocatorDefault) else { return }
        DASessionSetDispatchQueue(s, queue)
        DARegisterDiskUnmountApprovalCallback(s, nil, ejectWatchApproval, nil)
        session = s
    }

    func begin(_ path: String) { lock.lock(); listing.insert(path); lock.unlock() }
    func end(_ path: String) { lock.lock(); listing.remove(path); lock.unlock() }
    func isEjecting(_ path: String) -> Bool { lock.lock(); defer { lock.unlock() }; return ejecting[path].map { Date().timeIntervalSince($0) < 60 } ?? false }

    /// Called on the DiskArbitration queue before an unmount: flag the drive and wait
    /// (at most 5 s) until the listing has stopped, then let the unmount go ahead.
    func unmounting(_ path: String) {
        lock.lock(); ejecting[path] = Date(); lock.unlock()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            lock.lock(); let busy = listing.contains(path); lock.unlock()
            if !busy { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
}

/// DiskArbitration unmount-approval callback: never objects, only makes the listing let go first.
private func ejectWatchApproval(_ disk: DADisk, _ context: UnsafeMutableRawPointer?) -> Unmanaged<DADissenter>? {
    if let d = DADiskCopyDescription(disk) as? [String: Any],
       let u = d[kDADiskDescriptionVolumePathKey as String] as? URL {
        EjectWatch.shared.unmounting(u.standardizedFileURL.path)
    }
    return nil
}

func catalogMountCheck(dests: [String]) {
    guard UserDefaults.standard.object(forKey: "catalogAuto") as? Bool ?? true else { return }
    EjectWatch.shared.start()
    let vols = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
    let known = Dictionary(CatalogIO.loadAll().map { ($0.uuid, $0) }, uniquingKeysWith: { a, _ in a })
    let listed = Set(known.values.filter { $0.ignored != true }.map(\.uuid))
    for v in vols where CatalogIO.shouldList(v, dests: dests, known: listed) {
        guard let id = volumeID(v) else { continue }
        if let k = known[id], k.ignored == true || Date().timeIntervalSince(k.indexedAt) < 600 { continue }
        if let r = CatalogIO.index(v, progress: { _ in }, cancelled: { false }) {
            try? CatalogIO.save(r.0, list: r.1)
        }
    }
}

@MainActor
final class DriveCatalog: ObservableObject {
    static let shared = DriveCatalog()

    @Published var drives: [DriveInfo] = []
    @Published var connected: Set<String> = []
    /// Drive being listed now and how many files so far.
    @Published var indexing: (name: String, files: Int)?
    @Published var waiting: [URL] = []
    /// Connected drives that weren't listed, and why (shown with a "List it" button).
    @Published var skipped: [URL: CatalogIO.SkipReason] = [:]
    @Published var lastError: String?

    @Published var query = ""
    @Published var hits: [String: [CatalogHit]] = [:]
    @Published var searching = false

    /// Folder being browsed: drive UUID + drive-relative path ("" = top of the drive).
    @Published var browsing: (uuid: String, path: String)?
    @Published var folderView: CatalogIO.FolderView?
    private var browseTask: Task<Void, Never>?

    @Published var auto: Bool = UserDefaults.standard.object(forKey: "catalogAuto") as? Bool ?? true {
        didSet { UserDefaults.standard.set(auto, forKey: "catalogAuto") }
    }
    @Published var folder: URL = CatalogIO.folder

    private var lists: [String: (at: Date, raw: Data, lower: Data)] = [:]
    private var searchTask: Task<Void, Never>?
    private var started = false

    var visible: [DriveInfo] { drives.filter { $0.ignored != true }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
    var ignoredDrives: [DriveInfo] { drives.filter { $0.ignored == true } }

    func reload(then: (() -> Void)? = nil) {
        let f = folder
        Task {
            let all = await Task.detached { CatalogIO.loadAll(in: f) }.value
            self.drives = all
            self.refreshConnected()
            then?()
        }
    }

    func refreshConnected() {
        let vols = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeUUIDStringKey],
                                                         options: [.skipHiddenVolumes]) ?? []
        connected = Set(vols.compactMap(volumeID))
    }

    /// At launch: list plugged-in drives that are new, or weren't listed in the last hour.
    private var staleTimer: Timer?

    /// Drives that stay plugged in get no mount event: every 30 min, list again any connected
    /// drive whose list is more than 3 h old (or whose listing was cut short).
    func relistStale() {
        guard auto, indexing == nil else { return }
        refreshConnected()
        for d in drives where d.ignored != true && connected.contains(d.uuid)
            && Date().timeIntervalSince(d.indexedAt) > 3 * 3600 {
            if let v = CatalogIO.mounted(d.uuid), !waiting.contains(v) { enqueue(v, force: true) }
        }
    }

    func start() {
        guard !started else { return }
        started = true
        EjectWatch.shared.start()
        staleTimer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { _ in
            Task { @MainActor in DriveCatalog.shared.relistStale() }
        }
        reload()
        guard auto else { return }
        let vols = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        Task {
            let all = await Task.detached { CatalogIO.loadAll() }.value
            for v in vols {
                let k = volumeID(v).flatMap { id in all.first { $0.uuid == id } }
                if let k, k.ignored == true || Date().timeIntervalSince(k.indexedAt) < 3600 { continue }
                // Already in the catalog: someone chose to list it, so no "might be a card" guess.
                self.enqueue(v, force: k != nil)
            }
        }
    }

    func mounted(_ vol: URL) {
        refreshConnected()
        guard auto else { return }
        // Read the catalog folder fresh: a drive listed on another Mac (or before this window
        // loaded the catalog) still counts as known, so it's listed again, not second-guessed.
        let f = folder
        Task {
            let all = await Task.detached { CatalogIO.loadAll(in: f) }.value
            let k = volumeID(vol).flatMap { id in all.first { $0.uuid == id } }
            if k?.ignored == true { return }
            self.enqueue(vol, force: k != nil)
        }
    }

    func unmounted(_ vol: URL?) {
        refreshConnected()
        if let vol { waiting.removeAll { $0 == vol }; skipped[vol] = nil }
    }

    /// After an offload: list the drives that were written to.
    func refresh(paths: [URL]) {
        guard auto else { return }
        for p in paths { if let v = volumeOf(p) { enqueue(v, force: true) } }
    }

    /// Queue a drive for listing (checked off the main thread: only backup drives, not cards).
    func enqueue(_ vol: URL, force: Bool = false) {
        let dests = savedDestinations()
        let ignored = Set(drives.filter { $0.ignored == true }.map(\.uuid))
        let known = Set(drives.filter { $0.ignored != true }.map(\.uuid))
        Task {
            let reason = await Task.detached { CatalogIO.skipReason(vol, dests: dests, known: known, force: force) }.value
            if let reason {
                if let t = reason.text {
                    self.skipped[vol] = reason
                    if force { self.lastError = "Couldn't list “\(vol.lastPathComponent)”: \(t)." }
                }
                return
            }
            self.skipped[vol] = nil
            guard let id = volumeID(vol), force || !ignored.contains(id) else { return }
            if !self.waiting.contains(vol) { self.waiting.append(vol) }
            self.next()
        }
    }

    /// Connected drives that are neither listed nor hidden: check them again (e.g. after
    /// allowing drive access), so the Drives tab can say why each one isn't listed.
    func checkUnlisted() {
        refreshConnected()
        let listedOrIgnored = Set(drives.map(\.uuid))
        let vols = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        skipped = skipped.filter { vols.contains($0.key) }
        for v in vols where volumeID(v).map({ !listedOrIgnored.contains($0) }) ?? true {
            if waiting.contains(v) || indexing?.name == v.lastPathComponent { continue }
            enqueue(v)
        }
    }

    func rescan(_ d: DriveInfo) {
        lastError = nil
        guard let v = CatalogIO.mounted(d.uuid) else { lastError = "“\(d.name)” isn't connected."; return }
        enqueue(v, force: true)
    }

    func cancelIndexing() { DriveCatalog.cancelRequested = true }

    private func next() {
        guard indexing == nil, !waiting.isEmpty else { return }
        let vol = waiting.removeFirst()
        guard FileManager.default.fileExists(atPath: vol.path) else { next(); return }
        DriveCatalog.cancelRequested = false
        indexing = (vol.lastPathComponent, 0)
        let wasIgnored = drives.first { $0.uuid == volumeID(vol) }?.ignored == true
        Task.detached {
            let result = CatalogIO.index(vol, progress: { n in
                Task { @MainActor in DriveCatalog.shared.indexing?.files = n }
            }, cancelled: { DriveCatalog.cancelRequested })
            let failure = CatalogIO.lastFailure
            let err: String? = {
                guard let r = result else {
                    return failure == nil || failure == "stopped" ? nil : "Couldn't list “\(vol.lastPathComponent)”: \(failure!)."
                }
                guard !wasIgnored else { return nil }
                do { try CatalogIO.save(r.0, list: r.1); return nil } catch { return "Couldn't save the drive list: \(error.localizedDescription)" }
            }()
            await MainActor.run {
                let c = DriveCatalog.shared
                c.lastError = err
                c.indexing = nil
                if let info = result?.0, err == nil, !wasIgnored {
                    c.lists[info.uuid] = nil
                    c.drives.removeAll { $0.uuid == info.uuid }
                    c.drives.append(info)
                    if !c.query.isEmpty { c.search() }
                    CatalogSync.shared.run()
                }
                c.refreshConnected()
                c.next()
            }
        }
    }

    nonisolated(unsafe) static var cancelRequested = false

    /// Stop listing a drive and forget it (on every Mac that shares the catalog folder).
    func ignore(_ d: DriveInfo) {
        var i = d; i.ignored = true; i.folders = []; i.sheets = []; i.files = 0; i.bytes = 0
        try? FileManager.default.removeItem(at: CatalogIO.listURL(d.uuid))
        try? CatalogIO.save(i, list: nil)
        lists[d.uuid] = nil
        hits[d.uuid] = nil
        reload()
        CatalogSync.shared.run()
    }

    func unignore(_ d: DriveInfo) {
        try? FileManager.default.removeItem(at: CatalogIO.infoURL(d.uuid))
        reload()
        if let v = CatalogIO.mounted(d.uuid) { enqueue(v, force: true) }
    }

    /// Use another folder for the catalog. Drives already listed are copied over
    /// unless the new folder has a newer list for the same drive.
    func setFolder(_ new: URL) {
        let old = folder
        UserDefaults.standard.set(new.path, forKey: "catalogFolder")
        folder = new
        let fm = FileManager.default
        try? fm.createDirectory(at: new, withIntermediateDirectories: true)
        let there = Dictionary(CatalogIO.loadAll(in: new).map { ($0.uuid, $0.indexedAt) }, uniquingKeysWith: { a, _ in a })
        for d in CatalogIO.loadAll(in: old) where (there[d.uuid] ?? .distantPast) < d.indexedAt {
            for (a, b) in [(CatalogIO.listURL(d.uuid, in: old), CatalogIO.listURL(d.uuid, in: new)),
                           (CatalogIO.infoURL(d.uuid, in: old), CatalogIO.infoURL(d.uuid, in: new))] where fm.fileExists(atPath: a.path) {
                try? fm.removeItem(at: b)
                try? fm.copyItem(at: a, to: b)
            }
        }
        lists = [:]
        reload()
    }

    /// Cached list for a drive (loaded off the main thread).
    func list(for d: DriveInfo) async -> (raw: Data, lower: Data)? {
        if let have = lists[d.uuid], have.at == d.indexedAt { return (have.raw, have.lower) }
        let uuid = d.uuid
        guard let l = await Task.detached(operation: { CatalogIO.loadList(uuid) }).value else { return nil }
        lists[d.uuid] = (d.indexedAt, l.raw, l.lower)
        return l
    }

    func browse(_ uuid: String, _ path: String) {
        browseTask?.cancel()
        browsing = (uuid, path)
        folderView = nil
        guard let d = drives.first(where: { $0.uuid == uuid }) else { return }
        browseTask = Task {
            guard let l = await list(for: d), !Task.isCancelled else { return }
            let raw = l.raw
            let v = await Task.detached { CatalogIO.children(of: path, uuid: uuid, raw: raw) }.value
            if Task.isCancelled { return }
            folderView = v
        }
    }

    func closeBrowser() { browseTask?.cancel(); browsing = nil; folderView = nil }

    func search() {
        searchTask?.cancel()
        let q = query.trimmingCharacters(in: .whitespaces)
        guard q.count >= 2 else { hits = [:]; searching = false; return }
        searching = true
        let drives = visible
        searchTask = Task {
            var cached = self.lists
            try? await Task.sleep(nanoseconds: 250_000_000)  // wait for typing to pause
            if Task.isCancelled { return }
            var found: [String: [CatalogHit]] = [:]
            for d in drives {
                if Task.isCancelled { return }
                let have = cached[d.uuid]
                let list: (raw: Data, lower: Data)?
                if let have, have.at == d.indexedAt { list = (have.raw, have.lower) }
                else {
                    list = await Task.detached { CatalogIO.loadList(d.uuid) }.value
                    if let list { cached[d.uuid] = (d.indexedAt, list.raw, list.lower) }
                }
                guard let list else { continue }
                let uuid = d.uuid
                let h = await Task.detached { CatalogIO.search(q, uuid: uuid, list: list, limit: 200) }.value
                if !h.isEmpty { found[d.uuid] = h }
            }
            if Task.isCancelled { return }
            self.lists = cached
            self.hits = found
            self.searching = false
        }
    }

    /// The folder on the drive (if plugged in) for a drive-relative path.
    func liveURL(_ uuid: String, _ path: String) -> URL? {
        guard let v = CatalogIO.mounted(uuid) else { return nil }
        return v.appendingPathComponent(path)
    }

    /// Contact sheet for a hit inside a Day Offload card folder: on the drive if it's
    /// plugged in, else the copy saved to the contact-sheet folder (if any).
    func sheet(for h: CatalogHit, sheetFolder: URL?) -> URL? {
        guard let d = drives.first(where: { $0.uuid == h.uuid }),
              let dir = d.sheets.first(where: { h.path == $0 || h.path.hasPrefix($0 + "/") }) else { return nil }
        if let v = CatalogIO.mounted(h.uuid) {
            let u = v.appendingPathComponent(dir).appendingPathComponent("_contact_sheet.html")
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        guard let f = sheetFolder else { return nil }
        let card = (dir as NSString).lastPathComponent
        let parent = ((dir as NSString).deletingLastPathComponent as NSString).lastPathComponent
        let isDay = parent.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
        let u = f.appendingPathComponent(Thumbs.safeName(isDay ? "\(parent) \(card)" : "\(card) (whole)") + ".html")
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }
}

// MARK: - Views

func sizeText(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

func whenText(_ d: Date) -> String {
    let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short
    if Calendar.current.isDateInToday(d) { f.dateStyle = .none; return "today \(f.string(from: d))" }
    return f.string(from: d)
}

struct DrivesView: View {
    @ObservedObject var m: Model
    @ObservedObject var c = DriveCatalog.shared

    /// Two columns: drives, search and settings on the left; on the right, whatever was picked
    /// (a drive's folders, a folder's contents, or search results), each with its own scroll.
    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) { sidebar }
                    .padding(.bottom, 20)
            }
            .scrollIndicators(.automatic)
            .frame(width: 360)

            ScrollViewReader { scroller in
                ScrollView {
                    Color.clear.frame(height: 0).id("top")
                    VStack(alignment: .leading, spacing: 14) { detail }
                        .padding(.bottom, 20)
                }
                .scrollIndicators(.automatic)
                .onReceive(c.$browsing.map { $0.map { $0.uuid + "/" + $0.path } }.removeDuplicates()) { _ in
                    scroller.scrollTo("top", anchor: .top)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .task { c.reload(then: { c.checkUnlisted() }) }
    }

    /// Right column.
    @ViewBuilder var detail: some View {
        if let b = c.browsing, let d = c.drives.first(where: { $0.uuid == b.uuid }) {
            browser(d, b.path)
        } else if !c.query.trimmingCharacters(in: .whitespaces).isEmpty {
            if c.searching {
                ProgressView().controlSize(.small).padding()
            } else if c.hits.isEmpty {
                Text(c.query.count < 2 ? "Type at least 2 letters." : "“\(c.query)” isn't on any listed drive.")
                    .font(.callout).foregroundStyle(.secondary).padding()
            } else {
                Text("Results for “\(c.query)”").font(.title3.bold()).padding(.horizontal, 4)
                ForEach(c.visible.filter { c.hits[$0.uuid] != nil }) { d in
                    results(d, c.hits[d.uuid] ?? [])
                }
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "externaldrive.fill").font(.system(size: 40)).foregroundStyle(.tertiary)
                Text("Pick a drive on the left to look inside it,\nor search every drive at once.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity).padding(.top, 120)
        }
    }

    /// Left column.
    @ViewBuilder var sidebar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search every drive…", text: $c.query)
                .textFieldStyle(.plain).font(.title3)
                .onChange(of: c.query) { _, _ in c.closeBrowser(); c.search() }
            if c.searching { ProgressView().controlSize(.small) }
            if !c.query.isEmpty {
                Button { c.query = ""; c.search() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .glassPanel(tint: nil, cornerRadius: 16)

        if let i = c.indexing {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Listing “\(i.name)” · \(i.files.formatted()) files").font(.caption)
                Spacer()
                Button("Stop") { c.cancelIndexing() }.glassButton().controlSize(.small)
            }
            .padding(10)
            .glassPanel(tint: .accentColor.opacity(0.15), cornerRadius: 14)
        }
        if let e = c.lastError { Text(e).font(.caption).foregroundStyle(.red) }

        VStack(alignment: .leading, spacing: 4) {
            Text("Drives (\(c.visible.count))").font(.caption.bold()).foregroundStyle(.secondary).padding(.horizontal, 6)
            if c.visible.isEmpty {
                Text("Plug in a backup drive and it is listed here automatically — every folder and file, so you can find things after it's unplugged.")
                    .font(.caption).foregroundStyle(.secondary).padding(6)
            }
            ForEach(c.visible) { d in driveRow(d) }
            let unlisted: [URL] = c.skipped.filter { $0.value.text != nil }.map { $0.key }.sorted { $0.path < $1.path }
            if !unlisted.isEmpty {
                Text("Connected but not listed").font(.caption.bold()).foregroundStyle(.secondary).padding(.top, 8).padding(.horizontal, 6)
                ForEach(unlisted, id: \.self) { v in unlistedRow(v, c.skipped[v] ?? .system) }
            }
            HStack {
                Spacer()
                Button { c.checkUnlisted() } label: { Label("Check connected drives", systemImage: "arrow.clockwise") }
                    .buttonStyle(.link).font(.caption)
            }
            .padding(.top, 4)
        }
        .padding(10)
        .glassPanel(tint: nil, cornerRadius: 18)

        Card(title: "Catalog settings", symbol: "gearshape", summary: c.folder.lastPathComponent) {
            Toggle("List backup drives automatically when plugged in", isOn: $c.auto).toggleStyle(.switch)
            Text("Only reads the drive — nothing is written to it. Camera cards and disk images are skipped. Drives you offload to are updated after each offload.")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Image(systemName: c.folder == CatalogIO.defaultFolder ? "internaldrive" : "icloud").foregroundStyle(.secondary)
                Text(c.folder == CatalogIO.defaultFolder ? "On this Mac only" : "“\(c.folder.lastPathComponent)”")
                    .lineLimit(1).truncationMode(.middle).help(c.folder.path)
                Spacer()
                Button(c.folder == CatalogIO.defaultFolder ? "Share via a synced folder…" : "Change…") {
                    if let u = m.pickFolder("Choose a folder in iCloud Drive or Dropbox — every Mac that uses it shares the same drive catalog") {
                        c.setFolder(u)
                    }
                }
                .glassButton().controlSize(.small)
            }
            .font(.caption)
            CatalogWebRow()
            if !c.ignoredDrives.isEmpty {
                Fold("Not listed (\(c.ignoredDrives.count))", symbol: "eye.slash", key: "catalog.ignored", openByDefault: false) {
                    ForEach(c.ignoredDrives) { d in
                        HStack {
                            Text(d.name).font(.caption)
                            Spacer()
                            Button("List again") { c.unignore(d) }.buttonStyle(.link).font(.caption)
                        }
                    }
                }
            }
        }
    }

    func unlistedRow(_ v: URL, _ why: CatalogIO.SkipReason) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "externaldrive.badge.questionmark").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(v.lastPathComponent).bold()
                Text(why.text ?? "").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if why.canForce {
                Button("List it") { c.enqueue(v, force: true) }.glassButton().controlSize(.small)
                    .help("List this drive now and every time it's plugged in. Nothing is written to it.")
            } else {
                Button("Try again") { c.enqueue(v) }.glassButton().controlSize(.small)
            }
        }
        .padding(.vertical, 6).padding(.horizontal, 10)
        .background(.primary.opacity(0.05), in: .rect(cornerRadius: 12))
    }

    /// A drive in the left column: click it to see its folders on the right.
    func driveRow(_ d: DriveInfo) -> some View {
        let online = c.connected.contains(d.uuid)
        let selected = c.browsing?.uuid == d.uuid
        return Button { c.browse(d.uuid, "") } label: {
            HStack(spacing: 10) {
                Image(systemName: online ? "externaldrive.fill.badge.checkmark" : "externaldrive")
                    .foregroundStyle(online ? Color.green : Color.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(d.name).bold().lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(online ? "connected" : whenText(d.indexedAt))
                            .font(.caption2).foregroundStyle(online ? .green : .secondary)
                    }
                    if d.capacity > 0 {
                        ProgressView(value: Double(max(d.capacity - d.free, 0)), total: Double(d.capacity))
                            .controlSize(.mini)
                    }
                    Text("\(sizeText(d.capacity - d.free)) used of \(sizeText(d.capacity)) · \(d.files.formatted()) files")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 7).padding(.horizontal, 8)
            .background(selected ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.04), in: .rect(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if online {
                Button("Open in Finder") { if let v = CatalogIO.mounted(d.uuid) { NSWorkspace.shared.open(v) } }
                Button("List again") { c.rescan(d) }.disabled(c.indexing != nil)
            }
            Button("Don't list this drive") { c.ignore(d) }
        }
        .help("Listed \(whenText(d.indexedAt))\(d.indexedOn.isEmpty ? "" : " on \(d.indexedOn)") · right-click for more")
    }

    /// Folder-by-folder view of a drive, from its list — works with the drive unplugged.
    func browser(_ d: DriveInfo, _ path: String) -> some View {
        let online = c.connected.contains(d.uuid)
        let comps = path.split(separator: "/").map(String.init)
        let parent = comps.dropLast().joined(separator: "/")
        let v = c.folderView
        let folderCount: Int = v?.folders.count ?? 0
        let fileRows: Int = v?.files.count ?? 0
        let nFolders: Int = folderCount + (v?.moreFolders ?? 0)
        let nFiles: Int = fileRows + (v?.moreFiles ?? 0)
        var bytes: Int64 = 0
        for h in v?.folders ?? [] { bytes += h.bytes }
        for h in v?.files ?? [] { bytes += h.bytes }
        return VStack(alignment: .leading, spacing: 12) {
            // Navigation bar: back to where you were, and up one folder.
            HStack(spacing: 8) {
                if !c.query.trimmingCharacters(in: .whitespaces).isEmpty {
                    Button { c.closeBrowser() } label: { Label("Search results", systemImage: "chevron.left") }
                        .glassButton()
                }
                if !comps.isEmpty {
                    Button { c.browse(d.uuid, parent) } label: { Label("Up", systemImage: "arrow.up") }
                        .glassButton().help("Up to \(comps.count > 1 ? comps[comps.count - 2] : d.name)")
                }
                Spacer()
                if online, let u = c.liveURL(d.uuid, path) {
                    Button { NSWorkspace.shared.open(u) } label: { Label("Open in Finder", systemImage: "folder") }
                        .glassButton()
                }
                Menu {
                    if online { Button("List this drive again") { c.rescan(d) }.disabled(c.indexing != nil) }
                    Button("Don't list this drive") { c.ignore(d); c.closeBrowser() }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).fixedSize()
            }
            Text("Listed \(whenText(d.indexedAt))\(d.indexedOn.isEmpty ? "" : " on \(d.indexedOn)")")
                .font(.caption2).foregroundStyle(.tertiary)

            // Where you are: the folder you clicked, big, with the drive and path under it.
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Image(systemName: comps.isEmpty ? "externaldrive.fill" : "folder.fill")
                        .font(.system(size: 30)).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(comps.last ?? d.name).font(.title2.bold()).lineLimit(2).textSelection(.enabled)
                        HStack(spacing: 6) {
                            Image(systemName: online ? "externaldrive.fill.badge.checkmark" : "externaldrive")
                                .foregroundStyle(online ? Color.green : Color.secondary)
                            Text(d.name).bold()
                            Text(online ? "connected" : "not connected · as listed \(whenText(d.indexedAt))")
                                .foregroundStyle(online ? .green : .secondary)
                        }
                        .font(.caption)
                    }
                }
                // Path: every level is clickable.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        Button(d.name) { c.browse(d.uuid, "") }.buttonStyle(.link)
                        ForEach(Array(comps.enumerated()), id: \.offset) { i, name in
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                            if i == comps.count - 1 {
                                Text(name).bold().lineLimit(1)
                            } else {
                                Button(name) { c.browse(d.uuid, comps[0...i].joined(separator: "/")) }.buttonStyle(.link)
                            }
                        }
                    }
                    .font(.caption)
                }
                if v != nil {
                    Text("Inside: \(nFolders) folder\(nFolders == 1 ? "" : "s") · \(fileCount(nFiles)) · \(sizeText(bytes))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassPanel(tint: .accentColor.opacity(0.18), cornerRadius: 20)

            // Contents, as one list.
            VStack(alignment: .leading, spacing: 0) {
                if let v {
                    if v.folders.isEmpty && v.files.isEmpty {
                        Text("Nothing listed in this folder.").font(.callout).foregroundStyle(.secondary).padding(12)
                    }
                    ForEach(v.folders.indices, id: \.self) { i in
                        let h = v.folders[i]
                        Button { c.browse(d.uuid, h.path) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "folder.fill").foregroundStyle(.tint)
                                Text(h.name).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text("\(fileCount(h.files)) · \(sizeText(h.bytes))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 8).padding(.horizontal, 12)
                            .background(i % 2 == 0 ? Color.primary.opacity(0.04) : Color.clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if v.moreFolders > 0 {
                        Text("+ \(v.moreFolders) more folders — search to find one.").font(.caption2).foregroundStyle(.tertiary).padding(12)
                    }
                    if !v.folders.isEmpty && !v.files.isEmpty { Divider().padding(.vertical, 4) }
                    ForEach(v.files.indices, id: \.self) { i in
                        let h = v.files[i]
                        HStack(spacing: 10) {
                            Image(systemName: "doc").foregroundStyle(.secondary)
                            Text(h.name).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            Spacer()
                            if let t = h.mtime {
                                Text(t.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.tertiary)
                            }
                            Text(sizeText(h.bytes)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            if let s = c.sheet(for: h, sheetFolder: m.sheetFolder) {
                                Button { NSWorkspace.shared.open(s) } label: { Image(systemName: "photo.on.rectangle") }
                                    .glassButton().controlSize(.small).help("Contact sheet")
                            }
                            if online, let u = c.liveURL(h.uuid, h.path) {
                                Button { revealInFinder(u.path) } label: { Image(systemName: "magnifyingglass") }
                                    .glassButton().controlSize(.small).help("Show in Finder")
                            }
                        }
                        .padding(.vertical, 6).padding(.horizontal, 12)
                        .background(i % 2 == 0 ? Color.primary.opacity(0.04) : Color.clear)
                    }
                    if v.moreFiles > 0 {
                        Text("+ \(v.moreFiles) more files — search to find one.").font(.caption2).foregroundStyle(.tertiary).padding(12)
                    }
                } else {
                    ProgressView().controlSize(.small).padding(12)
                }
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassPanel(tint: nil, cornerRadius: 18)
        }
    }

    func results(_ d: DriveInfo, _ hs: [CatalogHit]) -> some View {
        let online = c.connected.contains(d.uuid)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: online ? "externaldrive.fill.badge.checkmark" : "externaldrive")
                    .foregroundStyle(online ? Color.green : Color.secondary)
                Text(d.name).font(.headline)
                Text(online ? "connected" : "not connected · listed \(whenText(d.indexedAt))")
                    .font(.caption).foregroundStyle(online ? .green : .secondary)
                Spacer()
                Text(hs.count >= 200 ? "200+ matches" : "\(hs.count) match\(hs.count == 1 ? "" : "es")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(hs.prefix(50)) { h in
                HStack(spacing: 8) {
                    Image(systemName: h.isFolder ? "folder.fill" : "doc").foregroundStyle(.secondary)
                    Button { c.browse(h.uuid, h.isFolder ? h.path : h.parent) } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(h.name).lineLimit(1).truncationMode(.middle)
                            Text(h.parent.isEmpty ? "/" : h.parent).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.head).help(h.path)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(h.isFolder ? "Open this folder" : "Open the folder it's in")
                    Spacer()
                    Text(h.isFolder ? "\(fileCount(h.files)) · \(sizeText(h.bytes))" : sizeText(h.bytes))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    if let s = c.sheet(for: h, sheetFolder: m.sheetFolder) {
                        Button { NSWorkspace.shared.open(s) } label: { Image(systemName: "photo.on.rectangle") }
                            .glassButton().controlSize(.small).help("Contact sheet")
                    }
                    if online, let u = c.liveURL(h.uuid, h.path) {
                        Button { revealInFinder(u.path) } label: { Image(systemName: "magnifyingglass") }
                            .glassButton().controlSize(.small).help("Show in Finder")
                    }
                }
            }
            if hs.count > 50 {
                Text("+ \(hs.count - 50) more — type more of the name to narrow it down.").font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPanel(tint: nil, cornerRadius: 18)
    }
}
