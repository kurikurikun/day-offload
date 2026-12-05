// Uploads contact sheets (the _contact_sheet.json data + thumbnails, never footage) to Crew Book.
//
// Set up with one upload key (pasted once per Mac): "cs1." + base64 of {"url","apikey","key"} — the
// Supabase address, its public key, and the private upload key. The database only accepts sheets
// with the right key, and storage only takes thumbnails for a sheet that's still uploading.
// Sheets wait in a queue and go up whenever there's a connection.

import Foundation

@MainActor
final class SheetUploader: ObservableObject {
    static let shared = SheetUploader()

    @Published var waiting: [String] = UserDefaults.standard.stringArray(forKey: "uploadQueue") ?? [] {
        didSet { UserDefaults.standard.set(waiting, forKey: "uploadQueue") }
    }
    @Published var busy = false
    @Published var lastError: String?
    @Published var uploadedCount = 0
    @Published var enabled: Bool = UserDefaults.standard.bool(forKey: "uploadSheets") {
        didSet { UserDefaults.standard.set(enabled, forKey: "uploadSheets"); if enabled { run() } }
    }
    @Published var keyText: String = UserDefaults.standard.string(forKey: "uploadKey") ?? "" {
        didSet { UserDefaults.standard.set(keyText, forKey: "uploadKey") }
    }

    private var timer: Timer?

    struct Config: Decodable { let url: String; let apikey: String; let key: String }
    var config: Config? {
        let t = keyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("cs1."), let data = Data(base64Encoded: String(t.dropFirst(4))) else { return nil }
        return try? JSONDecoder().decode(Config.self, from: data)
    }
    var isSetUp: Bool { config != nil }

    func start() {
        guard timer == nil else { return }
        run()
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in Task { @MainActor in SheetUploader.shared.run() } }
    }

    /// Queue contact sheets after an offload (paths of _contact_sheet.html; the .json beside each is sent).
    func add(sheets: [String]) {
        guard enabled, isSetUp else { return }
        for html in sheets {
            let json = (html as NSString).deletingLastPathComponent + "/" + Thumbs.dataName
            if !waiting.contains(json) { waiting.append(json) }
        }
        run()
    }

    func run() {
        guard enabled, !busy, !waiting.isEmpty, let cfg = config else { return }
        busy = true
        let queue = waiting
        Task.detached(priority: .utility) {
            var done: [String] = [], gone: [String] = [], failure: String?
            for path in queue {
                // A drive that isn't plugged in: try again later. Gone from a plugged-in drive: drop it.
                if !FileManager.default.fileExists(atPath: path) {
                    let parts = path.split(separator: "/")
                    if parts.count > 1, parts[0] == "Volumes", !FileManager.default.fileExists(atPath: "/Volumes/\(parts[1])") { continue }
                    gone.append(path); continue
                }
                do { try await SheetUploader.upload(path, cfg); done.append(path) }
                catch { failure = "\(error)"; break }  // probably offline: keep the rest for later
            }
            let finished = done, missing = gone, err = failure
            await MainActor.run {
                let shared = SheetUploader.shared
                shared.waiting.removeAll { finished.contains($0) || missing.contains($0) }
                shared.uploadedCount += finished.count
                shared.lastError = err
                shared.busy = false
            }
        }
    }

    enum UploadError: Error, CustomStringConvertible {
        case server(String)
        var description: String { if case .server(let s) = self { return s }; return "" }
    }

    nonisolated static func upload(_ jsonPath: String, _ cfg: Config) async throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: jsonPath))
        guard let sheet = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw UploadError.server("Bad contact sheet data") }

        // 1. Register the sheet (or refresh it): returns its id.
        let idData = try await post("\(cfg.url)/rest/v1/rpc/cs_add", cfg, json: ["p_key": cfg.key, "p_sheet": sheet])
        guard let id = String(data: idData, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\" \n")),
              UUID(uuidString: id) != nil else { throw UploadError.server("Crew Book didn't accept the sheet") }

        // 2. Thumbnails straight into storage.
        let dir = (jsonPath as NSString).deletingLastPathComponent + "/" + Thumbs.folder
        let thumbs = ((sheet["clips"] as? [[String: Any]]) ?? []).compactMap { $0["thumb"] as? String }
        for name in thumbs {
            let file = dir + "/" + name
            guard let jpg = FileManager.default.contents(atPath: file) else { continue }
            let enc = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
            var req = URLRequest(url: URL(string: "\(cfg.url)/storage/v1/object/contactsheets/\(id)/\(enc)")!)
            req.httpMethod = "POST"
            req.setValue(cfg.apikey, forHTTPHeaderField: "apikey")
            req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
            req.setValue("true", forHTTPHeaderField: "x-upsert")
            let (body, resp) = try await URLSession.shared.upload(for: req, from: jpg)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                throw UploadError.server("Thumbnail \(name): \(String(data: body, encoding: .utf8)?.prefix(120) ?? "")")
            }
        }

        // 3. Done: the sheet shows as ready in Crew Book.
        _ = try await post("\(cfg.url)/rest/v1/rpc/cs_done", cfg, json: ["p_key": cfg.key, "p_id": id])
    }

    nonisolated static func post(_ url: String, _ cfg: Config, json: [String: Any]) async throws -> Data {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = "POST"
        req.setValue(cfg.apikey, forHTTPHeaderField: "apikey")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: json)
        let (body, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw UploadError.server(String(data: body, encoding: .utf8).map { String($0.prefix(160)) } ?? "Upload failed")
        }
        return body
    }
}
