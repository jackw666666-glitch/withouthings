import Foundation

/// Everything the app remembers. Pairing identity lives in UserDefaults; InfluxDB settings come from
/// Documents/config.json, which the NUC drops in over the house_arrest file service (no typing on the phone).
enum Settings {
    private static let d = UserDefaults.standard

    static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    /// Every paired watch. A watch's database and raw log are named after its `entity`.
    static var watches: [WatchRecord] {
        get {
            if let data = d.data(forKey: "watches"), let list = try? JSONDecoder().decode([WatchRecord].self, from: data) {
                return list
            }
            // v0.1 kept a single watch in loose keys: carry it over.
            if let mac = d.string(forKey: "mac"), let secret = d.string(forKey: "secret"),
               let id = d.string(forKey: "peripheral").flatMap(UUID.init(uuidString:)) {
                let name = d.string(forKey: "watchName") ?? "ScanWatch"
                let migrated = [WatchRecord(id: id, mac: mac, secret: secret, name: name,
                                            entity: WatchRecord.entity(for: name), db: "wpp.sqlite")]
                self.watches = migrated
                return migrated
            }
            return []
        }
        set { d.set(try? JSONEncoder().encode(newValue), forKey: "watches") }
    }

    static func save(_ watch: WatchRecord) {
        var list = watches.filter { $0.id != watch.id && $0.mac != watch.mac }
        list.append(watch)
        watches = list
    }

    static func remove(_ id: UUID) { watches = watches.filter { $0.id != id } }

    /// Withings protocol account id: random, chosen once.
    static var accountId: UInt32 {
        let stored = d.integer(forKey: "accountId")
        if stored != 0 { return UInt32(stored) }
        let fresh = UInt32.random(in: 1...UInt32(Int32.max))
        d.set(Int(fresh), forKey: "accountId")
        return fresh
    }

    static func newSecret() -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<32).map { _ in alphabet.randomElement()! })
    }

    static var allDayScan: Bool {
        get { d.object(forKey: "allDayScan") as? Bool ?? true }   // on unless turned off
        set { d.set(newValue, forKey: "allDayScan") }
    }

    static var influxWatermarkMs: Int64 {
        get { Int64(d.double(forKey: "influxWatermark")) }
        set { d.set(Double(newValue), forKey: "influxWatermark") }
    }
}

struct WatchRecord: Codable, Identifiable, Equatable {
    var id: UUID          // CoreBluetooth peripheral identifier
    var mac: String
    var secret: String
    var name: String
    var entity: String    // InfluxDB entity_id for this watch's battery: "scanwatch" / "steelhr"
    var db: String        // database file in Documents

    var dbURL: URL { Settings.documents.appendingPathComponent(db) }

    static func entity(for name: String) -> String {
        let n = name.lowercased()
        if n.contains("steel") || n.contains("activit") { return "steelhr" }
        return "scanwatch"
    }
}

/// Documents/config.json (written by the NUC):
/// {"influx_url": "http://<nuc>:8086", "influx_org": "<org>", "influx_bucket": "home_assistant",
///  "influx_token": "...", "entity": "scanwatch"}
struct RemoteConfig: Decodable {
    var influx_url: String
    var influx_org: String
    var influx_bucket: String
    var influx_token: String
    var entity: String?
    /// Basal kcal/day the Withings cloud added to active calories (total = active + bmr).
    var bmr_kcal: Double?
    /// The watch's user profile (a reset wipes it; calories and distance depend on it).
    var profile: Profile?
    /// One-off raw frames to send a watch (hex, already framed), run once each by id. Replies land in the raw log.
    var experiments: [Experiment]?

    struct Experiment: Decodable {
        var id: String
        var watch: String
        var hex: String?
        /// Instead of bytes: "debug_dump" or "flash_read".
        var action: String?
        /// Feature experiment instead of raw bytes: window_minutes < 0 off, 0 permanent, > 0 from now.
        var feature: UInt16?
        var window_minutes: Int32?
        /// workout_start: the watch activity id (default 36).
        var activity: UInt32?
        /// Firmware push (action "push_firmware"): the image as hex (small tests) or a URL to fetch it.
        var fw_hex: String?
        var fw_url: String?
        /// Send reboot-to-update after the image streams (default false = transfer only, no reboot).
        var fw_reboot: Bool?
        /// Stream the image with unconfirmed writes (much faster if the watch keeps up; a garbled image just fails CRC).
        var fw_fast: Bool?
        /// Confirm token the push must carry (`scanwatch-<appl crc>`; see wpp fw_guard).
        var fw_confirm: String?
        /// Targeted flash read (action "flash_range"): read `flash_len` bytes at `flash_addr`, logged as hex.
        var flash_addr: UInt32?
        var flash_len: UInt32?
    }
    /// Feature ids the "never in bed" cleanup must leave alone (an experiment is using them).
    var keep_features: [UInt16]?
    /// Short workouts while worn, for a burst of second-by-second heart rate.
    var hr_burst: HrBurst?
    /// The NUC file Wrist polls every minute (commands that should arrive fast).
    var commands_url: String?
    /// The watch's own alerts: heart-rate limits and the move reminder.
    var alerts: Alerts?
    /// Which raw sensors the watch records (debug mask bits); nil = the default set.
    var raw_mask: UInt32?
    /// Raw commands repeated on a schedule.
    var polls: [Poll]?
    /// Minutes between automatic debug dumps (default 5).
    var dump_minutes: UInt32?
    var live_raw: Bool?
    /// X session: poll the ScanWatch's live heart-rate word once a second (NUC config hr_live, 0.8.38).
    var hr_live: Bool?
    /// hr_live uses the firmware's X session mode (v3028+ only, 0.8.41).
    var hr_session: Bool?
    /// Session polls use the every-beat word 0x7b (firmware v3030+ only, 0.8.44).
    var beats_word: Bool?
    /// Poll the ScanWatch temperature word once a minute (firmware v3026+, 0.8.40).
    /// Sleep mode (0.8.45): no all-day keep-alive. iOS suspends the app and the watches wake it over Bluetooth;
    /// it stays awake only for an X session, a workout, a walk, an ECG or a firmware push.
    var sleep_mode: Bool?
    /// Sleep mode: seconds between uploads of the live log while nothing is live (default 900).
    var upload_seconds: Int?
    var skin_poll: Bool?
    /// Stream the raw dumps of these watches only (entity names, e.g. ["steelhr"]); live_raw = every watch.
    var live_raw_watches: [String]?
    /// Watch firmware takes turn-by-turn frames (content id 1099, fw v2996+). Older firmware would treat that frame as a
    /// new screen upload and WIPE the custom screens, so the relay stays off until the NUC sets this.
    var nav_watch: Bool?
    var crown_home: Int?
    /// Hands-free ECG sessions (see WatchController.ecgSession).
    var ecg_session: EcgSession?

