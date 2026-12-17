// Sends the drive catalog to Crew Book (Drives tab), so it can be searched from anywhere.
//
// Uses the same upload key as contact sheets (SheetUploader.config). Crew Book is asked which
// drives it has and when each was listed (RPC drv_state); only drives listed more recently here
// are sent. Sending one drive: drv_begin → new generation number, drv_put a chunk of list lines
// at a time, drv_finish (the new list goes live), drv_trim until 0 (old list removed in batches).
// An ignored drive is removed from Crew Book (drv_trim with p_all). Nothing but the file list
// (path, size, date) and the drive summary is sent. Runs at launch, every 5 minutes and after
// each listing; offline is fine, it just tries again later.

import Foundation
import SwiftUI

@MainActor
final class CatalogSync: ObservableObject {
    static let shared = CatalogSync()

    @Published var enabled: Bool = UserDefaults.standard.object(forKey: "catalogUpload") as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: "catalogUpload"); if enabled { run() } }
    }
    @Published var busy = false
    /// What is being sent now, e.g. "Sending BU_1 (40%)".
    @Published var status: String?
    @Published var lastError: String?
    @Published var lastDone: Date?

    private var timer: Timer?
    private var again = false

    func start() {
        guard timer == nil else { return }
        run()
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in Task { @MainActor in CatalogSync.shared.run() } }
    }

    func run() {
        guard enabled, let cfg = SheetUploader.shared.config else { return }
        if busy { again = true; return }
        busy = true
        lastError = nil
        let folder = CatalogIO.folder
        Task.detached(priority: .utility) {
            var err: String?
            do { try await CatalogSync.sync(folder: folder, cfg) } catch { err = "\(error)" }
            let failure = err
            await MainActor.run {
                let s = CatalogSync.shared
                s.busy = false
                s.status = nil
                s.lastError = failure
                if failure == nil { s.lastDone = Date() }
                if s.again { s.again = false; s.run() }
            }
        }
    }

    nonisolated static func say(_ s: String?) {
        Task { @MainActor in CatalogSync.shared.status = s }
    }

    nonisolated static func sync(folder: URL, _ cfg: SheetUploader.Config) async throws {
        let stateData = try await SheetUploader.post("\(cfg.url)/rest/v1/rpc/drv_state", cfg, json: ["p_key": cfg.key])
        var there: [String: Date] = [:]
        if let rows = try JSONSerialization.jsonObject(with: stateData) as? [[String: Any]] {
            for r in rows {
                if let u = r["uuid"] as? String, let t = r["indexed_at"] as? String, let d = parseDate(t) { there[u] = d }
            }
        }
        for d in CatalogIO.loadAll(in: folder).sorted(by: { $0.indexedAt > $1.indexedAt }) {
            if d.ignored == true {
                if there[d.uuid] != nil { try await trim(d.uuid, all: true, cfg) }
                continue
            }
            // Crew Book stores whole seconds: a second of slack.
            if let t = there[d.uuid], t >= d.indexedAt.addingTimeInterval(-1) { continue }
            try await send(d, folder: folder, cfg)
        }
    }

    nonisolated static func send(_ d: DriveInfo, folder: URL, _ cfg: SheetUploader.Config) async throws {
        guard let packed = try? Data(contentsOf: CatalogIO.listURL(d.uuid, in: folder)),
              let raw = try? (packed as NSData).decompressed(using: .lzfse) as Data else { return }  // list not synced here yet
        say("Sending \(d.name)…")
        let genData = try await SheetUploader.post("\(cfg.url)/rest/v1/rpc/drv_begin", cfg, json: ["p_key": cfg.key, "p_uuid": d.uuid])
        guard let gen = Int(String(decoding: genData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw SheetUploader.UploadError.server("Crew Book didn't start the drive list")
        }
        // About 1 MB of lines per request (roughly 10,000 files), cut at line ends.
        let chunk = 1 << 20
        var start = 0
        while start < raw.count {
            var end = min(start + chunk, raw.count)
            if end < raw.count, let nl = raw[end...].firstIndex(of: 10) { end = nl + 1 } else { end = raw.count }
            let lines = String(decoding: raw[start..<end], as: UTF8.self)
            _ = try await SheetUploader.post("\(cfg.url)/rest/v1/rpc/drv_put", cfg,
                                             json: ["p_key": cfg.key, "p_uuid": d.uuid, "p_gen": gen, "p_lines": lines])
            start = end
            say("Sending \(d.name) (\(Int(Double(start) / Double(max(raw.count, 1)) * 100))%)")
        }
        var info = d
        info.ignored = nil
        let infoJSON = try JSONSerialization.jsonObject(with: CatalogIO.encoder.encode(info))
        _ = try await SheetUploader.post("\(cfg.url)/rest/v1/rpc/drv_finish", cfg, json: ["p_key": cfg.key, "p_info": infoJSON, "p_gen": gen])
        try await trim(d.uuid, all: false, cfg)
    }

    /// Remove old (or, with `all`, every) rows of a drive, 10,000 per call.
    nonisolated static func trim(_ uuid: String, all: Bool, _ cfg: SheetUploader.Config) async throws {
        for _ in 0..<10_000 {
            let n = try await SheetUploader.post("\(cfg.url)/rest/v1/rpc/drv_trim", cfg, json: ["p_key": cfg.key, "p_uuid": uuid, "p_all": all])
            if Int(String(decoding: n, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 == 0 { return }
        }
    }

    nonisolated static func parseDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}


/// In the Drives tab's Catalog settings: send the catalog to Crew Book, or paste the upload key first.
struct CatalogWebRow: View {
    @ObservedObject var sync = CatalogSync.shared
    @ObservedObject var up = SheetUploader.shared
    // Not @State: on Macs with only the Command Line Tools the @State macro plugin is missing.
    private let draftState = State(initialValue: "" as String)
    private var draft: String { get { draftState.wrappedValue } nonmutating set { draftState.wrappedValue = newValue } }

    var status: String {
        if let s = sync.status { return s }
        if sync.busy { return "Checking the drive catalog…" }
        if let e = sync.lastError { return "Couldn't send the drive catalog — will retry in 5 minutes. (\(e.prefix(120)))" }
        return sync.lastDone != nil ? "Drive catalog is up to date in Crew Book." : "Drive lists go up after each drive is listed."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            if up.isSetUp {
                HStack {
                    Toggle("Send drive catalog to Crew Book", isOn: $sync.enabled).toggleStyle(.switch)
                    Spacer()
                    Link("Open Crew Book", destination: URL(string: "https://crew.move-ment.co/#drives")!).font(.caption)
                }
                Text(sync.enabled ? status : "Search every drive from anywhere in Crew Book's Drives tab (only file names, sizes and dates are sent).")
                    .font(.caption).foregroundStyle(sync.lastError != nil && sync.enabled ? .orange : .secondary)
            } else {
                Text("Send drive catalog to Crew Book").font(.callout)
                Text("Paste the Crew Book upload key (from Day Offload on a Mac that uploads contact sheets: “Copy upload key for another Mac”).")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    SecureField("Upload key (starts with cs1.)", text: draftState.projectedValue).textFieldStyle(.roundedBorder)
                    Button("Save") {
                        up.keyText = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if up.isSetUp { draft = ""; sync.enabled = true; sync.run() }
                    }
                    .disabled(draft.isEmpty)
                }
                if !draft.isEmpty && !draft.hasPrefix("cs1.") {
                    Text("That doesn't look like an upload key (it starts with cs1.).").font(.caption2).foregroundStyle(.orange)
                }
            }
        }
    }
}
