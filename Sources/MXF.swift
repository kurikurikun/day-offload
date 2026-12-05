// Thumbnails for MXF clips (Canon XF-AVC, Sony XAVC, other H.264 in MXF), which AVFoundation can't open.
//
// macOS can decode the H.264 inside; it just can't read the MXF wrapper. So this walks the file's KLV
// packets (key, length, value), takes the picture frames out, finds a keyframe near the wanted time and
// decodes that one frame with VideoToolbox. Length and size come from the MXF header metadata.
// Read-only, and only reads the few packets it needs.

import Foundation
import CoreMedia
import VideoToolbox
import CoreImage

enum MXF {
    /// Length in seconds and "3840×2160", from the header metadata.
    static func info(_ path: String) -> (duration: Double?, pixels: String?) {
        guard let f = FileHandle(forReadingAtPath: path) else { return (nil, nil) }
        defer { try? f.close() }
        var editRate: Double?, frames: Int64 = 0, w = 0, h = 0, storedW = 0, storedH = 0
        var off: UInt64 = 0
        // Header metadata sits before the first frame: stop at the first essence packet.
        for _ in 0..<5000 {
            guard let k = klv(f, off) else { break }
            if isPicture(k.key) || isEssence(k.key) { break }
            if k.key[4] == 0x02, k.key[5] == 0x53, k.len < 1 << 20 {  // a metadata set in local-tag coding
                f.seek(toFileOffset: k.valueAt)
                let v = [UInt8](f.readData(ofLength: Int(k.len)))
                var i = 0
                while i + 4 <= v.count {
                    let tag = Int(v[i]) << 8 | Int(v[i + 1]), n = Int(v[i + 2]) << 8 | Int(v[i + 3])
                    let s = i + 4
                    guard s + n <= v.count else { break }
                    switch (tag, n) {
                    case (0x4B01, 8) where editRate == nil:  // a track's edit rate
                        let num = be(v, s, 4), den = be(v, s + 4, 4)
                        if den > 0, num > 0 { editRate = Double(num) / Double(den) }
                    case (0x0202, 8):  // a sequence's duration, in edit units
                        frames = max(frames, Int64(be(v, s, 8)))
                    case (0x3209, 4): w = Int(be(v, s, 4))      // display width
                    case (0x3208, 4): h = Int(be(v, s, 4))      // display height
                    case (0x3203, 4): storedW = Int(be(v, s, 4))
                    case (0x3202, 4): storedH = Int(be(v, s, 4))
                    default: break
                    }
                    i = s + n
                }
            }
            off = k.valueAt + k.len
        }
        if w == 0 { w = storedW }
        if h == 0 { h = storedH }
        let duration = editRate.flatMap { frames > 0 && frames < Int64(1) << 40 ? Double(frames) / $0 : nil }
        return (duration, w > 0 && h > 0 ? "\(w)×\(h)" : nil)
    }

