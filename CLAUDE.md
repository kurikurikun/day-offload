# Day Offload — development notes

Mac app: offload only chosen shoot days from a camera card (never the whole card, never writing to it), verified to several drives; and compare shoot copies with a whole-card Stow backup made at the office. Owner: Chris (kurikurikun / move-ment). Built with Claude Code, Oct 2026.

## Build & run

- `./build.sh` — dev build for this Mac, ad-hoc signed, installed to /Applications.
- `./make-app.sh` — universal release: runs `Tests/run.sh`, builds arm64 + x86_64, signs with Developer ID, notarizes (keychain profile `peripheralspeed-notary`, override `NOTARY_PROFILE`), staples, gates on `spctl`, writes `build/DayOffload-<v>.zip` and `build/DayOffload.zip`. Stages in /tmp (iCloud re-stamps xattrs). Dev zip: `ALLOW_ADHOC=1`.
- `./Tests/run.sh` — XXH3-128 vs reference vectors (`Tests/xxh3_vectors.txt`, from python-xxhash 4.0.1 on a fixed LCG byte stream).
- `./Icon/make.sh` — regenerates `Icon/AppIcon.icns` + `docs/icon.png`.
- Hidden flags: `--engine <scan|copy|compare> …` (the engine, see below), `--mount-check` (launchd helper), `--demo [sheet|compare]` (made-up data for screenshots — run a copy with another bundle id so real settings are untouched), `--card <folder>` (start with that card chosen — for testing, since the system folder picker can't be driven in the background).

## Release

On the Mac with the Developer ID cert (Chris's M1 Mac mini), one command:
`./release.sh 1.1 "what changed"` — pulls, sets `AppInfo.version`, commits, runs `make-app.sh` (notarize + Gatekeeper gate), tags `vX.Y`, and publishes a GitHub Release with BOTH `DayOffload-X.Y.zip` and `DayOffload.zip` (move-ment.co/day-offload downloads `releases/latest/download/DayOffload.zip`). Needs the GitHub CLI once: `brew install gh && gh auth login`. v1.0 was published by AirDropping the zip to another Mac because gh wasn't installed yet.

## Architecture (Sources/)

- `DayOffload.swift` — SwiftUI app (Model + views). Runs the engine as a child process of the same binary (`--engine …`) and reads JSON-line events (`scan`, `plan`, `progress`, `done`, `compare_plan`, `compare_done`, `error`), so the UI never blocks and Cancel = terminate.
- `Engine.swift` — scan / copy / compare. Ported 1:1 from the original Python engine (kept out of the repo); outputs and the manifest/cache file formats are identical, and both engines were diffed against each other.
- `Update.swift` — checks GitHub `releases/latest` on launch + daily; "update now" downloads `DayOffload.zip`, installs only if signed by team PNDN4CQY5T (SecRequirement), swaps via a detached shell after quit, relaunches. Disabled while a copy runs. Test hook: `--install-update` (run on a copy with a lower version, never on /Applications).
- `Thumbs.swift` — after each copy (and `--engine thumbnails --root <folder>` for old ones): one JPEG per clip (name stem) in `_thumbnails/`, plus `_contact_sheet.html`. Quick Look first, AVAssetImageGenerator fallback; BRAW/R3D/CRM use their `Proxy/` file. Made from the first destination, then ditto'd to the others. Times = file mtime (copies keep the camera's mtime; their birthtime is the copy time). `--no-thumbnails` turns it off. Compare and manifests ignore `_thumbnails/` and the sheet.
- Whole card (`--whole-card`): every file into `<dest>/<card>/` (no date folder) — the office backup that replaces Stow. Compare reads office `_offload_manifest.csv` records exactly like Stow's `checksums.csv`.
- Save to a folder (for everyone): Model `sheetFolder` (UserDefaults `sheetFolder`); after each offload `saveSheetCopies` writes `Thumbs.selfContained(html)` (thumbnails inlined as base64) as "<yyyy-mm-dd> <card>.html" or "<card> (whole).html". The Crew Book upload is behind the "Have an upload key?" link — most users won't have one.
- `MXF.swift` — AVFoundation can't open MXF, but VideoToolbox decodes the H.264 inside. Walks KLV packets, skips to frame min(10 s, dur/2)×editRate, takes the next keyframe (IDR or first slice I), decodes it alone. Duration/size from header metadata (tags 0x4B01 edit rate, 0x0202 duration, 0x3209/0x3208 display size). Used as a fallback in `Thumbs.frame` / `mediaInfo` for .mxf. HEVC MXF and JPEG2000 not handled (no picture, as before).
- `Uploads.swift` — optional upload of contact sheets to Chris's Crew Book (crew.move-ment.co, Contact sheets tab; share pages /c/<token>). Thumbs also writes `_contact_sheet.json`; after each offload the app queues it (UserDefaults `uploadQueue`), then: RPC `cs_add(p_key, p_sheet)` → id, PUT thumbnails to Supabase Storage `contactsheets/<id>/<file>.jpg`, RPC `cs_done`. Retries every 5 min. Upload key (UserDefaults `uploadKey`) = "cs1." + base64 {url, apikey (publishable), key}; only its sha256 is in Crew Book's `cs_secret`. Moving it to another Mac: "Copy upload key for another Mac" button → paste. Never put the key in the repo or in chat. Crew Book side: crew-book repo, migration 20261205000000_contact_sheets.sql.
- `Catalog.swift` — Drives tab: a catalog of what is on every backup drive, searchable while drives are unplugged. A drive is listed (read-only walk, hidden files / `_thumbnails/` / `.partial` skipped, bundles = one item) when it mounts, at launch if its list is >1 h old, after every offload to it, and by the launchd `--mount-check` helper when the app is closed. `CatalogIO.skipReason` decides: unreadable / no volume UUID never listed; drives already in the catalog always listed; otherwise skips network, disk images (DiskArbitration model "Disk Image"), internal disks, `cameraSigns` cards, and `looksLikeCard` (camera-type media near the top = maybe a card). Skipped connected drives show under "Connected but not listed" with the reason and a "List it" button (forces once; after that the drive is known). Storage per drive in the catalog folder (UserDefaults `catalogFolder`, default ~/Library/Application Support/Day Offload/Drive Catalog, meant to be a synced iCloud/Dropbox folder so every Mac shares it): `<volume UUID>.json` (name, sizes, top folders, contact-sheet folders, `ignored`) + `<UUID>.list.lzfse` (path\tsize\tmtime lines, Unicode NFC). One file pair per drive so two Macs never write the same file. Search = memmem over an ASCII-lowercased copy; a hit is the shortest leading path that contains all words, so project folders come back as one row with file count and size.
- `XXH3.swift` — streaming XXH3-128 (the hash Stow / ASC-MHL v2 use). ~8 GB/s.
- Card detection (`looksLikeCard`) runs off the main thread with a 3 s budget: a pending macOS removable-volume permission prompt blocks `open()` and used to freeze the window.
- launchd agent `co.move-ment.dayoffload.cardwatch` (StartOnMount) runs `--mount-check`, which opens the app only if a camera card is mounted and the app isn't running.

## Rules that matter (do not regress)

- The card is read-only. Never write, rename or delete on a source.
- A clip's day = earliest created/modified time over all files sharing its name stem; day starts at a configurable hour (default 04:00).
- Copy writes `.partial`, F_FULLFSYNC, keeps mtime, then renames; verify re-reads every destination with F_NOCACHE and compares xxh3 with the card read.
- Manifest `_offload_manifest.csv` columns: path,size,mtime,md5,xxh3_128,verified_at,source. Old manifests without xxh3 are upgraded in place.
- Compare matches shoot files to the office by (file name, size); Stow's `_verification/checksums.csv` gives the office hash; folders without Stow records are read. Shoot-only `Proxy/` folders are informational, not errors. Real gaps list every file by name.
- Backup drives are never treated as cards: any destination's volume is remembered (`notCardVolumes`), drives with `_offload_manifest.csv` / `_verification` near the top are skipped, and media must sit at the card's top levels.
- No `@State` (and no other SwiftUI macros): with only the Command Line Tools installed (e.g. the MacBook Neo) the SwiftUIMacros plugin is missing and the build fails. Store `State(initialValue:)` in a `let` and wrap it in a computed property with a nonmutating setter (see UploadRow, DrivesView).
- Each ad-hoc rebuild is a "new app" to macOS privacy (TCC): it asks again for removable-volume access. Notarized releases keep the grant across updates.
