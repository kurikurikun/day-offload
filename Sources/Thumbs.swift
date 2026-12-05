// Thumbnails and a contact sheet for an offloaded card folder.
//
// One thumbnail per clip (files sharing a name stem are one clip), made from
// the verified copy on the backup drive — never from the card. RAW video that
// macOS can't read (BRAW, R3D, CRM) uses its proxy when there is one; MXF is
// read by MXF.swift. The
// contact sheet is a plain HTML page next to the footage, so it opens anywhere.

import Foundation
import AVFoundation
import QuickLookThumbnailing
import AppKit

enum Thumbs {
    static let folder = "_thumbnails"
    static let sheetName = "_contact_sheet.html"
    /// The same sheet as data, for uploading to Crew Book.
    static let dataName = "_contact_sheet.json"

    static let videoExt: Set<String> = ["mp4", "mov", "mxf", "m4v", "mts", "m2ts", "insv", "avi", "360", "braw", "r3d", "crm"]
    static let rawVideoExt: Set<String> = ["braw", "r3d", "crm"]
    static let stillExt: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "arw", "cr2", "cr3", "nef", "raf", "dng", "rw2", "tif", "tiff"]
    static let audioExt: Set<String> = ["wav", "mp3", "m4a", "aif", "aiff", "bwf"]

    enum Kind: String { case video, still, audio }

    struct Clip {
        let stem: String
        let rel: String          // the clip's main file, relative to the card folder
        let kind: Kind
        let size: Int64          // all files of the clip together
        let time: Double         // earliest file time
        var thumbSource: String  // the file the thumbnail is made from
        var thumb: String?       // relative path of the JPEG, if one was made
        var duration: Double?
        var pixels: String?
    }

    /// Make thumbnails and the contact sheet for one card folder. Returns the
    /// contact sheet's path, or nil if the folder holds no clips.
    @discardableResult
    static func makeSheet(root: String, card: String, subtitle: String, progress: Engine.Progress? = nil) -> String? {
        let clips = collect(root)
        guard !clips.isEmpty else { return nil }
        let thumbDir = Engine.join(root, folder)
        try? FileManager.default.createDirectory(atPath: thumbDir, withIntermediateDirectories: true)

        var done: [Clip] = []
        for var c in clips {
            // Sound files are counted in the header but get no tile.
            guard c.kind != .audio else { done.append(c); continue }
            let src = Engine.join(root, c.thumbSource)
            let out = Engine.join(thumbDir, safeName(c.stem) + ".jpg")
            if c.kind != .audio {
                if FileManager.default.fileExists(atPath: out) || makeThumb(src, out, video: c.kind == .video) {
                    c.thumb = folder + "/" + safeName(c.stem) + ".jpg"
                }
            }
            if c.kind == .video {
                let m = mediaInfo(src)
                c.duration = m.duration
                c.pixels = m.pixels
            }
            done.append(c)
            progress?.add(1, "thumbnails", c.stem)
        }

        let path = Engine.join(root, sheetName)
        try? html(card: card, subtitle: subtitle, clips: done).write(toFile: path, atomically: true, encoding: .utf8)
        writeData(root: root, card: card, subtitle: subtitle, clips: done)
        return path
    }

    /// Group the folder's files into clips.
    static func collect(_ root: String) -> [Clip] {
        var files: [(rel: String, ext: String, size: Int64, time: Double, inProxy: Bool)] = []
        Engine.walk(root, skipDir: { _, n in n == folder || n == "_verification" }) { p, n in
            guard !Engine.ignorableFile(n), n != Engine.manifestName, n != sheetName, n != dataName, !n.hasSuffix(".partial"),
                  let i = Engine.info(p) else { return }
            let rel = Engine.rel(p, root)
            let inProxy = rel.split(separator: "/").dropLast().contains { $0.lowercased() == "proxy" }
            // Modified time: copies keep the camera's, while their creation time is when we copied them.
            files.append((rel, (n as NSString).pathExtension.lowercased(), i.size, i.mtime, inProxy))
        }
        var byStem: [String: [(rel: String, ext: String, size: Int64, time: Double, inProxy: Bool)]] = [:]
        for f in files { byStem[Engine.stem((f.rel as NSString).lastPathComponent), default: []].append(f) }

        var clips: [Clip] = []
        for (stem, fs) in byStem {
            func pick(_ exts: Set<String>, proxy: Bool) -> String? {
                fs.filter { exts.contains($0.ext) && $0.inProxy == proxy }.map(\.rel).sorted().first
            }
            let kind: Kind, main: String
            if let v = pick(videoExt, proxy: false) { kind = .video; main = v }
            else if let s = pick(stillExt, proxy: false) { kind = .still; main = s }
            else if let a = pick(audioExt, proxy: false) { kind = .audio; main = a }
            else if let v = pick(videoExt, proxy: true) { kind = .video; main = v }
            else { continue }  // sidecars, metadata, thumbnails the camera made…
            var source = main
            if kind == .video, rawVideoExt.contains((main as NSString).pathExtension.lowercased()),
               let proxy = fs.filter({ $0.inProxy && videoExt.contains($0.ext) && !rawVideoExt.contains($0.ext) }).map(\.rel).first {
                source = proxy
            }
            clips.append(Clip(stem: stem, rel: main, kind: kind, size: fs.reduce(0) { $0 + $1.size },
                              time: fs.map(\.time).min() ?? 0, thumbSource: source))
        }
        return clips.sorted { ($0.time, $0.rel) < ($1.time, $1.rel) }
    }

    static func safeName(_ s: String) -> String {
        String(s.map { "/:\\".contains($0) ? "_" : $0 })
    }

    // MARK: - Thumbnail

    static func makeThumb(_ src: String, _ out: String, video: Bool) -> Bool {
        // Video: a frame 10 s in (the start is often black or a slate); Quick Look as a backup.
        if let img = (video ? frame(src) : nil) ?? quickLook(src) {
            return writeJPEG(img, out)
        }
        return false
    }

    /// Quick Look knows most formats (and BRAW too, when Blackmagic's plug-in is installed).
    static func quickLook(_ src: String) -> CGImage? {
        let req = QLThumbnailGenerator.Request(fileAt: URL(fileURLWithPath: src), size: CGSize(width: 480, height: 270),
                                               scale: 1, representationTypes: .thumbnail)
        let sem = DispatchSemaphore(value: 0)
        var image: CGImage?
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
            image = rep?.cgImage
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 20)
        return image
    }

    /// A frame 10 seconds in, or the middle of a clip shorter than 20 seconds.
    static func frame(_ src: String) -> CGImage? {
        let asset = AVURLAsset(url: URL(fileURLWithPath: src))
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 480, height: 270)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        let dur = mediaInfo(src).duration ?? 0
        let t = CMTime(seconds: min(10, dur / 2), preferredTimescale: 600)
        let sem = DispatchSemaphore(value: 0)
        var image: CGImage?
        gen.generateCGImageAsynchronously(for: t) { img, _, _ in image = img; sem.signal() }
        _ = sem.wait(timeout: .now() + 20)
        // MXF (Canon XF-AVC, Sony XAVC…): macOS decodes the video but can't open the wrapper.
        if image == nil, (src as NSString).pathExtension.lowercased() == "mxf" {
            image = MXF.frame(src, at: min(10, dur / 2))
        }
        return image
    }

    static func writeJPEG(_ img: CGImage, _ out: String) -> Bool {
        guard let data = NSBitmapImageRep(cgImage: img).representation(using: .jpeg, properties: [.compressionFactor: 0.8])
        else { return false }
        return (try? data.write(to: URL(fileURLWithPath: out))) != nil
    }

    static func mediaInfo(_ src: String) -> (duration: Double?, pixels: String?) {
        let asset = AVURLAsset(url: URL(fileURLWithPath: src))
        let sem = DispatchSemaphore(value: 0)
        var duration: Double?, pixels: String?
        Task {
            if let d = try? await asset.load(.duration), d.isNumeric, d.seconds > 0 { duration = d.seconds }
            if let track = try? await asset.loadTracks(withMediaType: .video).first,
               let size = try? await track.load(.naturalSize), size.width > 0 {
                pixels = "\(Int(size.width))×\(Int(size.height))"
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 15)
        if duration == nil, (src as NSString).pathExtension.lowercased() == "mxf" {
            let m = MXF.info(src)
            return (m.duration, pixels ?? m.pixels)
        }
        return (duration, pixels)
    }

    /// The contact sheet as one file: thumbnails built in as data, so it opens anywhere on its own.
    static func selfContained(_ htmlPath: String) -> String? {
        guard var page = try? String(contentsOfFile: htmlPath, encoding: .utf8) else { return nil }
        let dir = (htmlPath as NSString).deletingLastPathComponent
        let pattern = try! NSRegularExpression(pattern: #"src="(_thumbnails/[^"]+)""#)
        for m in pattern.matches(in: page, range: NSRange(page.startIndex..., in: page)).reversed() {
            guard let r = Range(m.range(at: 1), in: page) else { continue }
            let rel = String(page[r]).replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&quot;", with: "\"")
            guard let jpg = FileManager.default.contents(atPath: dir + "/" + rel) else { continue }
            page.replaceSubrange(r, with: "data:image/jpeg;base64," + jpg.base64EncodedString())
        }
        return page.replacingOccurrences(of: "Thumbnails come from the verified copies in this folder.",
                                         with: "Thumbnails come from the verified copies of the footage.")
    }

    // MARK: - Data (for Crew Book)

    /// The folder a clip came from, as the contact sheet groups it (Proxy/ counts as its parent).
    static func folderOf(_ c: Clip) -> String {
        var d = (c.rel as NSString).deletingLastPathComponent
        if (d as NSString).lastPathComponent.lowercased() == "proxy" { d = (d as NSString).deletingLastPathComponent }
        return d
    }

    static func writeData(root: String, card: String, subtitle: String, clips: [Clip]) {
        let iso = ISO8601DateFormatter()
        let day = DateFormatter(); day.dateFormat = "yyyy-MM-dd"; day.locale = Locale(identifier: "en_US_POSIX")
        let shown = clips.filter { $0.kind != .audio }
        let times = clips.map(\.time).filter { $0 > 0 }
        let sheet: [String: Any] = [
            "dest": root, "card": card, "title": subtitle,
            "kind": subtitle.hasPrefix("Whole") ? "whole" : "day",
            "machine": Host.current().localizedName ?? "",
            "shot_from": times.min().map { day.string(from: Date(timeIntervalSince1970: $0)) } ?? "",
            "shot_to": times.max().map { day.string(from: Date(timeIntervalSince1970: $0)) } ?? "",
            "clip_count": shown.count,
            "video_count": clips.filter { $0.kind == .video }.count,
            "still_count": clips.filter { $0.kind == .still }.count,
            "audio_count": clips.filter { $0.kind == .audio }.count,
            "total_bytes": clips.reduce(Int64(0)) { $0 + $1.size },
            "runtime_sec": clips.compactMap { $0.kind == .video ? $0.duration : nil }.reduce(0, +),
            "clips": shown.map { c -> [String: Any] in
                var d: [String: Any] = ["folder": folderOf(c), "name": (c.rel as NSString).lastPathComponent, "rel": c.rel,
                                        "kind": c.kind.rawValue, "time": iso.string(from: Date(timeIntervalSince1970: c.time)),
                                        "size": c.size]
                d["duration"] = c.duration ?? NSNull()
                d["pixels"] = c.pixels ?? NSNull()
                d["thumb"] = c.thumb.map { ($0 as NSString).lastPathComponent } ?? NSNull()
                return d
            },
        ]
        if let data = try? JSONSerialization.data(withJSONObject: sheet, options: [.prettyPrinted, .withoutEscapingSlashes]) {
            try? data.write(to: URL(fileURLWithPath: Engine.join(root, dataName)))
        }
    }

    // MARK: - Contact sheet

    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func clock(_ s: Double) -> String {
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }

    static func size(_ b: Int64) -> String {
        b >= 1_000_000_000 ? String(format: "%.1f GB", Double(b) / 1e9)
            : b < 1_000_000 ? "< 1 MB" : String(format: "%.0f MB", Double(b) / 1e6)
    }

    static func html(card: String, subtitle: String, clips: [Clip]) -> String {
        let timeF = DateFormatter(); timeF.dateFormat = "MMM d, HH:mm"; timeF.locale = Locale(identifier: "en_US_POSIX")
        let madeF = DateFormatter(); madeF.dateFormat = "yyyy-MM-dd HH:mm"
        let total = clips.reduce(Int64(0)) { $0 + $1.size }
        let runtime = clips.compactMap { $0.kind == .video ? $0.duration : nil }.reduce(0, +)
        var counts: [String] = []
        let v = clips.filter { $0.kind == .video }.count, s = clips.filter { $0.kind == .still }.count, a = clips.filter { $0.kind == .audio }.count
        if v > 0 { counts.append("\(v) video\(v == 1 ? "" : "s")" + (runtime > 0 ? " (\(clock(runtime)))" : "")) }
        if s > 0 { counts.append("\(s) still\(s == 1 ? "" : "s")") }
        if a > 0 { counts.append("\(a) audio file\(a == 1 ? "" : "s") (not shown)") }

        // Group tiles by the folder each clip came from (a Proxy/ folder counts as its parent).
        func folderOf(_ c: Clip) -> String {
            var d = (c.rel as NSString).deletingLastPathComponent
            if (d as NSString).lastPathComponent.lowercased() == "proxy" { d = (d as NSString).deletingLastPathComponent }
            return d
        }
        let shown = clips.filter { $0.kind != .audio }
        let groups = Dictionary(grouping: shown, by: folderOf)
        let order = groups.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }

        func tile(_ c: Clip) -> String {
            let picture: String
            if let t = c.thumb {
                picture = "<img src=\"\(esc(t))\" loading=\"lazy\" alt=\"\">"
            } else {
                picture = "<div class=\"none\">no preview</div>"
            }
            var facts = [timeF.string(from: Date(timeIntervalSince1970: c.time))]
            if let d = c.duration { facts.append(clock(d)) }
            if let p = c.pixels { facts.append(p) }
            facts.append(size(c.size))
            let badge = c.duration.map { "<span class=\"dur\">\(clock($0))</span>" } ?? ""
            return """
            <figure><div class="pic">\(picture)\(badge)</div>
            <figcaption><b title="\(esc(c.rel))">\(esc((c.rel as NSString).lastPathComponent))</b><span>\(esc(facts.joined(separator: " · ")))</span></figcaption></figure>
            """
        }

        let sections = order.map { dir -> String in
            let cs = groups[dir]!.sorted { ($0.time, $0.rel) < ($1.time, $1.rel) }
            let bytes = cs.reduce(Int64(0)) { $0 + $1.size }
            let run = cs.compactMap { $0.kind == .video ? $0.duration : nil }.reduce(0, +)
            var facts = ["\(cs.count) clip\(cs.count == 1 ? "" : "s")"]
            if run > 0 { facts.append(clock(run)) }
            facts.append(size(bytes))
            let title = dir.isEmpty ? card : dir
            return """
            <section><h2><span class="folder">📁</span> \(esc(title)) <small>\(esc(facts.joined(separator: " · ")))</small></h2>
            <div class="grid">
            \(cs.map(tile).joined(separator: "\n"))
            </div></section>
            """
        }.joined(separator: "\n")

        return """
        <!DOCTYPE html>
        <html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(esc(card)) — \(esc(subtitle))</title>
        <style>
        :root { color-scheme: light dark; --bg:#f6f6f4; --fg:#1d1d1f; --mute:#6e6e73; --card:#fff; --line:#e3e3e0; }
        @media (prefers-color-scheme: dark) { :root { --bg:#161618; --fg:#f2f2f2; --mute:#9a9aa0; --card:#222225; --line:#333336; } }
        body { margin:0; padding:28px; background:var(--bg); color:var(--fg); font:14px/1.4 -apple-system, BlinkMacSystemFont, "Hiragino Sans", sans-serif; }
        header { margin-bottom:22px; }
        h1 { margin:0; font-size:26px; }
        header p { margin:4px 0 0; color:var(--mute); }
        section { margin-bottom:26px; }
        h2 { font-size:16px; margin:0 0 10px; padding-bottom:6px; border-bottom:1px solid var(--line); overflow-wrap:anywhere; }
        h2 small { font-weight:400; color:var(--mute); font-size:13px; margin-left:6px; }
        .folder { font-size:14px; }
        .grid { display:grid; grid-template-columns:repeat(auto-fill, minmax(220px, 1fr)); gap:14px; }
        figure { margin:0; background:var(--card); border:1px solid var(--line); border-radius:10px; overflow:hidden; }
        .pic { position:relative; aspect-ratio:16/9; background:#000; }
        .pic img { width:100%; height:100%; object-fit:contain; display:block; }
        .none { height:100%; display:grid; place-items:center; color:#888; font-size:22px; background:var(--line); }
        .dur { position:absolute; right:6px; bottom:6px; background:rgba(0,0,0,.65); color:#fff; font-size:12px; padding:1px 6px; border-radius:4px; }
        figcaption { padding:8px 10px 10px; display:grid; gap:2px; }
        figcaption b { font-weight:600; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }
        figcaption span { color:var(--mute); font-size:12px; }
        footer { margin-top:24px; color:var(--mute); font-size:12px; }
        </style></head><body>
        <header><h1>\(esc(card))</h1><p>\(esc(subtitle)) · \(esc(counts.joined(separator: ", "))) · \(size(total))</p></header>
        <main>
        \(sections)
        </main>
        <footer>Made by Day Offload on \(madeF.string(from: Date())). Thumbnails come from the verified copies in this folder.</footer>
        </body></html>
        """
    }
}
