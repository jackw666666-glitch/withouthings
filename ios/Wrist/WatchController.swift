import BackgroundTasks
import CoreLocation
import Foundation
import SwiftUI
import UIKit

/// Glue between the Bluetooth link and the Rust protocol core (withouthings' wpp-ffi), for every paired watch.
/// All core calls happen on the BLE queue so frames, ticks and store writes stay in order.

/// The store's open workout, unless it is stale: a workout whose end never reached the store (11/11's bursts stayed
/// "running" for a day and blocked the X entrance ECG, the session workout and the bursts). Nothing here runs > 6 h.
func liveWorkout(_ w: WorkoutSummary?) -> WorkoutSummary? {
    guard let w, Date().timeIntervalSince1970 * 1000 - Double(w.startedAtMs) < 6 * 3_600_000 else { return nil }
    return w
}

final class WatchController: NSObject, ObservableObject, WatchLinkDelegate {
    static let shared = WatchController()

    struct Found: Identifiable, Equatable { let id: UUID; let name: String; let rssi: Int }

    /// What the UI shows for one watch.
    struct Card: Identifiable {
        let id: UUID
        let name: String
        var state: String
        var snapshot: Snapshot?
        var hrToday: [HrPoint]
        var lastSync: Date?
    }

    @Published var cards: [Card] = []
    @Published var selected: UUID?
    @Published var pairing = false
    @Published var pairingText = ""
    @Published var found: [Found] = []
    @Published var influxText = ""

    var paired: Bool { !cards.isEmpty || !Settings.watches.isEmpty }
    var current: Card? { cards.first { $0.id == selected } ?? cards.first }

    /// One paired watch's live session.
    fileprivate final class Unit {
        let record: WatchRecord
        let service: WatchService
        let raw: RawLog
        var lastTick = Date.distantPast
        var lastResync = Date.distantPast
        var lastZoneOffset: Int32?
        var lastSnapshotDay = ""
        var lastSync: Date?
        var lastBattery = Date.distantPast
        var lastProfileCheck = Date.distantPast
        var scanModeSet = false
        var burstStartedAt: Date?
        var limitsSent = false
        var lastStepPoll = Date.distantPast
        var lastStepCount: UInt32?
        var movingPolls = 0
        var stillPolls = 0
        var autoWalk = false
        var lastBytesAt = Date.distantPast
        /// A walk tracked by the app alone (0.8.39): nothing is started or shown on the watch.
        var walkSince: Date?
        var walkStartSteps: UInt32 = 0
        var flashRunning = false
        var lastBurst = Date.distantPast
        var lastHrMs: Int64 = 0
        var stepsSeen: Int64 = -1
        var stepsStillSince = Date()
        var ecgSessionRunning = false
        var rawCaptureOn: Bool?
        var hrLiveSentAt = Date.distantPast
        var hrLiveReplyAt = Date.distantPast
        var skinSentAt = Date.distantPast
        init(record: WatchRecord, service: WatchService, raw: RawLog) {
            self.record = record; self.service = service; self.raw = raw
        }
    }

    let link = WatchLink()
    private lazy var host: AncsHost = {
        let h = AncsHost(queue: link.queue)
        h.onControlWrite = { [weak self] bytes, limit in
            guard let self, let u = self.ancsUnit else { return }
            do { try u.service.onAncsWrite(bytes: bytes, maxPayload: UInt32(limit)) }
            catch { AppLog.log("ancs write error: \(error)") }
        }
        return h
    }()
    /// All alerts go through one watch's core, so ids line up whichever watch asks for the text.
    private var ancsUnit: Unit? { units.values.sorted { $0.record.entity < $1.record.entity }.first }
    private lazy var influx = InfluxPusher()
    private var units: [UUID: Unit] = [:]
    private var navTimer: Timer?
    private var pairer: PairingService?
    fileprivate var pairingId: UUID?
    private var pairingName = ""
    private let pairingRaw = RawLog(prefix: "pairing", db: nil)
    private var lastPush = Date.distantPast
    private var timer: Timer?

