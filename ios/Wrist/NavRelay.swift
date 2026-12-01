import Foundation
import Security

/// Turn-by-turn on the ScanWatch (Jack 12/01). The Trip app writes the next turn to a shared keychain item
/// (every FlareStore app carries keychain group ZLYC2CX95C.*): JSON {"k": kind, "d": distance, "s": street, "t": unix}.
/// Once a second this reads it and, when it changed (or every 5 s so the watch's 30 s timeout never runs out), sends
/// the watch firmware (v2996+) a CUSTO_SCREEN_SET frame with content id 1099 and text "k|d|s". The firmware catches
/// that id before its screen store (nothing else on the watch changes) and the time screen shows the arrow, the
/// distance counting down and the street. Stale or "E" ends it ("E" sent once).
final class NavRelay {
    static let shared = NavRelay()
    private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "jdubz.watchnav",
                                               kSecAttrAccount as String: "next", kSecAttrAccessGroup as String: "ZLYC2CX95C.jdubz.shared",
                                               kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
    private var lastText = ""
    private var lastSent = Date.distantPast
    private var active = false
    var send: (Data) -> Void = { _ in }

    /// Next frame to send, or nil. Called once a second.
    func tick() {
        guard RemoteConfig.load()?.nav_watch == true else { return }
        var out: CFTypeRef?
        guard SecItemCopyMatching(Self.query as CFDictionary, &out) == errSecSuccess, let data = out as? Data,
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let k = o["k"] as? String, let t = o["t"] as? Double else { end(); return }
        let fresh = Date().timeIntervalSince1970 - t < 25
        if !fresh || k == "E" { end(); return }
        let text = "\(k)|\(o["d"] as? String ?? "")|\(o["s"] as? String ?? "")"
        if text == lastText && Date().timeIntervalSince(lastSent) < 5 { return }
        if !active { AppLog.log("nav: route active on the watch") }
        active = true; lastText = text; lastSent = Date()
        send(Self.frame(text))
    }

    private func end() {
        guard active else { return }
        active = false; lastText = ""
        AppLog.log("nav: route ended")
        send(Self.frame("E"))
    }

    static func frame(_ text: String) -> Data {
        let msg = Array(text.uppercased().utf8.filter { $0 < 0x80 }.prefix(47))
        let now = UInt32(Date().timeIntervalSince1970)
        var meta = Data()
        func u32(_ v: UInt32) { meta.append(contentsOf: [UInt8(v >> 24), UInt8(v >> 16 & 0xff), UInt8(v >> 8 & 0xff), UInt8(v & 0xff)]) }
        u32(0); u32(now - 60); u32(now + 600); u32(1099)
        meta.append(0); meta.append(UInt8(msg.count)); meta.append(contentsOf: msg)
        var obj = Data([0x01, 0x48, UInt8(meta.count >> 8), UInt8(meta.count & 0xff)]); obj.append(meta)
        var f = Data([0x01, 0x01, 0x52, UInt8(obj.count >> 8), UInt8(obj.count & 0xff)]); f.append(obj)
        return f
    }
}
