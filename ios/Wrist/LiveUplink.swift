import Foundation

/// Live copy of the app log and of the watch's small frames (command replies, live data) in InfluxDB,
/// so the NUC sees an experiment's answer within seconds instead of after a file pull.
///   wrist_live,src=app msg="..."
///   wrist_live,src=<entity>,dir=rx|tx hex="..."
/// Bulk transfers (debug dumps, flash reads, history sync) stay in the raw files only.
enum LiveUplink {
    private static let queue = DispatchQueue(label: "wrist.live")
    private static var lines: [String] = []
    private static var seq: Int64 = 0
    private static var skipping: [String: Bool] = [:]
    private static var lastFlush = Date.distantPast
    private static var busy = false
    /// Sleep mode (0.8.45): while nothing is live, upload at most this often (0 = the usual 10 s).
    private static var batchSeconds = 0.0
    static func batch(seconds: Double) { queue.async { batchSeconds = seconds } }
    /// Until then flush every ~1.5 s (an ECG the TV is drawing live), not every 10 s.
    static var fastUntil = Date.distantPast
    /// True while hr_live is on: flush every ~0.5 s.
    private static var hrLiveFast = false
    static func hrLiveSession(_ on: Bool) { queue.async { hrLiveFast = on } }
    private static let bulk: Set<UInt16> = [280, 2386, 2424, 1286, 2344, 327]

    /// Every-beat word (0.8.44, firmware v3030): wrist_beats t (latest beat, 25 Hz sample index mod 16384),
    /// rr0..rr2 (intervals in 40 ms units ending at t, t - rr0, t - rr0 - rr1). One point a poll, true UTC.
    static func beats(t: Int, rr0: Int, rr1: Int, rr2: Int) {
        queue.async { add("wrist_beats,watch=scanwatch t=\(t)i,rr0=\(rr0)i,rr1=\(rr1)i,rr2=\(rr2)i") }
    }

    /// Beat word (0.8.42, firmware v3028 session mode): latest beat-to-beat rate, one point a second, true UTC.
    static func beat(bpm: Double) {
        queue.async { add("wrist_beat,watch=scanwatch bpm=\(String(format: "%.3f", bpm))") }
    }

    /// Temperature word (0.8.40, firmware v3026+): one point a minute, true UTC.
    static func skin(temp: Int, zcm: Int, still: Int, skin: Int, worn: Int) {
        queue.async { add("wrist_skin,watch=scanwatch temp=\(temp)i,zcm=\(zcm)i,still=\(still)i,skin=\(skin)i,worn=\(worn)i") }
    }

    /// hr_live reading (0.8.38): wrist_hr_live,watch=scanwatch live=,stored=,displayable=,mode=,age= (ints), stamped
    /// with the true UTC receive time (not the local-as-UTC convention of the old series), flushed at once.
    static func hrLive(live: Int, stored: Int, displayable: Int, mode: Int, age: Int) {
        queue.async {
            add("wrist_hr_live,watch=scanwatch live=\(live)i,stored=\(stored)i,displayable=\(displayable)i,mode=\(mode)i,age=\(age)i")
            flushNow()
        }
    }

    /// A walk the app tracked by itself (0.8.39): one point at its end, true UTC.
    static func walk(startedAt: Date, endedAt: Date, steps: Int) {
        queue.async {
            add("wrist_walk,watch=scanwatch start=\(Int(startedAt.timeIntervalSince1970))i,end=\(Int(endedAt.timeIntervalSince1970))i,steps=\(steps)i,minutes=\(Int(endedAt.timeIntervalSince(startedAt) / 60))i")
        }
    }

    static func log(_ message: String) {
        queue.async { add("wrist_live,src=app msg=\"\(escape(message))\"") }
    }

