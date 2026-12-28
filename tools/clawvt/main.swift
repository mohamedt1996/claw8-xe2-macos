// clawvt: what VideoToolbox offers on this Mac and what plays, with unprotected test streams only (no DRM involved).
// 1. every video decoder VideoToolbox lists (codec, name, hardware flag) and VTIsHardwareDecodeSupported per codec;
// 2. the screen's extended dynamic range (HDR) headroom, which players use to pick HDR variants;
// 3. each test file decoded straight through a VTDecompressionSession (default choice, then software only);
// 4. each HLS test stream played through AVPlayer from a local HTTP server, as the TV app plays HLS, counting the
//    frames it shows; the multi-variant stream switches from its H.264 variant to its HEVC one halfway.
// 5. with --apple, Apple's public HEVC example stream beside ours (a reference: is it our streams or the playback stack?).
// Usage: clawvt <folder with the test streams> [--apple]   (made by make-streams.sh; nothing here is protected content)
import AppKit
import AVFoundation
import CoreMedia
import Foundation
import Network
import VideoToolbox

setvbuf(stdout, nil, _IOLBF, 0)
func fourcc(_ v: UInt32) -> String {
    let b = [24, 16, 8, 0].map { UInt8((v >> UInt32($0)) & 0xff) }
    return String(bytes: b, encoding: .ascii) ?? String(format: "0x%08x", v)
}
func code(_ s: String) -> UInt32 { s.utf8.reduce(0) { ($0 << 8) | UInt32($1) } }

// 1. decoders
print("== VideoToolbox decoders")
// VTCopyVideoDecoderList isn't in Swift's VideoToolbox overlay: looked up by name; the list's keys as VideoToolbox names them
typealias CopyList = @convention(c) (CFDictionary?, UnsafeMutablePointer<Unmanaged<CFArray>?>) -> OSStatus
var listed = false
if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "VTCopyVideoDecoderList") {   // RTLD_DEFAULT
    let f = unsafeBitCast(sym, to: CopyList.self)
    var out: Unmanaged<CFArray>?
    if f(nil, &out) == noErr, let a = out?.takeRetainedValue() as? [[String: Any]] {
        listed = true
        let rows = a.map { d -> String in
            let ct = (d["CodecType"] as? NSNumber).map { fourcc($0.uint32Value) } ?? "?"
            let name = d["DecoderName"] as? String ?? d["CodecName"] as? String ?? "?"
            let id = d["DecoderID"] as? String ?? "?"
            var hw = "?"
            if let k = d.keys.first(where: { $0.contains("HardwareAccelerated") }), let h = d[k] as? Bool { hw = h ? "hardware" : "software" }
            let rating = d.keys.first(where: { $0.contains("Rating") }).flatMap { d[$0] }.map { " rating \($0)" } ?? ""
            return "  \(ct)  \(name)  [\(id)]  \(hw)\(rating)"
        }
        for r in rows.sorted() { print(r) }
    }
}
if !listed { print("  (no list)") }
print("== hardware decode reported to apps (VTIsHardwareDecodeSupported)")
for c in ["avc1", "hvc1", "hev1", "dvh1", "dvhe", "av01", "vp09"] { print("  \(c): \(VTIsHardwareDecodeSupported(code(c)) ? "yes" : "no")") }

// 2. screen
print("== screens (HDR headroom: 1.0 means no HDR)")
if NSScreen.screens.isEmpty { print("  (no screen in this session)") }
for s in NSScreen.screens {
    print("  \(Int(s.frame.width))x\(Int(s.frame.height)) potential EDR \(s.maximumPotentialExtendedDynamicRangeColorComponentValue), now \(s.maximumExtendedDynamicRangeColorComponentValue)")
}

guard CommandLine.arguments.count > 1 else { print("usage: clawvt <streams folder>"); exit(0) }
let dir = URL(fileURLWithPath: CommandLine.arguments[1])