    struct EcgSession: Decodable {
        var seconds: Int?
        var countdown: Int?
        var still_minutes: Int?
        var per_day: Int?
        var from_hour: Int?
        var to_hour: Int?
        var gap_hours: Double?
    }

    struct Poll: Decodable {
        var id: String
        var watch: String
        var hex: String
        var every_minutes: Int
    }

    struct Alerts: Decodable {
        var hr_low: UInt8?
        var hr_high: UInt8?
        var move_reminder: Bool?
    }
    /// One-off alerts to show on the watches, each id once.
    var notify: [Notify]?

    struct Notify: Decodable {
        var id: String
        var title: String
        var message: String
        /// Optional picture (PNG URL, white-on-transparent works best) shown as the alert's icon on the watch.
        var icon: String?
        /// true = ANCS silent flag: shown without vibrating.
        var silent: Bool?
    }

    struct HrBurst: Decodable {
        var watch: String
        var every_minutes: Int
        var length_minutes: Int
    }

    struct Profile: Decodable {
        var birth_secs: Int64?
        var weight_g: UInt32
        var height_cm: UInt32
        var name: String?
    }

    /// config.json alone (pushed by the NUC over the cable/Wi-Fi file service).
    static func loadBase() -> RemoteConfig? {
        let url = Settings.documents.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(RemoteConfig.self, from: data)
    }

    /// config.json with the polled remote.json on top: its experiments and alerts are added,
    /// its keep_features / hr_burst win.
    static func load() -> RemoteConfig? {
        guard var base = loadBase() else { return nil }
        let url = Settings.documents.appendingPathComponent("remote.json")
        guard let data = try? Data(contentsOf: url), let remote = try? JSONDecoder().decode(Remote.self, from: data) else { return base }
        base.experiments = (base.experiments ?? []) + (remote.experiments ?? [])
        base.notify = (base.notify ?? []) + (remote.notify ?? [])
        if let k = remote.keep_features { base.keep_features = k }
        if let h = remote.hr_burst { base.hr_burst = h }
        if let a = remote.alerts { base.alerts = a }
        if let m = remote.raw_mask { base.raw_mask = m }
        if let p = remote.polls { base.polls = p }
        if let m = remote.dump_minutes { base.dump_minutes = m }
        if let v = remote.live_raw { base.live_raw = v }
        if let v = remote.hr_live { base.hr_live = v }
        if let v = remote.hr_session { base.hr_session = v }
        if let v = remote.beats_word { base.beats_word = v }
        if let v = remote.skin_poll { base.skin_poll = v }
        if let v = remote.sleep_mode { base.sleep_mode = v }
        if let v = remote.upload_seconds { base.upload_seconds = v }
        if let v = remote.live_raw_watches { base.live_raw_watches = v }
        if let v = remote.nav_watch { base.nav_watch = v }
        if let c = remote.crown_home { base.crown_home = c }
        if let e = remote.ecg_session { base.ecg_session = e }
        return base
    }

    /// What the polled file may carry.
    struct Remote: Decodable {
        var experiments: [Experiment]?
        var notify: [Notify]?
        var keep_features: [UInt16]?
        var hr_burst: HrBurst?
        var alerts: Alerts?
        var raw_mask: UInt32?
        var polls: [Poll]?
        var dump_minutes: UInt32?
        var live_raw: Bool?
        var hr_live: Bool?
        var hr_session: Bool?
        var beats_word: Bool?
        var skin_poll: Bool?
        var sleep_mode: Bool?
        var upload_seconds: Int?
        var live_raw_watches: [String]?
        var nav_watch: Bool?
        /// Crown long-press action the app returns to after a test prompt (1 ECG, 2 SpO2, ... 8 Do Not Disturb).
        var crown_home: Int?
        var ecg_session: EcgSession?
    }
}