    override init() {
        super.init()
        link.delegate = self
        KeepAlive.shared.onFix = { [weak self] loc in self?.recordFix(loc) }
        link.queue.async {
            _ = self.host
            for record in Settings.watches { self.start(record) }
            self.publish()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.link.queue.async { self?.housekeepingAll() }
        }
        // turn-by-turn from the Trip app -> ScanWatch (NavRelay); KeepAlive keeps the app running so this ticks in background
        NavRelay.shared.send = { [weak self] f in
            self?.link.queue.async {
                guard let self, let u = self.units.values.first(where: { $0.record.entity == "scanwatch" }) else { return }
                self.send(u.record.id, [f])
            }
        }
        navTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in NavRelay.shared.tick() }
        CommandPoller.shared.onChange = { [weak self] in
            self?.link.queue.async {
                guard let self else { return }
                LiveUplink.liveRaw = RemoteConfig.load()?.live_raw ?? false
                LiveUplink.liveRawWatches = Set(RemoteConfig.load()?.live_raw_watches ?? [])
                self.applyHrLive()
                if let m = RemoteConfig.load()?.dump_minutes { for u in self.units.values { u.service.setDumpInterval(minutes: m) } }
                for u in self.units.values { self.runExperiments(u) }
                LiveUplink.flush()
            }
        }
    }

    // MARK: scheduled background refresh

    /// Watches only speak up now and then, so also ask iOS to wake the app. iOS decides when; 15 min is the earliest.
    private static let refreshId = "com.jdubz.wrist.refresh"

    /// Must run before the app finishes launching.
    func registerBackgroundRefresh() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshId, using: nil) { [weak self] task in
            self?.backgroundRefresh(task)
        }
        scheduleBackgroundRefresh()
    }

    func scheduleBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshId)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do { try BGTaskScheduler.shared.submit(request) } catch { AppLog.log("refresh schedule error: \(error)") }
    }

    private func backgroundRefresh(_ task: BGTask) {
        AppLog.log("background refresh")
        scheduleBackgroundRefresh()
        let finish = DispatchWorkItem { task.setTaskCompleted(success: true) }
        task.expirationHandler = { finish.cancel(); task.setTaskCompleted(success: false) }
        link.queue.async {
            for u in self.units.values {
                self.link.connect(u.record.id)
                do { try u.service.syncNow() } catch { AppLog.log("\(u.record.entity) refresh sync error: \(error)") }
            }
        }
        // Give the watches time to answer, then push what arrived.
        link.queue.asyncAfter(deadline: .now() + 12) { self.housekeepingAll() }
        link.queue.asyncAfter(deadline: .now() + 24, execute: finish)
    }

    private func recordFix(_ loc: CLLocation) {
        let fix = LocationFix(atMs: Int64(loc.timestamp.timeIntervalSince1970 * 1000),
                              latE7: Int32(loc.coordinate.latitude * 1e7), lonE7: Int32(loc.coordinate.longitude * 1e7),
                              altitudeCm: loc.verticalAccuracy >= 0 ? Int32(loc.altitude * 100) : nil,
                              accuracyCm: Int32(loc.horizontalAccuracy * 100),
                              speedMmS: loc.speed >= 0 ? Int32(loc.speed * 1000) : nil,
                              bearingCdeg: loc.course >= 0 ? Int32(loc.course * 100) : nil)
        link.queue.async {
            for u in self.units.values where u.burstStartedAt == nil && liveWorkout((try? u.service.snapshot())?.activeWorkout) != nil {
                try? u.service.recordFixes(fixes: [fix])
            }
        }
    }

    // MARK: pairing

    func startPairing() {
        found = []
        pairing = true
        pairingText = "Looking for watches… Put the watch close to the phone, showing \"Hello / Setup\"."
        link.startScan()
    }

    func cancelPairing() {
        link.stopScan()
        pairing = false
        link.queue.async {
            if let id = self.pairingId, self.units[id] == nil { self.link.drop(id, stay: false) }
            self.pairer = nil
            self.pairingId = nil
        }
    }

    func pair(with watch: Found) {
        link.stopScan()
        pairingText = "Pairing with \(watch.name)… Tap Pair if iOS asks."
        AppLog.log("pair with \(watch.name) \(watch.id)")
        link.queue.async {
            do {
                let known = Settings.watches.map { KnownWatch(mac: $0.mac, secret: $0.secret) }
                self.pairer = try PairingService(secret: Settings.newSecret(), accountId: Settings.accountId,
                                                 known: known, transport: PairTransport(self))
                self.pairingId = watch.id
                self.pairingName = watch.name
                if self.units[watch.id] != nil { self.units[watch.id] = nil }   // re-pairing a known watch
                self.link.connect(watch.id)
            } catch {
                self.ui { self.pairingText = "Pairing could not start: \(error)" }
            }
        }
    }

    func forget(_ id: UUID) {
        AppLog.log("forget \(id)")
        link.drop(id, stay: false)
        link.queue.async {
            self.units[id] = nil
            Settings.remove(id)
            self.publish()
        }
    }

    private func pairingProgressed() {
        guard let pairer, let id = pairingId else { return }
        let p = pairer.progress()
        if case .paired(let mac, _) = p { AppLog.log("pairing: paired \(mac)") } else { AppLog.log("pairing: \(p)") }   // never log the secret
        switch p {
        case .paired(let mac, let secret):
            let entity = WatchRecord.entity(for: pairingName)
            let record = WatchRecord(id: id, mac: mac, secret: secret, name: pairingName,
                                     entity: entity, db: "wpp-\(entity).sqlite")
            Settings.save(record)
            self.pairer = nil
            self.pairingId = nil
            start(record)
            ui {
                self.pairing = false
                self.pairingText = ""
                self.selected = id
            }
            // Start the real session on a fresh link.
            link.drop(id)
        case .probing: ui { self.pairingText = "Talking to the watch…" }
        case .associating: ui { self.pairingText = "Exchanging keys…" }
        case .readopting: ui { self.pairingText = "Re-adopting a watch this phone knew…" }
        case .alreadyAssociated:
            ui { self.pairingText = "This watch still belongs to the Withings app or another phone. Reset it from the watch's own settings, forget it in iPhone Bluetooth settings, and try again." }
        case .unreadableIdentity: ui { self.pairingText = "The watch sent an identity this app can't read." }
        case .idle: break
        }
        publish()
    }

    // MARK: units

    private func start(_ record: WatchRecord) {
        do {
            let service = try WatchService(dbPath: record.dbURL.path, mac: record.mac, secret: record.secret,
                                           transport: ServiceTransport(self, record.id), ancs: HostedAncs(host),
                                           rasterizer: WatchRasterizer())
            service.preferNotifications(enabled: true)      // a reset leaves them off
            applyLocalAlerts(service, record.entity)
            units[record.id] = Unit(record: record, service: service, raw: RawLog(prefix: record.entity, db: record.dbURL))
            link.connect(record.id)
            AppLog.log("started \(record.name) (\(record.entity))")
        } catch {
            AppLog.log("store error for \(record.name): \(error)")
        }
    }

    // MARK: sleep mode (0.8.45)

    private var lastAll = Date.distantPast
    private var sleeping = false
    private var bgTask = UIBackgroundTaskIdentifier.invalid

    /// NUC flag sleep_mode: drop the all-day keep-alive unless something live is going on, and batch the uploads.
    private func applySleepMode() {
        let cfg = RemoteConfig.load()
        let sleep = cfg?.sleep_mode ?? false
        let live = cfg?.hr_live == true || cfg?.live_raw == true || cfg?.hr_session == true || units.values.contains { u in
            u.walkSince != nil || u.autoWalk || u.burstStartedAt != nil || u.ecgSessionRunning || u.flashRunning
                || u.service.firmwarePushBusy() || liveWorkout((try? u.service.snapshot())?.activeWorkout) != nil
        }
        // 0.8.49: the background activity session (blue arrow) only while something live runs: an X session, a workout,
        // a walk or run, an ECG, a firmware push. Not while a watch is merely worn, and no "awake on the charger" rule
        // (the watches are never worn at night).
        KeepAlive.shared.setSessionWanted(!sleep || live)
        let asleep = sleep && !live
        if asleep != sleeping { AppLog.log("sleep mode: \(asleep ? "asleep, one sync round per \(cfg?.upload_seconds ?? 900) s" : sleep ? "awake (something live)" : "off")") }
        sleeping = asleep
        roundEvery = Double(cfg?.upload_seconds ?? 900)
        KeepAlive.shared.setRunning(!asleep)
        LiveUplink.batch(seconds: asleep ? roundEvery : 0)
        DispatchQueue.main.async { CommandPoller.shared.minGap = asleep ? 60 : 3 }
    }

    /// 0.8.49: asleep, the app must not keep the conversation going: every question it asks the watch brings an answer,
    /// every answer is a new Bluetooth wake, and on 12/10 that loop kept "sleep mode" running 23 h of 24. So it asks
    /// only in a short sync round (20 s, at most one per upload_seconds) and says nothing in between; frames the watch
    /// sends by itself are still read and stored.
    private var roundEvery = 900.0
    private var lastRound = Date.distantPast
    private var roundUntil = Date.distantPast
    /// True when housekeeping may talk to the watches. Starts a round when one is due. On link.queue.
    private func mayTalk(_ now: Date) -> Bool {
        guard sleeping else { return true }
        if now.timeIntervalSince(lastRound) >= roundEvery {
            lastRound = now
            roundUntil = now.addingTimeInterval(20)
            AppLog.log("sync round")
            DispatchQueue.main.async {
                guard self.bgTask == .invalid else { return }
                self.bgTask = UIApplication.shared.beginBackgroundTask(withName: "wrist.round") { self.endWake() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 25) { self.endWake() }
            }
        }
        return now < roundUntil
    }

    private func endWake() {
        guard bgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTask)
        bgTask = .invalid
    }

    private func housekeepingAll() {
        lastAll = Date()
        applySleepMode()
        LiveUplink.liveRaw = RemoteConfig.load()?.live_raw ?? false
        LiveUplink.liveRawWatches = Set(RemoteConfig.load()?.live_raw_watches ?? [])
        applyHrLive()
        DispatchQueue.main.async { CommandPoller.shared.pollIfDue() }
        LiveUplink.flush()
        sendQueuedAlerts()
        for unit in units.values { housekeeping(unit) }
        let now = Date()
        if now.timeIntervalSince(lastPush) >= (sleeping ? roundEvery : 300), !units.isEmpty {
            lastPush = now
            let list = units.values.map { (service: $0.service, entity: $0.record.entity) }
            influx.push(list) { text in AppLog.log(text); self.ui { self.influxText = text } }
        }
        publish()
    }

    // MARK: hr_live (X session): ScanWatch live heart-rate word, polled once a second

    /// Raw frame: WPP 2411 value 0x74 (the `dimreport 4` request). The firmware answers one CMD_ERROR (0x100) frame
    /// {u16 cmd = 0x7e74, i32 value}, all big-endian like every WPP object.
    private static let hrLiveFrame = "01096b00050975000174"
    /// Firmware v3028+ (NUC config hr_session): poll 0x78 instead = "X session mode on" + the same 0x74 answer. The watch
    /// holds its continuous HR algo (no workout, nothing on screen) while polls keep coming and lets go 3 min after the
    /// last one; 0x79 (sent once when hr_live turns off) lets go at once. NEVER on older firmware: there 0x78 = a stock
    /// test screen.
    private static let hrSessionFrame = "01096b00050975000178"
    private static let hrSessionEndFrame = "01096b00050975000179"
    /// v3028 beat word 0x7a: the HR algo's latest beat-to-beat rate (IEEE float bits, bpm), polled with each session poll.
    private static let beatFrame = "01096b0005097500017a"
    /// v3030 every-beat word 0x7b (NUC flag beats_word; NEVER on v3028 or older: there 0x7b = stock test screen):
    /// latest beat time (25 Hz samples, 14 bits) | rr0 << 14 | rr1 << 20 | rr2 << 26 (6-bit intervals, newest first).
    private static let beatsFrame = "01096b0005097500017b"
    private var beatsWord = false
    private var hrLive = false
    private var hrSession = false

    /// Read the NUC flag (config hr_live); log when it flips. On link.queue.
    private func applyHrLive() {
        let cfg = RemoteConfig.load()
        let on = cfg?.hr_live ?? false
        let session = on && (cfg?.hr_session ?? false)
        let beats = session && (cfg?.beats_word ?? false)
        guard on != hrLive || session != hrSession || beats != beatsWord else { return }   // 0.8.43: a session flip alone also counts
        hrLive = on
        let wasSession = hrSession
        hrSession = session
        beatsWord = beats
        AppLog.log("hr live: \(on ? "on" : "off")\(hrSession ? " (session mode)" : "")")
        if !session, wasSession, let end = Data(hexString: Self.hrSessionEndFrame) {
            for u in units.values where u.record.entity == "scanwatch" && rawCommandRefusal(watch: u.record.entity, frames: end) == nil {
                send(u.record.id, [end])
            }
        }
        LiveUplink.hrLiveSession(on)
        if on { for u in units.values { u.hrLiveSentAt = .distantPast; u.hrLiveReplyAt = .distantPast; hrLiveService(u) } }
    }

    /// Send the next poll when due: 1 s after the last reply, or again if a poll has gone unanswered for 5 s.
    /// Called from every BLE event / housekeeping tick (the reply that wakes the app chains the next poll).
    private func hrLiveService(_ u: Unit) {
        guard hrLive, u.record.entity == "scanwatch", case .finished = u.service.progress(),
              !u.service.firmwarePushBusy(), !u.flashRunning,
              let frame = Data(hexString: hrSession ? Self.hrSessionFrame : Self.hrLiveFrame) else { return }
        let now = Date()
        let outstanding = u.hrLiveSentAt > u.hrLiveReplyAt
        if outstanding ? now.timeIntervalSince(u.hrLiveSentAt) < 5 : now.timeIntervalSince(u.hrLiveReplyAt) < 1 { return }
        if let why = rawCommandRefusal(watch: u.record.entity, frames: frame) {
            AppLog.log("hr live REFUSED: \(why)")
            u.hrLiveSentAt = now; u.hrLiveReplyAt = now
            return
        }
        u.hrLiveSentAt = now
        if hrSession, let beat = Data(hexString: beatsWord ? Self.beatsFrame : Self.beatFrame) { send(u.record.id, [frame, beat]) } else { send(u.record.id, [frame]) }
    }

    /// Recognise the reply (frame 01 | cmd 0x0100 | len | object 0x0110 len 6 | 7e 74 | i32) in one BLE chunk.
    private func hrLiveReply(_ u: Unit, _ bytes: Data) {
        let b = [UInt8](bytes)
        guard hrLive, u.record.entity == "scanwatch", b.count >= 15, b[0] == 1,
              (UInt16(b[1]) << 8 | UInt16(b[2])) & 0x3FFF == 0x0100 else { return }
        var i = 5
        while i + 10 <= b.count {
            if beatsWord, b[i] == 0x01, b[i + 1] == 0x10, b[i + 2] == 0x00, b[i + 3] == 0x06, b[i + 4] == 0x7e, b[i + 5] == 0x7b {
                let v = UInt32(b[i + 6]) << 24 | UInt32(b[i + 7]) << 16 | UInt32(b[i + 8]) << 8 | UInt32(b[i + 9])
                if v != 0 {
                    LiveUplink.beats(t: Int(v & 0x3fff), rr0: Int(v >> 14 & 63), rr1: Int(v >> 20 & 63), rr2: Int(v >> 26 & 63))
                }
                i += 10
                continue
            }
            if hrSession, b[i] == 0x01, b[i + 1] == 0x10, b[i + 2] == 0x00, b[i + 3] == 0x06, b[i + 4] == 0x7e, b[i + 5] == 0x7a {
                let v = UInt32(b[i + 6]) << 24 | UInt32(b[i + 7]) << 16 | UInt32(b[i + 8]) << 8 | UInt32(b[i + 9])
                let bpm = Float(bitPattern: v)
                if bpm.isFinite { LiveUplink.beat(bpm: Double(bpm)) }
                i += 10
                continue
            }
            if b[i] == 0x01, b[i + 1] == 0x10, b[i + 2] == 0x00, b[i + 3] == 0x06, b[i + 4] == 0x7e, b[i + 5] == 0x74 {
                let v = UInt32(b[i + 6]) << 24 | UInt32(b[i + 7]) << 16 | UInt32(b[i + 8]) << 8 | UInt32(b[i + 9])
                u.hrLiveReplyAt = Date()
                LiveUplink.hrLive(live: Int(v & 0xff), stored: Int(v >> 8 & 0xff), displayable: Int(v >> 16 & 1),
                                  mode: Int(v >> 17 & 3), age: Int(v >> 24 & 0xff))
                link.queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.hrLiveService(u) }
                return
            }
            i += 1
        }
    }

    // MARK: skin_poll (0.8.40): ScanWatch temperature word once a minute (firmware v3026+ report 0x75)

    /// WPP 2411 value 0x75. Reply {u16 0x7e75, i32}: temperature (u16, firmware units) | movement count last minute
    /// << 16 | (still minutes (6 bits) | on skin << 6 | worn << 7) << 24.
    private static let skinFrame = "01096b00050975000175"

    private func skinService(_ u: Unit) {
        guard u.record.entity == "scanwatch", RemoteConfig.load()?.skin_poll ?? false,
              case .finished = u.service.progress(), !u.service.firmwarePushBusy(), !u.flashRunning,
              let frame = Data(hexString: Self.skinFrame) else { return }
        let now = Date()
        guard now.timeIntervalSince(u.skinSentAt) >= 60 else { return }
        u.skinSentAt = now
        if rawCommandRefusal(watch: u.record.entity, frames: frame) != nil { return }
        send(u.record.id, [frame])
    }

    private func skinReply(_ u: Unit, _ bytes: Data) {
        let b = [UInt8](bytes)
        guard u.record.entity == "scanwatch", b.count >= 15, b[0] == 1,
              (UInt16(b[1]) << 8 | UInt16(b[2])) & 0x3FFF == 0x0100 else { return }
        var i = 5
        while i + 10 <= b.count {
            if b[i] == 0x01, b[i + 1] == 0x10, b[i + 2] == 0x00, b[i + 3] == 0x06, b[i + 4] == 0x7e, b[i + 5] == 0x75 {
                let v = UInt32(b[i + 6]) << 24 | UInt32(b[i + 7]) << 16 | UInt32(b[i + 8]) << 8 | UInt32(b[i + 9])
                LiveUplink.skin(temp: Int(v & 0xffff), zcm: Int(v >> 16 & 0xff), still: Int(v >> 24 & 0x3f),
                                skin: Int(v >> 30 & 1), worn: Int(v >> 31 & 1))
                return
            }
            i += 1
        }
    }

    /// Runs every 15 s while awake, and on every incoming frame in the background (iOS wakes us for BLE).
    private func housekeeping(_ u: Unit) {
        let now = Date()
        let s = u.service
        guard mayTalk(now) else { return }
        hrLiveService(u)   // every call (also on each incoming frame in the background): the poll watchdog
        skinService(u)
        if now.timeIntervalSince(u.lastTick) >= 30 {
            u.lastTick = now
            do { try s.tick() } catch { AppLog.log("\(u.record.entity) tick error: \(error)") }
            for line in s.unhandledObjects() { AppLog.log("\(u.record.entity) unhandled: \(line)") }
            declareZone(u)
            if !u.scanModeSet, (try? s.dropSleepFeatures(keep: RemoteConfig.load()?.keep_features ?? [])) != nil { u.scanModeSet = true }   // never worn in bed
            runExperiments(u)
            heartRateBurst(u)
            promptForTests(u)
            walkTracker(u)
            sendHeartRateLimits(u)
            rawCapture(u)
            runPolls(u)
            trackStillness(u)
            ecgSession(u, manual: false)
            if let m = RemoteConfig.load()?.dump_minutes { s.setDumpInterval(minutes: m) }
        }
        if now.timeIntervalSince(u.lastResync) >= 60 {
            u.lastResync = now
            do { try s.syncNow() } catch { AppLog.log("\(u.record.entity) sync error: \(error)") }
            AppLog.log("\(u.record.entity) progress \(s.progress())")
        }
        let day = ISO8601DateFormatter.string(from: now, timeZone: .current, formatOptions: [.withFullDate])
        if day != u.lastSnapshotDay {
            u.lastSnapshotDay = day
            u.raw.snapshotDatabase()
        }
        if case .finished = s.progress() {
            u.lastSync = now
            syncProfile(u, now)
            noticeWear(u)
            // The battery ask right after connecting lands before the handshake ends and is dropped: ask again here.
            if now.timeIntervalSince(u.lastBattery) >= 600 || (try? s.snapshot())?.battery == nil && now.timeIntervalSince(u.lastBattery) >= 60 {
                u.lastBattery = now
                do { try s.pollBattery() } catch { AppLog.log("\(u.record.entity) battery error: \(error)") }
            }
        }
    }

    /// Restore the user profile a reset wiped (height, weight, birth date), from the NUC's config.
    private func syncProfile(_ u: Unit, _ now: Date) {
        guard now.timeIntervalSince(u.lastProfileCheck) >= 600, let want = RemoteConfig.load()?.profile else { return }
        u.lastProfileCheck = now
        guard let held = (try? u.service.snapshot())?.user else {
            try? u.service.requestDeviceConfig()     // the watch reports its profile with its config
            u.lastProfileCheck = now.addingTimeInterval(-570)   // look again in 30 s, not 10 min
            return
        }
        let birth = want.birth_secs ?? held.birthSecs
        if held.weightGrams / 500 != want.weight_g / 500 || held.heightCm != want.height_cm || held.birthSecs != birth {
            do {
                try u.service.setUser(birthSecs: birth, weightGrams: want.weight_g, heightCm: want.height_cm, firstName: want.name ?? "")
                AppLog.log("\(u.record.entity) profile set: \(want.height_cm) cm, \(want.weight_g / 1000) kg\(want.birth_secs == nil ? ", birth unchanged" : "")")
            } catch { AppLog.log("\(u.record.entity) profile error: \(error)") }
        }
    }

    /// Put on after a break (no heart rate for 30+ minutes, then a reading): ask for a live reading right away.
    private func noticeWear(_ u: Unit) {
        guard let latest = (try? u.service.snapshot())?.latestHr?.atMs else { return }
        defer { u.lastHrMs = max(u.lastHrMs, latest) }
        guard u.lastHrMs > 0, latest > u.lastHrMs, latest - u.lastHrMs >= 30 * 60_000 else { return }
        AppLog.log("\(u.record.entity) put on after \((latest - u.lastHrMs) / 60_000) min: live heart-rate reading")
        do { try u.service.requestLiveHr() } catch { AppLog.log("\(u.record.entity) live HR error: \(error)") }
        if u.record.entity == "scanwatch" {
            AppLog.log("scanwatch put on: asking for an SpO2 reading")
            do { try u.service.requestMeasure(category: 3) } catch { AppLog.log("scanwatch SpO2 request error: \(error)") }
        }
    }

    /// Raw frames the NUC asked for in config.json, sent once each when the watch is synced and idle.
    private func runExperiments(_ u: Unit) {
        guard case .finished = u.service.progress(), let list = RemoteConfig.load()?.experiments else { return }
        let d = UserDefaults.standard
        var done = Set(d.stringArray(forKey: "experimentsDone") ?? [])
        for e in list where e.watch == u.record.entity && !done.contains(e.id) {
            if let action = e.action {
                AppLog.log("experiment \(e.id) -> \(u.record.entity): \(action)")
                if action == "ecg_session" {
                    ecgSession(u, manual: true)
                } else if action == "debug_dump" {
                    do { try u.service.startDebugDump() } catch { AppLog.log("debug dump error: \(error)") }
                } else if action == "flash_read" {
                    readFlash(u)
                } else if action == "flash_range" {
                    if let a = e.flash_addr, let l = e.flash_len {
                        DispatchQueue.global(qos: .utility).async {
                            self.link.queue.sync { try? u.service.spiFlashRead(addr: a, len: l) }
                            let started = Date()
                            while Date().timeIntervalSince(started) < 30 {
                                guard let p = u.service.spiFlashProgress() else { break }
                                if let err = p.error { AppLog.log("flash_range err \(err) @ \(String(format: "0x%x", a))"); return }
                                if p.done {
                                    if let d = u.service.spiFlashTake() {
                                        AppLog.log("flash_range \(String(format: "0x%x", a)) \(d.count)B: \(d.map { String(format: "%02x", $0) }.joined())")
                                    }
                                    return
                                }
                                Thread.sleep(forTimeInterval: 0.04)
                            }
                            AppLog.log("flash_range timeout @ \(String(format: "0x%x", a))")
                        }
                    }
                } else if action == "push_firmware" {
                    var image: Data? = nil
                    if let h = e.fw_hex { image = Data(hexString: h) }
                    else if let s = e.fw_url, let url = URL(string: s) { image = try? Data(contentsOf: url) }
                    if let image, !image.isEmpty {
                        let reboot = e.fw_reboot ?? false
                        AppLog.log("push_firmware -> \(u.record.entity): \(image.count) bytes, reboot=\(reboot)")
                        if e.fw_fast ?? false {
                            AppLog.log("push_firmware fast writes: \(link.setFastWrites(u.record.id, true) ? "on" : "not offered by this watch, normal speed")")
                        }
                        // wpp fw_guard refuses an image that is not this watch's own stock layout (wrong
                        // watch = bootloader/SoftDevice rewrite = brick), an odd ScanWatch version, or a
                        // missing confirm token, before anything is sent.
                        // Step 1: guard check + take the channel. Everything else to this watch is held back from
                        // here, so nothing is in flight when START goes out (11/26: screen commands sent 0.27 s
                        // before START cost the START reply and left the watch stuck in update mode).
                        do {
                            try u.service.prepareFirmwarePush(image: image, watch: u.record.entity, confirm: e.fw_confirm)
                            AppLog.log("push_firmware: channel held, START in 15 s")
                            let confirm = e.fw_confirm
                            link.queue.asyncAfter(deadline: .now() + 15) {
                                let writeBytes = self.link.writeSize(u.record.id)
                                AppLog.log("push_firmware pacing: \(writeBytes) B per write, 15 writes per watch ack")
                                do { try u.service.startFirmwarePush(image: image, fwType: 0, reboot: reboot,
                                                                     watch: u.record.entity, confirm: confirm,
                                                                     writeBytes: UInt32(writeBytes)) }
                                catch { AppLog.log("push_firmware REFUSED/error: \(error)"); return }
                                // The watch answers START after its ~12 s bank erase. No answer = it may be sitting in
                                // update mode with nothing coming: only a real Bluetooth disconnect frees it.
                                self.link.queue.asyncAfter(deadline: .now() + 45) {
                                    if u.service.firmwarePushBusy() && !u.service.firmwarePushStreaming() {
                                        AppLog.log("push_firmware: NO START REPLY after 45 s. If the watch shows the updating screen: Settings > Bluetooth off, 15 s, on")
                                    }
                                }
                            }
                        } catch { AppLog.log("push_firmware REFUSED/error: \(error)") }
                    } else {
                        AppLog.log("push_firmware: no image (fw_hex/fw_url missing or unreadable)")
                    }
                } else if action == "workout_start" {
                    // The NUC's X session (kodi_load): a workout for second-by-second heart rate + raw PPG for the
                    // whole session. Not a burst or a walk, so neither of those stops it; workout_stop does.
                    if liveWorkout((try? u.service.snapshot())?.activeWorkout) != nil {
                        AppLog.log("workout_start: a workout is already running")
                    } else {
                        do {
                            try u.service.startWorkout(activity: e.activity ?? 36)
                            try? u.service.setFeature(id: 54, windowMinutes: 240); try? u.service.setFeature(id: 55, windowMinutes: 240)
                            AppLog.log("workout_start: started (activity \(e.activity ?? 36))")
                        } catch { AppLog.log("workout_start error: \(error)") }
                    }
                } else if action == "workout_stop" {
                    try? u.service.setFeature(id: 54, windowMinutes: -1); try? u.service.setFeature(id: 55, windowMinutes: -1)
                    do { try u.service.stopWorkout(); AppLog.log("workout_stop: stopped") }
                    catch { AppLog.log("workout_stop error: \(error)") }
                    u.autoWalk = false
                }
            } else if let f = e.feature {
                do {
                    try u.service.setFeature(id: f, windowMinutes: e.window_minutes ?? 0)
                    AppLog.log("experiment \(e.id) -> \(u.record.entity): feature \(f) window \(e.window_minutes ?? 0) min")
                } catch { AppLog.log("experiment \(e.id) error: \(error)") }
            } else if let hex = e.hex, let bytes = Data(hexString: hex) {
                if let why = rawCommandRefusal(watch: u.record.entity, frames: bytes) {
                    AppLog.log("experiment \(e.id) REFUSED -> \(u.record.entity): \(why)")
                } else {
                    AppLog.log("experiment \(e.id) -> \(u.record.entity): \(hex)")
                    send(u.record.id, [bytes])
                    // Custom-screen uploads (CUSTO_SCREEN_SET 338 = 0x0152): the watch writes each image to flash and
                    // drops data that arrives faster than that; with 9 images a burst lost some (black screens 11/30).
                    if bytes.count > 3 && bytes[bytes.startIndex + 1] == 0x01 && bytes[bytes.startIndex + 2] == 0x52 {
                        Thread.sleep(forTimeInterval: 0.25)
                    }
                }
            } else { AppLog.log("experiment \(e.id): nothing to send"); }
            done.insert(e.id)
        }
        d.set(Array(done), forKey: "experimentsDone")
    }

    /// While the watch is worn, run a short workout every so often for second-by-second heart rate.
    /// Off unless config.json has hr_burst. The sessions are remembered so they never count as workouts.
    private func heartRateBurst(_ u: Unit) {
        let now = Date()
        // A burst outlives the app (an update, a relaunch): pick it back up so it still gets stopped.
        if u.burstStartedAt == nil, !u.autoWalk, let running = liveWorkout((try? u.service.snapshot())?.activeWorkout) {
            let bursts = UserDefaults.standard.array(forKey: "burstStarts") as? [Double] ?? []
            if bursts.contains(where: { abs($0 * 1000 - Double(running.startedAtMs)) < 120_000 }) {
                u.burstStartedAt = Date(timeIntervalSince1970: Double(running.startedAtMs) / 1000)
                AppLog.log("\(u.record.entity) picked up a running burst")
            }
        }
        if let started = u.burstStartedAt {
            guard let cfg = RemoteConfig.load()?.hr_burst,
                  now.timeIntervalSince(started) < Double(cfg.length_minutes * 60) else {
                do { try u.service.stopWorkout(); AppLog.log("\(u.record.entity) heart-rate burst stopped") }
                catch { AppLog.log("\(u.record.entity) burst stop error: \(error)") }
                u.burstStartedAt = nil
                return
            }
            return
        }
        guard let cfg = RemoteConfig.load()?.hr_burst, cfg.watch == u.record.entity,
              now.timeIntervalSince(u.lastBurst) >= Double(cfg.every_minutes * 60),
              // The last burst is remembered across restarts, so an update doesn't start a new one.
              now.timeIntervalSince1970 - ((UserDefaults.standard.array(forKey: "burstStarts") as? [Double])?.last ?? 0) >= Double(cfg.every_minutes * 60),
              let snap = try? u.service.snapshot(), liveWorkout(snap.activeWorkout) == nil,
              let hr = snap.latestHr, Int64(now.timeIntervalSince1970 * 1000) - hr.atMs < 20 * 60_000   // worn
        else { return }
        do {
            try u.service.startWorkout(activity: 36)
            u.burstStartedAt = now
            u.lastBurst = now
            var bursts = UserDefaults.standard.array(forKey: "burstStarts") as? [Double] ?? []
            bursts.append(now.timeIntervalSince1970)
            UserDefaults.standard.set(Array(bursts.suffix(500)), forKey: "burstStarts")
            AppLog.log("\(u.record.entity) heart-rate burst started (\(cfg.length_minutes) min)")
        } catch { AppLog.log("\(u.record.entity) burst start error: \(error)") }
    }

    /// Alerts the NUC queued (notify in config/remote), each id once.
    private func sendQueuedAlerts() {
        guard let list = RemoteConfig.load()?.notify, !list.isEmpty else { return }
        let d = UserDefaults.standard
        var done = Set(d.stringArray(forKey: "alertsDone") ?? [])
        for n in list where !done.contains(n.id) {
            notify(title: n.title, message: n.message, icon: n.icon, silent: n.silent ?? false)
            done.insert(n.id)
        }
        d.set(Array(done.suffix(1000)), forKey: "alertsDone")
    }

    /// On a day the ScanWatch is worn: one ECG reading, one retry, 3 prompts at most (oxygen is automatic).
    /// Only when it is on the wrist and you have been still, 9 am to 10 pm. The crown is set to the test first.
    private func promptForTests(_ u: Unit) {
        guard u.record.entity == "scanwatch", u.burstStartedAt == nil, case .finished = u.service.progress(),
              self.host.isListening(u.record.id) else { return }
        let now = Date(), cal = Calendar.current
        let hour = cal.component(.hour, from: now)
        guard hour >= 9, hour < 22 else { return }
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let dayStart = Int64(cal.startOfDay(for: now).timeIntervalSince1970 * 1000)
        guard let snap = try? u.service.snapshot(), liveWorkout(snap.activeWorkout) == nil, !snap.measuring,
              let hr = snap.latestHr, nowMs - hr.atMs < 30 * 60_000 else { return }          // on the wrist
        let recent = (try? u.service.activityWindows(fromMs: nowMs - 15 * 60_000, toMs: nowMs)) ?? []
        guard recent.reduce(0, { $0 + $1.steps }) < 20 else { return }                       // sitting still

        let d = UserDefaults.standard
        let day = ISO8601DateFormatter.string(from: now, timeZone: .current, formatOptions: [.withFullDate])
        let total = d.integer(forKey: "prompt-\(day)-total")
        guard total < 3, now.timeIntervalSince1970 - d.double(forKey: "prompt-\(day)-last") >= 3600 else { return }

        let ecgDone = ((try? u.service.ecgs()) ?? []).contains { $0.measuredAtMs >= dayStart }
        // Oxygen is captured automatically (feature-5 auto-bursts + on-wrist SpO2 request), so it is never
        // prompted — only ECG truly needs a manual crown hold. See drop_sleep_features / keep_features [5].
        let tests: [(name: String, label: String, shortcut: String, done: Bool)] = [
            ("ecg", "ECG", "010989000509a1000101", ecgDone),
        ]
        for t in tests where !t.done {
            let tries = d.integer(forKey: "prompt-\(day)-\(t.name)")
            let last = d.double(forKey: "prompt-\(day)-\(t.name)-last")
            guard tries < 2, now.timeIntervalSince1970 - last >= 4 * 3600, let frame = Data(hexString: t.shortcut) else { continue }
            send(u.record.id, [frame])
            notify(title: "Wrist", message: "Hold crown: \(t.label)", only: u.record.id)
            // Put the crown back on Jack's chosen long-press action (config crown_home, default 8 = Do Not Disturb,
            // 11/11) once the prompted test has had its chance.
            let home = RemoteConfig.load()?.crown_home ?? 8
            if let back = Data(hexString: String(format: "010989000509a10001%02x", home)) {
                link.queue.asyncAfter(deadline: .now() + 15 * 60) { self.send(u.record.id, [back]) }
            }
            d.set(tries + 1, forKey: "prompt-\(day)-\(t.name)")
            d.set(now.timeIntervalSince1970, forKey: "prompt-\(day)-\(t.name)-last")
            d.set(total + 1, forKey: "prompt-\(day)-total")
            d.set(now.timeIntervalSince1970, forKey: "prompt-\(day)-last")
            AppLog.log("prompt: \(t.label), try \(tries + 1) today")
            return
        }
    }

    /// ScanWatch alert slots: daytime AFib always; heart-rate limits and the move reminder when config has them.
    private func applyLocalAlerts(_ service: WatchService, _ entity: String) {
        guard entity == "scanwatch" else { return }
        let a = RemoteConfig.load()?.alerts
        let limits = a?.hr_low != nil && a?.hr_high != nil
        service.setLocalAlerts(afibDay: true, afibNight: false, inactivity: a?.move_reminder ?? false, hrHigh: limits, hrLow: limits)
    }

    /// Sitting = worn and the step counter hasn't moved for a while.
    private func trackStillness(_ u: Unit) {
        guard let count = (try? u.service.snapshot())?.steps?.count else { return }
        let c = Int64(count)
        if c != u.stepsSeen { u.stepsSeen = c; u.stepsStillSince = Date() }
    }

    private func isSitting(_ u: Unit, stillMinutes: Int) -> Bool {
        guard let snap = try? u.service.snapshot(), liveWorkout(snap.activeWorkout) == nil, u.burstStartedAt == nil,
              let hr = snap.latestHr, Int64(Date().timeIntervalSince1970 * 1000) - hr.atMs < 30 * 60_000 else { return false }
        return u.stepsSeen >= 0 && Date().timeIntervalSince(u.stepsStillSince) >= Double(stillMinutes) * 60
    }

    /// Hands-free ECG: long buzz ("finger on bezel"), a 5-step countdown with a short buzz each second,
    /// then the watch's factory ECG test streams a live 300 Hz ECG. Only while sitting.
    /// Config "ecg_session": {seconds, countdown, still_minutes, per_day, from_hour, to_hour, gap_hours}.
    private func ecgSession(_ u: Unit, manual: Bool) {
        guard u.record.entity == "scanwatch", !u.ecgSessionRunning, case .finished = u.service.progress() else { return }
        let cfg = RemoteConfig.load()?.ecg_session
        let seconds = cfg?.seconds ?? 15, countdown = cfg?.countdown ?? 5, still = cfg?.still_minutes ?? 10
        let d = UserDefaults.standard
        let now = Date()
        if !manual {
            let perDay = cfg?.per_day ?? 2
            let hour = Calendar.current.component(.hour, from: now)
            let day = ISO8601DateFormatter.string(from: now, timeZone: .current, formatOptions: [.withFullDate])
            guard perDay > 0, hour >= (cfg?.from_hour ?? 9), hour < (cfg?.to_hour ?? 22),
                  d.integer(forKey: "ecgSession-\(day)") < perDay,
                  now.timeIntervalSince1970 - d.double(forKey: "ecgSessionLast") >= Double(cfg?.gap_hours ?? 3) * 3600
            else { return }
            guard isSitting(u, stillMinutes: still) else { return }
            d.set(d.integer(forKey: "ecgSession-\(day)") + 1, forKey: "ecgSession-\(day)")
        } else if !isSitting(u, stillMinutes: 0) {
            // Asked for on purpose (X entrance): run it anyway. A live workout (a burst, an auto walk)
            // blocks the factory ECG, so stop it first; X starts its own session workout after the ECG.
            let snap = try? u.service.snapshot()
            let age = snap?.latestHr.map { (Int64(Date().timeIntervalSince1970 * 1000) - $0.atMs) / 60_000 }
            AppLog.log("ecg session: looked unworn (hr age \(age.map(String.init) ?? "none") min, workout \(liveWorkout(snap?.activeWorkout) != nil ? "live" : snap?.activeWorkout != nil ? "stale" : "none"), burst \(u.burstStartedAt != nil)); running anyway")
            if liveWorkout(snap?.activeWorkout) != nil || u.burstStartedAt != nil || u.autoWalk {
                if u.autoWalk { try? u.service.setFeature(id: 54, windowMinutes: -1); try? u.service.setFeature(id: 55, windowMinutes: -1) }
                do { try u.service.stopWorkout(); AppLog.log("ecg session: stopped the running workout first") }
                catch { AppLog.log("ecg session: workout stop error: \(error)") }
                u.burstStartedAt = nil
                u.autoWalk = false
            }
        }
        if manual {
            // Raw mode (features 54/55, the watch's "Research mode") locks the screen to the time: the countdown
            // would buzz unseen and the ECG record noise (11/12 12:03). Off first; the X session turns it back on.
            try? u.service.setFeature(id: 54, windowMinutes: -1); try? u.service.setFeature(id: 55, windowMinutes: -1)
        }
        d.set(now.timeIntervalSince1970, forKey: "ecgSessionLast")
        u.ecgSessionRunning = true
        AppLog.log("ecg session: start (\(manual ? "manual" : "auto"), \(seconds) s)")
        // The X entrance draws the trace live: ship frames every ~1.5 s until the recording is over.
        let fastFor = 3.5 + Double(countdown) + Double(seconds) + 10
        LiveUplink.fastUntil = now.addingTimeInterval(fastFor)
        LiveUplink.flush()
        for t in stride(from: 1.5, through: fastFor, by: 1.5) { link.queue.asyncAfter(deadline: .now() + t) { LiveUplink.flush() } }
        let q = link.queue
        // Alerts go to this watch only (the Steel HR stays quiet).
        let post: (String, String, NotificationCategory) -> UInt32 = { title, message, category in
            _ = self.host
            self.host.announceTo = u.record.id
            let id = u.service.postNotification(appId: "com.jdubz.wrist", title: title, subtitle: "", message: message, category: category, silent: false)
            self.host.announceTo = nil
            return id
        }
        let alert = post("ECG", "", .other)
        q.asyncAfter(deadline: .now() + 2.5) { u.service.dismissNotification(id: alert) }
        for step in 0..<countdown {
            q.asyncAfter(deadline: .now() + 3.5 + Double(step)) {
                let n = post("\(countdown - step)", "", .other)
                q.asyncAfter(deadline: .now() + 0.8) { u.service.dismissNotification(id: n) }
            }
        }
        q.asyncAfter(deadline: .now() + 3.5 + Double(countdown)) {
            let n = UInt32(seconds * 300)
            var frame = Data([0x01, 0x09, 0x79, 0x00, 0x08, 0x02, 0x06, 0x00, 0x04])
            frame.append(contentsOf: [UInt8(n >> 24 & 0xff), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)])
            self.send(u.record.id, [frame])
            AppLog.log("ecg session: recording \(seconds) s")
            q.asyncAfter(deadline: .now() + Double(seconds) + 5) { u.ecgSessionRunning = false }
        }
    }

    /// Recurring raw commands from the NUC (config "polls"): each sent every `every_minutes` while linked.
    private func runPolls(_ u: Unit) {
        guard case .finished = u.service.progress(), let polls = RemoteConfig.load()?.polls else { return }
        let d = UserDefaults.standard
        var last = d.dictionary(forKey: "pollLast") as? [String: Double] ?? [:]
        let now = Date().timeIntervalSince1970
        var frames: [Data] = []
        for p in polls where p.watch == u.record.entity {
            guard now - (last[p.id] ?? 0) >= Double(p.every_minutes) * 60, let f = Data(hexString: p.hex) else { continue }
            if let why = rawCommandRefusal(watch: u.record.entity, frames: f) {
                AppLog.log("poll \(p.id) REFUSED -> \(u.record.entity): \(why)")
                last[p.id] = now
                continue
            }
            frames.append(f)
            last[p.id] = now
        }
        guard !frames.isEmpty else { return }
        d.set(last, forKey: "pollLast")
        send(u.record.id, frames)
    }

    /// Raw accelerometer and light-sensor recording only while the watch is on the wrist.
    private func rawCapture(_ u: Unit) {
        guard u.record.entity == "scanwatch", case .finished = u.service.progress(),
              let hr = (try? u.service.snapshot())?.latestHr else { return }
        let worn = Int64(Date().timeIntervalSince1970 * 1000) - hr.atMs < 30 * 60_000
        if u.rawCaptureOn != worn { AppLog.log("scanwatch raw capture \(worn ? "on" : "off")") }
        u.rawCaptureOn = worn
        do { try u.service.setRawCapture(on: worn, mask: RemoteConfig.load()?.raw_mask) } catch { AppLog.log("raw capture error: \(error)") }
    }

    private func sendHeartRateLimits(_ u: Unit) {
        guard u.record.entity == "scanwatch", !u.limitsSent, case .finished = u.service.progress(),
              let a = RemoteConfig.load()?.alerts, let low = a.hr_low, let high = a.hr_high else { return }
        u.limitsSent = true
        do { try u.service.setHrThresholds(low: low, high: high); AppLog.log("heart-rate limits sent: \(low)-\(high)") }
        catch { AppLog.log("heart-rate limits error: \(error)") }
    }

    /// Start a workout when the step counter says you're walking, end it when you stop: second-by-second
    /// heart rate and a GPS route. Watches the live counter every 2 minutes; 60+ steps a minute counts as walking.
    private func walkTracker(_ u: Unit) {
        guard u.record.entity == "scanwatch", case .finished = u.service.progress() else { return }
        let now = Date()
        let snap = try? u.service.snapshot()
        let recording = (liveWorkout(snap?.activeWorkout) != nil && u.burstStartedAt == nil) || u.walkSince != nil
        KeepAlive.shared.setTracking(recording)
        // A walk outlives the app too.
        if !u.autoWalk, let running = liveWorkout(snap?.activeWorkout),
           abs(UserDefaults.standard.double(forKey: "autoWalkStart") * 1000 - Double(running.startedAtMs)) < 120_000 {
            u.autoWalk = true
        }
        guard now.timeIntervalSince(u.lastStepPoll) >= 120 else { return }
        u.lastStepPoll = now
        try? u.service.requestRefresh()
        guard let count = snap?.steps?.count else { return }
        defer { u.lastStepCount = count }
        guard let last = u.lastStepCount, count >= last else { return }
        let delta = count - last
        if delta >= 120 { u.movingPolls += 1; u.stillPolls = 0 }
        else if delta < 30 { u.stillPolls += 1; u.movingPolls = 0 }
        if u.autoWalk {
            guard u.stillPolls >= 2 else { return }
            try? u.service.setFeature(id: 54, windowMinutes: -1); try? u.service.setFeature(id: 55, windowMinutes: -1)
            do { try u.service.stopWorkout(); AppLog.log("walk ended") } catch { AppLog.log("walk stop error: \(error)") }
            u.autoWalk = false
        } else if let since = u.walkSince {
            // Silent walk (Jack 12/03: "track it as a walk but I don't want to see anything on watch or be notified").
            guard u.stillPolls >= 2 else { return }
            let end = now.addingTimeInterval(-240)          // the two still polls are not part of the walk
            let steps = Int(count) - Int(u.walkStartSteps), minutes = max(0, Int(end.timeIntervalSince(since) / 60))
            LiveUplink.walk(startedAt: since, endedAt: end, steps: steps)
            AppLog.log("walk ended: \(steps) steps, \(minutes) min")
            u.walkSince = nil
        } else if u.movingPolls >= 2, liveWorkout(snap?.activeWorkout) == nil, u.burstStartedAt == nil {
            // No watch workout, no raw mode: the watch shows and does nothing. Backdated to the first moving poll.
            u.walkSince = now.addingTimeInterval(-240); u.walkStartSteps = last >= 120 ? last - 120 : last
            AppLog.log("walk started (silent)")
        }
    }

    /// Read the watch's whole 8 MB flash, 16 KB at a time, into Documents/raw. Read-only; resumes if interrupted.
    private func readFlash(_ u: Unit) {
        guard !u.flashRunning else { return }
        u.flashRunning = true
        let block: UInt32 = 0x4000, size: UInt32 = 0x800000
        let url = Settings.documents.appendingPathComponent("raw/flash-\(u.record.entity).bin")
        DispatchQueue.global(qos: .utility).async {
            defer { u.flashRunning = false }
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            guard let out = try? FileHandle(forWritingTo: url) else { AppLog.log("flash: can't open file"); return }
            defer { try? out.close() }
            let have = UInt32((try? out.seekToEnd()) ?? 0)
            var offset = have / block * block
            try? out.seek(toOffset: UInt64(offset))
            AppLog.log("flash: reading from \(offset)")
            var failures = 0
            while offset < size {
                self.link.queue.sync { try? u.service.spiFlashRead(addr: offset, len: block) }
                let started = Date()
                var got: Data?
                while Date().timeIntervalSince(started) < 30 {
                    guard let p = u.service.spiFlashProgress() else { break }
                    if let e = p.error { AppLog.log("flash: watch refused at \(offset) (\(e))"); return }
                    if p.done { got = u.service.spiFlashTake(); break }
                    Thread.sleep(forTimeInterval: 0.04)
                }
                guard let data = got, data.count == Int(block) else {
                    failures += 1
                    if failures > 20 { AppLog.log("flash: gave up at \(offset)"); return }
                    Thread.sleep(forTimeInterval: 5)
                    continue
                }
                failures = 0
                try? out.write(contentsOf: data)
                offset += block
                if offset % 0x100000 == 0 { AppLog.log("flash: \(offset / 0x100000) MB") }
            }
            AppLog.log("flash: done")
        }
    }

    func screens(_ id: UUID) -> [WatchScreen] { link.queue.sync { units[id]?.service.screens() ?? [] } }
    func loadScreens(_ id: UUID) { with(id) { try? $0.service.requestScreens() } }
    func setScreens(_ id: UUID, _ order: [UInt8]) {
        with(id) { u in
            do { try u.service.setScreens(ids: Data(order)); AppLog.log("screens set: \(order)") }
            catch { AppLog.log("screens error: \(error)") }
        }
    }

    private func declareZone(_ u: Unit) {
        let tz = TimeZone.current
        let offset = Int32(tz.secondsFromGMT())
        guard offset != u.lastZoneOffset else { return }
        var change: DstChange?
        if let next = tz.nextDaylightSavingTimeTransition {
            change = DstChange(atMs: Int64(next.timeIntervalSince1970 * 1000),
                               gmtOffsetSeconds: Int32(tz.secondsFromGMT(for: next.addingTimeInterval(1))))
        }
        if (try? u.service.setZone(gmtOffset: offset, nextChange: change)) != nil { u.lastZoneOffset = offset }
    }

    /// Call on the BLE queue.
    private func publish() {
        let start = Int64(Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 * 1000)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        var list: [Card] = Settings.watches.compactMap { record in
            guard let u = units[record.id] else { return nil }
            return Card(id: record.id, name: record.name, state: link.state(record.id),
                        snapshot: try? u.service.snapshot(),
                        hrToday: (try? u.service.hrSeries(fromMs: start, toMs: nowMs, maxPoints: 300)) ?? [],
                        lastSync: u.lastSync)
        }
        list.sort { $0.name < $1.name }
        ui { self.cards = list }
    }

    // MARK: actions from the UI

    private func with(_ id: UUID?, _ body: @escaping (Unit) -> Void) {
        let target = id ?? current?.id     // read UI state on the main thread
        link.queue.async {
            guard let id = target, let u = self.units[id] else { return }
            body(u)
            self.publish()
        }
    }

    /// An alert to every watch listening, through Wrist's own Bluetooth alert service.
    func notify(title: String, message: String, icon: String? = nil, silent: Bool = false, only watch: UUID? = nil) {
        link.queue.async {
            _ = self.host
            guard let u = self.ancsUnit else { return }
            // Picture alerts (0.8.10): the watch only shows apps it has enabled, so a new app id was received but never
            // displayed (0.8.9). Keep Wrist's own id and clear the watch's notification-icon cache (CACHE_INVALIDATE 2410,
            // type 1) so it asks for Wrist's icon again; WatchRasterizer answers with this alert's picture.
            let appId = "com.jdubz.wrist"
            var picture: UIImage? = nil
            if let icon, let url = URL(string: icon), let data = try? Data(contentsOf: url) { picture = UIImage(data: data) }
            if picture != nil || WatchRasterizer.pictures[appId] != nil {
                WatchRasterizer.pictures[appId] = picture
                if let frame = Data(hexString: "01096a0005096800010" + "1") { self.send(u.record.id, [frame]) }
            }
            self.host.announceTo = watch
            let id = u.service.postNotification(appId: appId, title: title, subtitle: "", message: message, category: .other, silent: silent)
            self.host.announceTo = nil
            AppLog.log("alert \(id) posted; \(self.host.listeners) watch(es) listening")
        }
    }

    func handsStart(_ id: UUID) { with(id) { try? $0.service.handsCalibrationStart() } }
    func handsMove(_ id: UUID, hand: UInt8, steps: Int16) { with(id) { try? $0.service.handsMove(hand: hand, steps: steps) } }
    func handsStop(_ id: UUID) { with(id) { try? $0.service.handsCalibrationStop() } }

    func syncNow() { with(nil) { try? $0.service.syncNow() } }

    func setAllDayScan(_ on: Bool) {
        Settings.allDayScan = on
        link.queue.async {
            for u in self.units.values where u.record.entity == "scanwatch" {
                _ = on; try? u.service.dropSleepFeatures(keep: RemoteConfig.load()?.keep_features ?? [])
            }
        }
    }

    func setNotifications(_ id: UUID, _ on: Bool) { with(id) { try? $0.service.setNotifications(enabled: on) } }

    func healthFeatures(_ id: UUID) -> [HealthFeature] {
        link.queue.sync { units[id]?.service.healthFeatures() ?? [] }
    }

    func setHealthFeature(_ id: UUID, _ feature: UInt16, _ on: Bool) {
        with(id) { try? $0.service.setHealthFeature(id: feature, enabled: on) }
    }

    // MARK: WatchLinkDelegate (BLE queue)

    func linkReady(_ id: UUID) {
        if let pairer, id == pairingId {
            AppLog.log("link ready (pairing)")
            pairer.onConnected(); pairingProgressed(); return
        }
        guard let u = units[id] else { return }
        AppLog.log("\(u.record.entity) link ready")
        applyLocalAlerts(u.service, u.record.entity)
        do { try u.service.onConnected() } catch { AppLog.log("\(u.record.entity) onConnected error: \(error)") }
        u.lastZoneOffset = nil
        u.hrLiveSentAt = .distantPast; u.hrLiveReplyAt = .distantPast
        declareZone(u)
        try? u.service.pollBattery()
        publish()
    }

    func linkBytes(_ id: UUID, _ bytes: Data) {
        if let pairer, id == pairingId {
            pairingRaw.fromWatch(bytes)
            pairer.onBytes(bytes: bytes); pairingProgressed(); return
        }
        guard let u = units[id] else { return }
        u.raw.fromWatch(bytes)
        hrLiveReply(u, bytes)
        skinReply(u, bytes)
        do { try u.service.onBytes(bytes: bytes, receivedAtMs: Int64(Date().timeIntervalSince1970 * 1000)) }
        catch { AppLog.log("\(u.record.entity) onBytes error: \(error)") }
        let now = Date()
        if now.timeIntervalSince(u.lastBytesAt) >= 60, u.lastBytesAt != .distantPast {
            AppLog.log("\(u.record.entity) spoke after \(Int(now.timeIntervalSince(u.lastBytesAt))) s quiet")
        }
        u.lastBytesAt = now
        housekeeping(u)
        // Sleep mode: the timers are stopped while suspended, so a watch wake also runs the shared round.
        if sleeping, now.timeIntervalSince(lastAll) >= 30 { housekeepingAll() }
    }

    func linkDisconnected(_ id: UUID) {
        if id == pairingId { pairer?.onDisconnected() }
        if let u = units[id] {
            AppLog.log("\(u.record.entity) link down")
            u.service.onDisconnected()
        }
        publish()
    }

    func linkDiscovered(_ id: UUID, name: String, rssi: Int) {
        AppLog.log("found \(name) rssi \(rssi)")
        ui {
            self.found.removeAll { $0.id == id }
            self.found.append(Found(id: id, name: name, rssi: rssi))
            self.found.sort { $0.rssi > $1.rssi }
        }
    }

    // MARK: callbacks from the core

    /// App-originated frames (polls, experiments, shortcuts, ECG...). Dropped while a firmware push is
    /// streaming to that watch: in update mode the watch writes every received byte into the flash bank,
    /// so a poll sent mid-push lands inside the image (11/26: corrupted bank B on the ScanWatch).
    fileprivate func send(_ id: UUID, _ frames: [Data]) {
        if let u = units[id], u.service.firmwarePushBusy() {
            AppLog.log("\(u.record.entity): \(frames.count) frame(s) held back, firmware push in progress")
            return
        }
        sendCore(id, frames)
    }
    /// Frames from the Rust core, which gates itself during a push (only the push's own bytes pass).
    fileprivate func sendCore(_ id: UUID, _ frames: [Data]) {
        if id == pairingId { frames.forEach(pairingRaw.toWatch) } else if let u = units[id] { frames.forEach(u.raw.toWatch) }
        link.write(id, frames)
    }
    fileprivate func coreChanged() { link.queue.async { self.publish() } }
    fileprivate func coreWantsReconnect(_ id: UUID) { link.drop(id) }

    private func ui(_ block: @escaping () -> Void) { DispatchQueue.main.async(execute: block) }
}