// 3. straight decode
final class Counter { var ok = 0; var err: OSStatus = 0 }
func directDecode(_ file: URL, softwareOnly: Bool) -> String {
    let asset = AVURLAsset(url: file)
    guard let track = asset.tracks(withMediaType: .video).first, let reader = try? AVAssetReader(asset: asset) else { return "cannot open" }
    let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    reader.add(out)
    out.alwaysCopiesSampleData = false
    guard reader.startReading() else { return "cannot read: \(reader.error.map { "\($0)" } ?? "status \(reader.status.rawValue)")" }
    var firstBuf: CMSampleBuffer?
    for _ in 0..<5 { guard let b = out.copyNextSampleBuffer() else { break }; if CMSampleBufferGetNumSamples(b) > 0 { firstBuf = b; break } }
    guard let first = firstBuf, let fd = CMSampleBufferGetFormatDescription(first) else {
        return "no samples (reader status \(reader.status.rawValue)\(reader.error.map { ", \($0.localizedDescription) \(($0 as NSError).code)" } ?? ""))"
    }
    var spec: [String: Any] = [:]
    if softwareOnly { spec[kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String] = false }
    var session: VTDecompressionSession?
    let c = Counter()
    var cb = VTDecompressionOutputCallbackRecord(decompressionOutputCallback: { ref, _, st, _, img, _, _ in
        let c = Unmanaged<Counter>.fromOpaque(ref!).takeUnretainedValue()
        if st == noErr && img != nil { c.ok += 1 } else if c.err == 0 { c.err = st }
    }, decompressionOutputRefCon: Unmanaged.passUnretained(c).toOpaque())
    let r = VTDecompressionSessionCreate(allocator: nil, formatDescription: fd, decoderSpecification: spec as CFDictionary,
                                         imageBufferAttributes: nil, outputCallback: &cb, decompressionSessionOut: &session)
    guard r == noErr, let s = session else { return "session refused (\(r))" }
    var hwv: CFTypeRef?
    VTSessionCopyProperty(s, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, allocator: nil, valueOut: &hwv)
    var sb: CMSampleBuffer? = first, n = 0
    while let b = sb, n < 30 {
        VTDecompressionSessionDecodeFrame(s, sampleBuffer: b, flags: [], frameRefcon: nil, infoFlagsOut: nil); n += 1
        sb = out.copyNextSampleBuffer()
    }
    VTDecompressionSessionWaitForAsynchronousFrames(s); VTDecompressionSessionInvalidate(s)
    let hw = (hwv as? Bool) == true ? "hardware" : "software"
    return "\(c.ok)/\(n) frames, \(hw)\(c.err != 0 ? ", first error \(c.err)" : "")"
}
func describe(_ file: URL) -> String {
    let asset = AVURLAsset(url: file)
    guard let t = asset.tracks(withMediaType: .video).first, let fdAny = t.formatDescriptions.first else { return "?" }
    let fd = fdAny as! CMFormatDescription
    let dim = CMVideoFormatDescriptionGetDimensions(fd)
    let tf = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String ?? "sdr"
    return "\(fourcc(CMFormatDescriptionGetMediaSubType(fd))) \(dim.width)x\(dim.height) \(String(format: "%.0f", t.nominalFrameRate)) fps \(tf)"
}
print("== straight decode of the test files (30 frames)")
let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "mp4" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
for f in files {
    print("  \(f.lastPathComponent): \(describe(f))")
    print("    default: \(directDecode(f, softwareOnly: false))")
    print("    software only: \(directDecode(f, softwareOnly: true))")
}

// 4. HLS through AVPlayer, served over HTTP from 127.0.0.1
let serverQueue = DispatchQueue(label: "http")
let params = NWParameters.tcp
params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)   // this Mac only
let listener = try! NWListener(using: params)
func mime(_ p: String) -> String { p.hasSuffix(".m3u8") ? "application/vnd.apple.mpegurl" : p.hasSuffix(".m4s") || p.hasSuffix(".mp4") ? "video/mp4" : p.hasSuffix(".ts") ? "video/mp2t" : "application/octet-stream" }
listener.newConnectionHandler = { conn in
    conn.start(queue: serverQueue)
    conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
        let req = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        var path = req.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
        path = path.removingPercentEncoding ?? path
        let f = dir.appendingPathComponent(String(path.drop(while: { $0 == "/" })))
        var resp: Data
        if !path.contains(".."), let body = try? Data(contentsOf: f) {
            var range: Range<Int>? = nil
            if let r = req.range(of: "Range: bytes=") {
                let spec = req[r.upperBound...].prefix { $0 != "\r" }; let p = spec.split(separator: "-", omittingEmptySubsequences: false)
                if let a = Int(p[0]) { let b = p.count > 1 ? Int(p[1]) ?? body.count - 1 : body.count - 1; range = a..<min(b + 1, body.count) }
            }
            let part = range.map { body.subdata(in: $0) } ?? body
            let head = range.map { "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \($0.lowerBound)-\($0.upperBound - 1)/\(body.count)\r\n" } ?? "HTTP/1.1 200 OK\r\n"
            resp = (head + "Content-Type: \(mime(path))\r\nAccept-Ranges: bytes\r\nContent-Length: \(part.count)\r\nConnection: close\r\n\r\n").data(using: .utf8)! + part
        } else { resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".data(using: .utf8)! }
        conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
    }
}
let ready = DispatchSemaphore(value: 0)
listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
listener.start(queue: serverQueue)
_ = ready.wait(timeout: .now() + 5)
let port = listener.port?.rawValue ?? 0

