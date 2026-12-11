import CoreLocation
import Foundation
import UIKit

/// Keeps Wrist running in the background: iOS doesn't suspend an app that is receiving location
/// updates. Coarse accuracy (cell / Wi-Fi) normally; real GPS only while a workout records a route.
final class KeepAlive: NSObject, CLLocationManagerDelegate {
    static let shared = KeepAlive()
    private let manager = CLLocationManager()
    private var tracking = false
    /// Each fix while a workout is recording a route. Coarse the rest of the time.
    var onFix: ((CLLocation) -> Void)?

    /// Real GPS during a workout, coarse otherwise. Call from any thread.
    func setTracking(_ on: Bool) {
        DispatchQueue.main.async {
            guard on != self.tracking else { return }
            self.tracking = on
            self.manager.desiredAccuracy = on ? kCLLocationAccuracyBest : kCLLocationAccuracyThreeKilometers
            AppLog.log("keep-alive: route tracking \(on ? "on" : "off")")
        }
    }

    private var running = true
    /// iOS 17 background activity session (0.8.47): while held, the app may restart location updates from the
    /// background. Without it, a keep-alive stopped by sleep mode never really came back (12/10 night: logged "on",
    /// but iOS kept the app suspended). It can only be created while the app is in front, so it is taken at every launch
    /// and every time the app is opened, and simply held.
    private var session: CLBackgroundActivitySession?
    private var awaitingFix = false
    /// The session (and the blue arrow it puts in the Dynamic Island) is only wanted while something live runs (0.8.49).
    private var sessionWanted = true
    func holdSession() {
        DispatchQueue.main.async {
            guard self.sessionWanted, self.session == nil else { return }
            self.session = CLBackgroundActivitySession()
            AppLog.log("keep-alive: background activity session held (app \(UIApplication.shared.applicationState == .active ? "in front" : "in background"))")
        }
    }
    /// Called from sleep mode with "is a watch on the wrist (or something live running)". Any thread.
    func setSessionWanted(_ on: Bool) {
        DispatchQueue.main.async {
            guard on != self.sessionWanted else { return }
            self.sessionWanted = on
            if on {
                AppLog.log("keep-alive: something live, taking the background activity session")
                self.holdSession()
            } else {
                self.session?.invalidate()
                self.session = nil
                AppLog.log("keep-alive: nothing live, background activity session released")
            }
        }
    }
    /// Sleep mode (0.8.45): stop the location session so iOS can suspend the app, or start it again. Any thread.
    func setRunning(_ on: Bool) {
        DispatchQueue.main.async {
            guard on != self.running else { return }
            self.running = on
            if on { self.awaitingFix = true; self.manager.startUpdatingLocation() } else { self.manager.stopUpdatingLocation() }
            AppLog.log("keep-alive: \(on ? "on" : "off (sleep mode)")")
        }
    }

    func start() {
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = false
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestAlwaysAuthorization()
        case .authorizedWhenInUse: manager.requestAlwaysAuthorization(); manager.startUpdatingLocation()
        case .authorizedAlways: manager.startUpdatingLocation()
        default: AppLog.log("keep-alive: location not allowed")
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        AppLog.log("keep-alive: location permission \(manager.authorizationStatus.rawValue)")
        if running, manager.authorizationStatus == .authorizedAlways || manager.authorizationStatus == .authorizedWhenInUse {
            manager.startUpdatingLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        if awaitingFix { awaitingFix = false; AppLog.log("keep-alive: fixes flowing again (session \(session == nil ? "missing" : "held"))") }
        guard tracking else { return }
        locations.forEach { onFix?($0) }
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        AppLog.log("keep-alive: location error \(error.localizedDescription)")
    }
}

/// Every 3 s while running (X waits on these), fetch the NUC's command file (commands_url in config.json) and save it as
/// Documents/remote.json, which RemoteConfig merges in. Commands then reach the watch within a minute.
final class CommandPoller {
    static let shared = CommandPoller()
    private var timer: Timer?
    private var last = ""
    private var lastPoll = Date.distantPast
    /// Called (on any thread) when the command file changed, so new experiments run at once, not on the next tick.
    var onChange: (() -> Void)?

    /// Also called from BLE-driven housekeeping: in the background iOS stops the timer but keeps waking us for the watch.
    func pollIfDue() {
        if Date().timeIntervalSince(lastPoll) >= minGap { poll() }
    }
    /// Seconds between fetches: 3 normally, 60 while sleep mode is asleep (0.8.49). Main thread.
    var minGap: TimeInterval = 3

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.pollIfDue() }
        poll()
    }

    func poll() {
        lastPoll = Date()
        guard let s = RemoteConfig.loadBase()?.commands_url, let url = URL(string: s) else { return }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = "GET"
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            guard (resp as? HTTPURLResponse)?.statusCode == 200, let data,
                  (try? JSONSerialization.jsonObject(with: data)) != nil else { return }
            let text = String(decoding: data, as: UTF8.self)
            guard text != self.last else { return }
            self.last = text
            try? data.write(to: Settings.documents.appendingPathComponent("remote.json"))
            AppLog.log("commands updated from NUC (\(data.count) bytes)")
            self.onChange?()
        }.resume()
    }
}