    /// One picture near `seconds` in (the next keyframe from there), at most 480×270.
    static func frame(_ path: String, at seconds: Double) -> CGImage? {
        guard let f = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? f.close() }
        let rate = editRate(f) ?? 25
        let target = max(0, Int(seconds * rate))
        var off: UInt64 = 0, picture = 0
        for _ in 0..<2_000_000 {
            guard let k = klv(f, off) else { return nil }
            off = k.valueAt + k.len
            guard isPicture(k.key), k.len < 64 << 20 else { continue }
            defer { picture += 1 }
            guard picture >= target else { continue }  // skip ahead without reading
            if picture > target + 600 { return nil }   // no keyframe for 600 frames: give up
            // Peek at the start of the frame (headers and first slice), read it all only for a keyframe.
            f.seek(toFileOffset: k.valueAt)
            guard isKeyframe(split([UInt8](f.readData(ofLength: Int(min(k.len, 256 << 10)))))) else { continue }
            f.seek(toFileOffset: k.valueAt)
            let nals = split([UInt8](f.readData(ofLength: Int(k.len))))
            var sps: [UInt8]?, pps: [UInt8]?
            for n in nals where !n.isEmpty {
                if n[0] & 0x1f == 7, sps == nil { sps = n }
                if n[0] & 0x1f == 8, pps == nil { pps = n }
            }
            guard let sps, let pps else { continue }
            return decode(nals, sps: sps, pps: pps)
        }
        return nil
    }

    // MARK: - KLV

    struct KLV { let key: [UInt8]; let valueAt: UInt64; let len: UInt64 }

    static func klv(_ f: FileHandle, _ off: UInt64) -> KLV? {
        f.seek(toFileOffset: off)
        let head = [UInt8](f.readData(ofLength: 25))
        guard head.count >= 17, head[0] == 0x06, head[1] == 0x0e, head[2] == 0x2b, head[3] == 0x34 else { return nil }
        let key = Array(head[0..<16])
        var len: UInt64 = 0, used = 1
        if head[16] < 0x80 { len = UInt64(head[16]) }
        else {
            let n = Int(head[16] & 0x7f)
            guard n >= 1, n <= 8, head.count >= 17 + n else { return nil }
            for i in 0..<n { len = len << 8 | UInt64(head[17 + i]) }
            used += n
        }
        return KLV(key: key, valueAt: off + 16 + UInt64(used), len: len)
    }

    /// Generic-container essence element (picture, sound, data…).
    static func isEssence(_ k: [UInt8]) -> Bool {
        k[4] == 0x01 && k[5] == 0x02 && k[6] == 0x01 && k[8] == 0x0d && k[9] == 0x01 && k[10] == 0x03 && k[11] == 0x01
    }
    static func isPicture(_ k: [UInt8]) -> Bool { isEssence(k) && (k[12] == 0x15 || k[12] == 0x05) }

    static func be(_ v: [UInt8], _ at: Int, _ n: Int) -> UInt64 {
        var x: UInt64 = 0
        for i in 0..<n { x = x << 8 | UInt64(v[at + i]) }
        return x
    }

    static func editRate(_ f: FileHandle) -> Double? {
        var off: UInt64 = 0
        for _ in 0..<5000 {
            guard let k = klv(f, off) else { return nil }
            if isEssence(k.key) { return nil }
            if k.key[4] == 0x02, k.key[5] == 0x53, k.len < 1 << 20 {
                f.seek(toFileOffset: k.valueAt)
                let v = [UInt8](f.readData(ofLength: Int(k.len)))
                var i = 0
                while i + 4 <= v.count {
                    let tag = Int(v[i]) << 8 | Int(v[i + 1]), n = Int(v[i + 2]) << 8 | Int(v[i + 3])
                    if tag == 0x4B01, n == 8, i + 12 <= v.count {
                        let num = be(v, i + 4, 4), den = be(v, i + 8, 4)
                        if num > 0, den > 0 { return Double(num) / Double(den) }
                    }
                    i += 4 + n
                }
            }
            off = k.valueAt + k.len
        }
        return nil
    }

    // MARK: - H.264

    /// Annex B byte stream → NAL units (without start codes).
    static func split(_ d: [UInt8]) -> [[UInt8]] {
        var out: [[UInt8]] = [], start = -1, i = 0
        while i + 2 < d.count {
            if d[i] == 0, d[i + 1] == 0, d[i + 2] == 1 {
                if start >= 0 {
                    var end = i
                    while end > start, d[end - 1] == 0 { end -= 1 }  // trailing zero of a 4-byte start code
                    out.append(Array(d[start..<end]))
                }
                i += 3; start = i
            } else { i += 1 }
        }
        if start >= 0, start < d.count { out.append(Array(d[start...])) }
        return out
    }

    /// An IDR, or a picture that starts with an I slice.
    static func isKeyframe(_ nals: [[UInt8]]) -> Bool {
        let slices = nals.filter { !$0.isEmpty && ($0[0] & 0x1f == 1 || $0[0] & 0x1f == 5) }
        guard !slices.isEmpty else { return false }
        if slices.contains(where: { $0[0] & 0x1f == 5 }) { return true }
        var r = Bits(Array(slices[0].dropFirst().prefix(16)))
        _ = r.ue()                // first_mb_in_slice
        return r.ue() % 5 == 2    // slice_type I
    }

    struct Bits {
        var b: [UInt8], pos = 0
        init(_ raw: [UInt8]) {  // drop emulation-prevention bytes
            var o: [UInt8] = [], zeros = 0
            for x in raw {
                if zeros >= 2, x == 3 { zeros = 0; continue }
                zeros = x == 0 ? zeros + 1 : 0
                o.append(x)
            }
            b = o
        }
        mutating func bit() -> Int {
            guard pos / 8 < b.count else { return 0 }
            defer { pos += 1 }
            return Int(b[pos / 8] >> (7 - UInt8(pos % 8)) & 1)
        }
        mutating func ue() -> Int {
            var zeros = 0
            while bit() == 0, zeros < 31 { zeros += 1 }
            var v = 0
            for _ in 0..<zeros { v = v << 1 | bit() }
            return (1 << zeros) - 1 + v
        }
    }

    static func decode(_ nals: [[UInt8]], sps: [UInt8], pps: [UInt8]) -> CGImage? {
        var desc: CMFormatDescription?
        let ok = sps.withUnsafeBufferPointer { s in
            pps.withUnsafeBufferPointer { p in
                let ptrs = [s.baseAddress!, p.baseAddress!], sizes = [s.count, p.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2, parameterSetPointers: ptrs, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &desc)
            }
        }
        guard ok == noErr, let desc else { return nil }

        // Length-prefixed slices (and SEI) for VideoToolbox.
        var avcc: [UInt8] = []
        for n in nals where !n.isEmpty && [1, 5, 6].contains(n[0] & 0x1f) {
            let c = UInt32(n.count).bigEndian
            withUnsafeBytes(of: c) { avcc += $0 }
            avcc += n
        }
        guard !avcc.isEmpty else { return nil }

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: avcc.count, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: avcc.count,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block,
              avcc.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count) }) == noErr
        else { return nil }
        var sample: CMSampleBuffer?
        var size = avcc.count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: desc, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample
        else { return nil }

        var session: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: desc, decoderSpecification: nil,
                                           imageBufferAttributes: nil, outputCallback: nil,
                                           decompressionSessionOut: &session) == noErr, let session
        else { return nil }
        defer { VTDecompressionSessionInvalidate(session) }
        var pixels: CVImageBuffer?
        VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, buf, _, _ in
            if status == noErr, let buf { pixels = buf }
        }
        VTDecompressionSessionFinishDelayedFrames(session)
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        guard let pixels else { return nil }

        var img = CIImage(cvImageBuffer: pixels)
        let scale = min(480 / img.extent.width, 270 / img.extent.height, 1)
        img = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
            .createCGImage(img, from: img.extent.integral, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }
}