    private static var remaining: [String: Int] = [:]
    private static var cmdOf: [String: UInt16] = [:]
    /// X session (NUC config live_raw, 11/12): also ship the watch's debug-dump frames (the raw sensor records) as
    /// whole BLE chunks, measurement wrist_dump, flushed the moment a dump frame completes -- the NUC rebuilds the
    /// .wpp stream from them instead of waiting for a phone pull.
    static var liveRaw = false
    /// Only these watches' dumps (NUC config live_raw_watches, 0.8.37: the Steel HR's run raw, not the ScanWatch's ~20 MB/day).
    static var liveRawWatches: Set<String> = []

    static func frame(_ src: String, _ direction: UInt8, _ bytes: Data) {
        queue.async {
            // Frames: 01 | cmd BE16 | len BE16 | payload; a frame can span several BLE chunks.
            let key = "\(src)-\(direction)"
            if (remaining[key] ?? 0) > 0 {
                remaining[key] = max(0, (remaining[key] ?? 0) - bytes.count)
            } else if bytes.count >= 5, bytes[bytes.startIndex] == 1 {
                let b = bytes.startIndex
                let cmd = (UInt16(bytes[b + 1]) << 8 | UInt16(bytes[b + 2])) & 0x3FFF
                let len = Int(UInt16(bytes[b + 3]) << 8 | UInt16(bytes[b + 4]))
                skipping[key] = bulk.contains(cmd)
                cmdOf[key] = cmd
                remaining[key] = max(0, 5 + len - bytes.count)
            }
            if skipping[key] == true {
                guard liveRaw || liveRawWatches.contains(src), direction == 0, cmdOf[key] == 280 else { return }
                let hex = bytes.map { String(format: "%02x", $0) }.joined()
                add("wrist_dump,src=\(src) hex=\"\(hex)\"")
                if (remaining[key] ?? 0) == 0 { fastUntil = Date().addingTimeInterval(20); flushNow() }
                return
            }
            let hex = bytes.prefix(512).map { String(format: "%02x", $0) }.joined()
            add("wrist_live,src=\(src),dir=\(direction == 0 ? "rx" : "tx") hex=\"\(hex)\"")
        }
    }

    private static func add(_ line: String) {
        seq += 1
        let ns = Int64(Date().timeIntervalSince1970 * 1000) * 1_000_000 + seq % 1_000_000
        lines.append("\(line) \(ns)")
        if lines.count > 20_000 { lines.removeFirst(lines.count - 20_000) }
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
    }

    /// Send what's buffered; called every 15 s from housekeeping.
    static func flush() {
        queue.async { flushNow() }
    }

    /// flush() body, on `queue` already.
    private static func flushNow() {
        do {
            guard !busy, !lines.isEmpty, Date().timeIntervalSince(lastFlush) >= (hrLiveFast ? 0.5 : Date() < fastUntil ? 1.5 : max(10, batchSeconds)),
                  let cfg = RemoteConfig.loadBase(),
                  var comps = URLComponents(string: cfg.influx_url + "/api/v2/write") else { return }
            comps.queryItems = [.init(name: "org", value: cfg.influx_org), .init(name: "bucket", value: cfg.influx_bucket),
                                .init(name: "precision", value: "ns")]
            guard let url = comps.url else { return }
            let batch = Array(lines.prefix(5000))
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("Token \(cfg.influx_token)", forHTTPHeaderField: "Authorization")
            req.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = batch.joined(separator: "\n").data(using: .utf8)
            req.timeoutInterval = 20
            busy = true
            lastFlush = Date()
            URLSession.shared.dataTask(with: req) { _, resp, _ in
                queue.async {
                    busy = false
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if code == 204 || code == 400 || code == 422 { lines.removeFirst(min(batch.count, lines.count)) }
                    if liveRaw || !liveRawWatches.isEmpty || hrLiveFast, !lines.isEmpty { queue.asyncAfter(deadline: .now() + 1.5) { flushNow() } }   // keep the dump moving
                }
            }.resume()
        }
    }
}