extension Data {
    init?(hexString: String) {
        let clean = hexString.replacingOccurrences(of: " ", with: "")
        guard clean.count % 2 == 0 else { return nil }
        var out = Data(capacity: clean.count / 2)
        var i = clean.startIndex
        while i < clean.endIndex {
            let j = clean.index(i, offsetBy: 2)
            guard let b = UInt8(clean[i..<j], radix: 16) else { return nil }
            out.append(b); i = j
        }
        self = out
    }
}

private final class ServiceTransport: Transport {
    weak var owner: WatchController?
    let id: UUID
    init(_ owner: WatchController, _ id: UUID) { self.owner = owner; self.id = id }
    func write(frames: [Data]) { owner?.sendCore(id, frames) }
    func changed() { owner?.coreChanged() }
    func reconnect() { owner?.coreWantsReconnect(id) }
}

private final class PairTransport: Transport {
    weak var owner: WatchController?
    init(_ owner: WatchController) { self.owner = owner }
    // Called by the core from inside a BLE-queue call, so pairingId is safe to read here.
    func write(frames: [Data]) {
        guard let owner, let id = owner.pairingId else { return }
        owner.sendCore(id, frames)
    }
    func changed() {}
    func reconnect() {}
}

private final class HostedAncs: AncsLink {
    let host: AncsHost
    init(_ host: AncsHost) { self.host = host }
    func announce(bytes: Data) { host.announce(bytes) }
    func attributes(bytes: Data) { host.attributes(bytes) }
}