func play(_ name: String, seconds: Double, switchAt: Double?) {
    playURL(URL(string: "http://127.0.0.1:\(port)/\(name)")!, name, seconds: seconds, switchAt: switchAt)
}
func playURL(_ url: URL, _ name: String, seconds: Double, switchAt: Double?) {
    let item = AVPlayerItem(url: url)
    let out = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
    item.add(out)
    if switchAt != nil { item.preferredPeakBitRate = 2_000_000 }   // start on the low (H.264) variant
    let player = AVPlayer(playerItem: item); player.isMuted = true; player.play()
    var frames = 0, switched = false, codecs = Set<String>()
    let t0 = Date()
    while Date().timeIntervalSince(t0) < seconds {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        let now = item.currentTime()
        if out.hasNewPixelBuffer(forItemTime: now), out.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: nil) != nil { frames += 1 }
        for t in item.tracks { if let a = t.assetTrack, a.mediaType == .video, let f = a.formatDescriptions.first { codecs.insert(fourcc(CMFormatDescriptionGetMediaSubType(f as! CMFormatDescription))) } }
        if let s = switchAt, !switched, Date().timeIntervalSince(t0) > s { item.preferredPeakBitRate = 0; switched = true }
        if item.status == .failed { break }
    }
    var line = "  \(name): \(item.status == .failed ? "FAILED" : "played") \(frames) frames in \(String(format: "%.0f", seconds)) s"
    if !codecs.isEmpty { line += ", video \(codecs.sorted().joined(separator: "+"))" }
    if let e = item.error as NSError? { line += ", error \(e.domain) \(e.code)" }
    print(line)
    for ev in item.errorLog()?.events ?? [] { print("    error log: \(ev.errorDomain) \(ev.errorStatusCode) \(ev.errorComment ?? "")") }
    let ev = item.accessLog()?.events ?? []
    if !ev.isEmpty { print("    variants: " + ev.map { "\(Int($0.indicatedBitrate / 1000)) kbit/s" }.joined(separator: " -> ")) }
    player.pause(); player.replaceCurrentItem(with: nil)
}
print("== HLS through AVPlayer (unprotected test streams, local HTTP)")
for m in ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter({ $0.hasSuffix("/index.m3u8") || $0.hasSuffix(".m3u8") }).sorted() where m != "master.m3u8" {
    play(m, seconds: 6, switchAt: nil)
}
for sub in ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() {
    let p = sub + "/index.m3u8"
    if FileManager.default.fileExists(atPath: dir.appendingPathComponent(p).path) { play(p, seconds: 6, switchAt: nil) }
}
if FileManager.default.fileExists(atPath: dir.appendingPathComponent("master.m3u8").path) {
    print("  (variant switch: starts capped at 2 Mbit/s on H.264, uncapped at 5 s so it moves to HEVC)")
    play("master.m3u8", seconds: 12, switchAt: 5)
}
listener.cancel()

// 5. Apple's own HEVC example stream (public and unprotected, from Apple's HLS examples page): with --apple. If it plays
// here while ours fail, our streams are at fault; if its HEVC variants fail too (or are never picked), this Mac's
// playback stack won't play HEVC over HLS, whatever the files hold. The runner, which has no hardware decoder, runs it too.
if CommandLine.arguments.contains("--apple") {
    let master = URL(string: "https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_adv_example_hevc/master.m3u8")!
    print("== Apple's example HEVC stream (bipbop_adv_example_hevc; needs the internet, compare with ours above)")
    if let data = try? Data(contentsOf: master), let text = String(data: data, encoding: .utf8) {
        let lines = text.components(separatedBy: .newlines)
        var hevc: URL?, avc: URL?, shown = 0
        for (i, l) in lines.enumerated() where l.hasPrefix("#EXT-X-STREAM-INF:") && i + 1 < lines.count {
            let attr = { (k: String) -> String in
                guard let r = l.range(of: k + "=") else { return "" }
                let rest = l[r.upperBound...]
                if rest.hasPrefix("\"") { return String(rest.dropFirst().prefix { $0 != "\"" }) }
                return String(rest.prefix { $0 != "," })
            }
            let codecs = attr("CODECS"), u = URL(string: lines[i + 1].trimmingCharacters(in: .whitespaces), relativeTo: master)
            if shown < 12 { print("  variant \(attr("BANDWIDTH")) bit/s \(attr("RESOLUTION")) \(codecs) \(attr("VIDEO-RANGE"))"); shown += 1 }
            if hevc == nil, codecs.contains("hvc1") || codecs.contains("hev1"), attr("VIDEO-RANGE") != "PQ" { hevc = u }
            if avc == nil, codecs.contains("avc1") { avc = u }
        }
        playURL(master, "Apple master.m3u8 (it picks)", seconds: 12, switchAt: nil)
        if let h = hevc { playURL(h, "Apple HEVC SDR variant alone (\(h.lastPathComponent))", seconds: 8, switchAt: nil) }
        else { print("  (no HEVC SDR variant listed)") }
        if let a = avc { playURL(a, "Apple H.264 variant alone", seconds: 6, switchAt: nil) }
    } else { print("  (Apple's example didn't load: no network?)") }
}
