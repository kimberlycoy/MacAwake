//
//  MacAwakeApp.swift
//  MacAwake
//  Copyright (C) 2026 Kimberly Coy
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Menu bar app: shows temperature and battery, toggles wake mode (stay
//  awake with the lid closed), puts the Mac to sleep, and sends alerts. The
//  same controls are served to an iPhone web app over Tailscale.
//

import SwiftUI
import ServiceManagement

struct AlertSettings: Codable, Equatable {
    var cpuAlertF: Double = 176
    var batteryTempAlertF: Double = 113
    var lowBattery: Int = 20
    var criticalBattery: Int = 10
    var autoWakeOff: Bool = true
}

private struct PendingAlert {
    let title: String
    let body: String
    let tag: String
    let created: Date
}

@MainActor
final class AppModel: ObservableObject {

    static let localPort: UInt16 = 8788

    @Published private(set) var reading = Sensors.read()
    @Published private(set) var wakeMode = PowerControl.isWakeModeOn()
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published private(set) var phoneURL: String?
    @Published private(set) var deviceCount = 0
    @Published private(set) var problem: String?
    @Published private(set) var apps: [AppState] = []
    @Published var settings: AlertSettings {
        didSet {
            if let data = try? JSONEncoder().encode(settings) {
                UserDefaults.standard.set(data, forKey: "settings")
            }
            if settings != oldValue {
                Log.write("settings", "\(describe(settings))")
            }
        }
    }

    private let push = WebPush()
    private let server = HTTPServer()
    private let launcher = AppLauncher()
    private var owner: Tailscale.Identity?
    private var timer: Timer?
    private var lastAlert: [String: Date] = [:]
    private var pending: [PendingAlert] = []
    private var canChangeWake = true

    /// Wake mode is on unless you turn it off. Saved, so it survives restarts.
    private var wakeDesired: Bool {
        get { UserDefaults.standard.object(forKey: "wakeDesired") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "wakeDesired") }
    }
    /// A temporary reason not to enforce wake mode ("sleep now", "safety").
    /// Cleared when the Mac wakes or the safety condition clears.
    private var hold: String?
    private var lastLogged: (wake: Bool, lid: Bool, ac: Bool, charging: Bool)?
    private var ticks = 0
    private var lastStatusLog = Date.distantPast

    static let cpuChoices: [Double] = [140, 150, 160, 176, 185, 194, 203]
    static let batteryTempChoices: [Double] = [100, 104, 108, 113, 118, 122]
    static let lowChoices = [50, 40, 30, 25, 20, 15]
    static let criticalChoices = [15, 10, 8, 5]

    init() {
        if let data = UserDefaults.standard.data(forKey: "settings"),
           let saved = try? JSONDecoder().decode(AlertSettings.self, from: data) {
            settings = saved
        } else {
            settings = AlertSettings()
        }
        canChangeWake = PowerControl.canChangeWakeMode()
        if !canChangeWake {
            problem = "Wake mode needs the installer's setup (sudo rule missing)"
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        Log.write("app", "started v\(version); wake desired=\(wakeDesired), wake now=\(wakeMode), can change=\(canChangeWake)")
        observeSystemEvents()
        enforceWakeMode(reason: "launch")
        logSnapshot("launch")
        startServer()
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            // Don't leave the Mac unable to sleep once the app that manages it is gone.
            // The saved preference stays on, so the next launch turns it back on.
            let ok = PowerControl.setWakeMode(false)
            Log.write("wake", "off (app quitting, applied=\(ok)); preference unchanged")
            Log.write("app", "quit")
            Log.flush()
        }
    }

    private func describe(_ s: AlertSettings) -> String {
        "cpu>\(Int(s.cpuAlertF))F battery temp>\(Int(s.batteryTempAlertF))F low<=\(s.lowBattery)% critical<=\(s.criticalBattery)% autoWakeOff=\(s.autoWakeOff)"
    }

    // MARK: System events

    private func observeSystemEvents() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.logSnapshot("system going to sleep")
            }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.logSnapshot("system woke")
                if let held = self.hold, held == "sleep now" {
                    self.hold = nil
                    Log.write("wake", "hold '\(held)' released on wake")
                }
                self.enforceWakeMode(reason: "wake")
            }
        }
        center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { _ in
            Log.write("sleep", "display asleep")
        }
        center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
            Log.write("sleep", "display awake")
        }
        center.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { _ in
            Log.write("sleep", "system powering off")
            Log.flush()
        }
    }

    private func logSnapshot(_ why: String) {
        let r = Sensors.read()
        func t(_ c: Double?) -> String { c.map { "\(Int(($0 * 9 / 5 + 32).rounded()))F" } ?? "n/a" }
        Log.write("sensors", "\(why): cpu \(t(r.cpuC)), battery \(t(r.batteryTempC)), ssd \(t(r.ssdC)), charge \(r.batteryPercent)%, \(r.onAC ? (r.charging ? "AC charging" : "AC") : "battery"), lid \(r.lidClosed ? "closed" : "open"), wake mode \(PowerControl.isWakeModeOn() ? "on" : "off")")
    }

    // MARK: Wake mode policy

    /// Turns wake mode on when it should be on and isn't. Off only while you
    /// have turned it off, or during a temporary hold.
    private func enforceWakeMode(reason: String) {
        guard wakeDesired, canChangeWake else {
            return
        }
        guard hold == nil else {
            return
        }
        guard !PowerControl.isWakeModeOn() else {
            return
        }
        let ok = PowerControl.setWakeMode(true)
        wakeMode = PowerControl.isWakeModeOn()
        Log.write("wake", "on (\(reason)), applied=\(ok)")
    }

    // MARK: Server

    private func startServer() {
        guard Tailscale.cli != nil else {
            problem = "Tailscale isn't installed"
            return
        }
        server.handler = { [weak self] request in
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    self?.route(request) ?? .error(503, "starting")
                }
            }
        }
        do {
            try server.start(port: Self.localPort)
        } catch {
            problem = "Couldn't start the web server: \(error.localizedDescription)"
            return
        }
        // Tailscale calls can take a moment; keep them off the main thread.
        DispatchQueue.global().async { [weak self] in
            let identity = Tailscale.identity()
            let published = Tailscale.publish(localPort: Self.localPort)
            Task { @MainActor in
                guard let self else {
                    return
                }
                self.owner = identity
                if let identity, published {
                    let port = Tailscale.httpsPort
                    self.phoneURL = "https://\(identity.dnsName):\(port)"
                    self.push.subject = "https://\(identity.dnsName):\(port)"
                } else {
                    self.problem = "Couldn't publish through Tailscale (is it signed in?)"
                }
            }
        }
    }

    // MARK: Routes

    private func route(_ request: HTTPRequest) -> HTTPResponse {
        let response = handle(request)
        let quietStatus = request.method == "GET" && request.path == "/api/status"
            && Date().timeIntervalSince(lastStatusLog) < 300
        let isAsset = request.method == "GET" && !request.path.hasPrefix("/api/")
        if !quietStatus && !isAsset {
            if request.method == "GET" && request.path == "/api/status" {
                lastStatusLog = Date()
            }
            let who = request.headers["tailscale-user-login"] ?? "no login"
            Log.write("http", "\(request.method) \(request.path) -> \(response.status) (claimed login: \(who), host \(request.headers["host"] ?? "none"))")
        }
        return response
    }

    private func handle(_ request: HTTPRequest) -> HTTPResponse {
        // The Host check stops DNS-rebinding attacks from a web page; the
        // login header comes from tailscale serve.
        let expectedHost = owner.map { "\($0.dnsName):\(Tailscale.httpsPort)" }
        guard let owner, request.headers["tailscale-user-login"]?.lowercased() == owner.login,
              request.headers["host"]?.lowercased() == expectedHost?.lowercased()
        else {
            return .error(401, "Open this from a device signed in to your Tailscale account")
        }
        switch (request.method, request.path) {
        case ("GET", "/api/status"):
            return .json(statusJSON())
        case ("POST", "/api/wake"):
            guard let on = (jsonBody(request)?["on"] as? Bool) else {
                return .error(400, "expected {\"on\": true|false}")
            }
            guard setWakeMode(on, source: "iPhone") else {
                return .error(500, "Couldn't change wake mode. Reinstall MacAwake to restore the sudo rule.")
            }
            return .json(statusJSON())
        case ("POST", "/api/sleep"):
            // Reply first; the connection drops as soon as the Mac sleeps.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.sleepNow(source: "iPhone")
            }
            return .json(["sleeping": true])
        case ("POST", "/api/app/start"), ("POST", "/api/app/quit"):
            guard let name = jsonBody(request)?["name"] as? String else {
                return .error(400, "expected {\"name\": \"...\"}")
            }
            let found = request.path.hasSuffix("start") ? launcher.start(name) : launcher.quit(name)
            guard found else {
                return .error(404, "That app isn't in apps.json")
            }
            return .json(statusJSON())
        case ("POST", "/api/app/start-all"):
            launcher.startAll()
            return .json(statusJSON())
        case ("POST", "/api/settings"):
            guard let data = try? JSONSerialization.data(withJSONObject: jsonBody(request) ?? [:]),
                  let updated = try? JSONDecoder().decode(AlertSettings.self, from: data)
            else {
                return .error(400, "bad settings")
            }
            settings = updated
            return .json(statusJSON())
        case ("GET", "/api/vapid"):
            return .json(["key": push.applicationServerKey])
        case ("POST", "/api/subscribe"):
            guard let subscription = try? JSONDecoder().decode(PushSubscription.self, from: request.body),
                  WebPush.isAllowedEndpoint(subscription.endpoint) else {
                return .error(400, "bad subscription")
            }
            push.add(subscription)
            deviceCount = push.subscriptions.count
            return .json(["devices": deviceCount])
        case ("POST", "/api/unsubscribe"):
            if let endpoint = jsonBody(request)?["endpoint"] as? String {
                push.remove(endpoint: endpoint)
                deviceCount = push.subscriptions.count
            }
            return .json(["devices": deviceCount])
        case ("POST", "/api/test-push"):
            Task { _ = await push.send(title: "MacAwake", body: "Test alert from your Mac.", tag: "test") }
            return .json(["sent": true])
        case ("GET", _):
            return staticFile(request.path)
        default:
            return .error(404, "not found")
        }
    }

    private func jsonBody(_ request: HTTPRequest) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]
    }

    private func statusJSON() -> [String: Any] {
        refresh()
        let r = reading
        var out: [String: Any] = [
            "batteryPercent": r.batteryPercent,
            "charging": r.charging,
            "onAC": r.onAC,
            "lidClosed": r.lidClosed,
            "wakeMode": wakeMode,
            "canChangeWake": canChangeWake,
            "devices": push.subscriptions.count,
            "host": ProcessInfo.processInfo.hostName,
        ]
        out["apps"] = apps.map { ["name": $0.name, "running": $0.running, "startOnly": $0.startOnly] as [String: Any] }
        out["cpuC"] = r.cpuC
        out["batteryTempC"] = r.batteryTempC
        out["ssdC"] = r.ssdC
        out["minutesRemaining"] = r.minutesRemaining
        if let data = try? JSONEncoder().encode(settings),
           let object = try? JSONSerialization.jsonObject(with: data) {
            out["settings"] = object
        }
        return out.compactMapValues { $0 }
    }

    private func staticFile(_ path: String) -> HTTPResponse {
        let name = path == "/" ? "index.html" : String(path.dropFirst())
        guard !name.contains(".."),
              let root = ProcessInfo.processInfo.environment["MACAWAKE_WEB"].map({ URL(fileURLWithPath: $0) })
                ?? Bundle.main.resourceURL?.appendingPathComponent("Web"),
              let data = try? Data(contentsOf: root.appendingPathComponent(name))
        else {
            return .error(404, "not found")
        }
        let types = ["html": "text/html; charset=utf-8", "js": "text/javascript", "json": "application/json",
                     "webmanifest": "application/manifest+json", "png": "image/png", "css": "text/css"]
        let ext = (name as NSString).pathExtension
        return HTTPResponse(status: 200, contentType: types[ext] ?? "application/octet-stream", body: data)
    }

    // MARK: Actions

    func refresh() {
        reading = Sensors.read()
        wakeMode = PowerControl.isWakeModeOn()
        apps = launcher.states()
    }

    func startApp(_ name: String) {
        launcher.start(name)
        refresh()
    }

    func quitApp(_ name: String) {
        launcher.quit(name)
        refresh()
    }

    func startAllApps() {
        launcher.startAll()
        refresh()
    }

    func openLog() {
        Log.write("app", "log opened from menu")
        NSWorkspace.shared.open(Log.fileURL)
    }

    func openAppsFile() {
        _ = launcher.load()   // creates the file if it doesn't exist yet
        NSWorkspace.shared.open(AppLauncher.fileURL)
    }

    /// A choice you make: it is saved and stays until you change it.
    @discardableResult
    func setWakeMode(_ on: Bool, source: String = "menu") -> Bool {
        wakeDesired = on
        hold = nil
        let ok = PowerControl.setWakeMode(on)
        wakeMode = PowerControl.isWakeModeOn()
        Log.write("wake", "\(on ? "on" : "off") (\(source)), applied=\(ok); preference saved as \(on ? "on" : "off")")
        return ok
    }

    func sleepNow(source: String = "menu") {
        // Sleeps now; wake mode comes back on by itself when the Mac wakes.
        hold = "sleep now"
        Log.write("sleep", "sleep now requested (\(source)); wake mode off until the Mac wakes")
        logSnapshot("before sleep now")
        Log.flush()
        PowerControl.sleepNow()
        wakeMode = PowerControl.isWakeModeOn()
    }

    func copyPhoneURL() {
        guard let phoneURL else {
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(phoneURL, forType: .string)
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("MacAwake: couldn't change Launch at Login: \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        Log.write("app", "launch at login \(launchAtLogin ? "on" : "off")")
    }

    // MARK: Alerts

    private func tick() {
        refresh()
        deviceCount = push.subscriptions.count
        ticks += 1
        logChanges()
        evaluateAlerts()
        enforceWakeMode(reason: "re-armed")
        flushPending()
        if ticks % 20 == 0 {   // every 5 minutes
            logSnapshot("periodic")
        }
    }

    /// Logs lid, power and wake-mode changes, including ones made outside the app.
    private func logChanges() {
        let r = reading
        let now = (wake: wakeMode, lid: r.lidClosed, ac: r.onAC, charging: r.charging)
        defer { lastLogged = now }
        guard let last = lastLogged else {
            return
        }
        if now.lid != last.lid {
            Log.write("power", "lid \(now.lid ? "closed" : "opened")")
        }
        if now.ac != last.ac {
            Log.write("power", now.ac ? "plugged in (\(r.batteryPercent)%)" : "unplugged (\(r.batteryPercent)%)")
        } else if now.charging != last.charging {
            Log.write("power", now.charging ? "charging (\(r.batteryPercent)%)" : "stopped charging (\(r.batteryPercent)%)")
        }
        if now.wake != last.wake {
            Log.write("wake", "pmset SleepDisabled is now \(now.wake ? "1" : "0") (seen by poll)")
        }
    }

    private static func fahrenheit(_ celsius: Double) -> Int {
        Int((celsius * 9 / 5 + 32).rounded())
    }

    private func evaluateAlerts() {
        let r = reading
        var critical = false

        if let cpu = r.cpuC {
            let f = Double(Self.fahrenheit(cpu))
            let hot = f >= settings.cpuAlertF
            if latch("cpu", tripped: hot, cleared: f < settings.cpuAlertF - 5, repeatAfter: 15 * 60) {
                notify("Mac CPU is hot", "CPU is at \(Int(f))°F.", tag: "cpu")
            }
            critical = critical || hot
        }
        if let battery = r.batteryTempC {
            let f = Double(Self.fahrenheit(battery))
            let hot = f >= settings.batteryTempAlertF
            if latch("batteryTemp", tripped: hot, cleared: f < settings.batteryTempAlertF - 5, repeatAfter: 15 * 60) {
                notify("Mac battery is hot", "Battery is at \(Int(f))°F.", tag: "batteryTemp")
            }
            critical = critical || hot
        }

        let low = !r.onAC && r.batteryPercent <= settings.lowBattery
        if latch("low", tripped: low, cleared: r.onAC || r.batteryPercent > settings.lowBattery + 3, repeatAfter: .infinity) {
            notify("Mac battery low", "Battery is at \(r.batteryPercent)%.", tag: "low")
        }
        let crit = !r.onAC && r.batteryPercent <= settings.criticalBattery
        if latch("critical", tripped: crit, cleared: r.onAC || r.batteryPercent > settings.criticalBattery + 3, repeatAfter: .infinity) {
            notify("Mac battery critical", "Battery is at \(r.batteryPercent)%.", tag: "critical")
        }
        critical = critical || crit

        if critical && settings.autoWakeOff && wakeMode {
            hold = "safety"
            let ok = PowerControl.setWakeMode(false)
            wakeMode = PowerControl.isWakeModeOn()
            Log.write("wake", "off (safety: critical alert), applied=\(ok), lid \(r.lidClosed ? "closed" : "open"); wake mode returns when the alert clears")
            logSnapshot("safety off")
            if r.lidClosed {
                Log.write("sleep", "sleeping the Mac (safety, lid closed)")
                Log.flush()
                PowerControl.run("/usr/bin/pmset", ["sleepnow"])
            }
            notify("Wake mode turned off", r.lidClosed ? "The Mac is going to sleep." : "The Mac can sleep again.", tag: "auto-off")
        } else if hold == "safety" && !critical && safetyCleared(r) {
            hold = nil
            Log.write("wake", "safety hold released")
        }
    }

    /// True once temperatures are 5°F under their limits and the battery is
    /// charging or back above critical, so wake mode doesn't flap on and off.
    private func safetyCleared(_ r: Reading) -> Bool {
        let cpuOK = r.cpuC.map { Double(Self.fahrenheit($0)) < settings.cpuAlertF - 5 } ?? true
        let batteryOK = r.batteryTempC.map { Double(Self.fahrenheit($0)) < settings.batteryTempAlertF - 5 } ?? true
        return cpuOK && batteryOK && (r.onAC || r.batteryPercent > settings.criticalBattery + 3)
    }

    /// Returns true when an alert should fire now. A tripped alert fires once,
    /// then again after `repeatAfter` seconds, until the value clears.
    private func latch(_ key: String, tripped: Bool, cleared: Bool, repeatAfter: TimeInterval) -> Bool {
        if cleared {
            lastAlert[key] = nil
            return false
        }
        guard tripped else {
            return false
        }
        if let last = lastAlert[key], Date().timeIntervalSince(last) < repeatAfter {
            return false
        }
        lastAlert[key] = Date()
        return true
    }

    private func notify(_ title: String, _ body: String, tag: String) {
        Log.write("alert", "\(title): \(body)")
        pending.append(PendingAlert(title: title, body: body, tag: tag, created: Date()))
        flushPending()
    }

    /// Alerts that can't be delivered (no internet) are retried for an hour.
    private func flushPending() {
        pending.removeAll { Date().timeIntervalSince($0.created) > 3600 }
        let batch = pending
        guard !batch.isEmpty else {
            return
        }
        pending.removeAll()
        Task {
            for alert in batch {
                switch await push.send(title: alert.title, body: alert.body, tag: alert.tag) {
                case .failed:
                    pending.append(alert)
                case .delivered, .noDevices:
                    break
                }
            }
        }
    }
}

@main
struct MacAwakeApp: App {

    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            Image(systemName: model.wakeMode ? "bolt.fill" : "moon.zzz")
        }
    }
}

struct MenuContent: View {

    @ObservedObject var model: AppModel

    private func temp(_ celsius: Double?) -> String {
        celsius.map { "\(Int(($0 * 9 / 5 + 32).rounded()))°F" } ?? "n/a"
    }

    var body: some View {
        let r = model.reading
        Text("CPU \(temp(r.cpuC))   Battery \(temp(r.batteryTempC))")
        Text("Charge \(r.batteryPercent)%" + (r.onAC ? (r.charging ? ", charging" : ", plugged in") : ", on battery"))

        if let problem = model.problem {
            Text(problem)
        }

        Divider()

        Toggle("Wake mode (on by default; off lets the lid put it to sleep)", isOn: Binding(
            get: { model.wakeMode },
            set: { model.setWakeMode($0) }
        ))
        Button("Sleep Now") {
            model.sleepNow()
        }

        Divider()

        if let url = model.phoneURL {
            Text("iPhone: \(url)")
            Button("Copy iPhone Link") {
                model.copyPhoneURL()
            }
        }
        Text("Phones receiving alerts: \(model.deviceCount)")

        Menu("Apps") {
            ForEach(model.apps, id: \.name) { app in
                if app.running && !app.startOnly {
                    Button("Quit \(app.name)") { model.quitApp(app.name) }
                } else {
                    Button("Start \(app.name)") { model.startApp(app.name) }
                }
            }
            if !model.apps.isEmpty {
                Button("Start All") { model.startAllApps() }
                Divider()
            }
            Button("Edit apps.json…") { model.openAppsFile() }
        }

        Menu("Alerts") {
            Picker("CPU above", selection: $model.settings.cpuAlertF) {
                ForEach(AppModel.cpuChoices, id: \.self) { Text("\(Int($0))°F").tag($0) }
            }
            Picker("Battery temp above", selection: $model.settings.batteryTempAlertF) {
                ForEach(AppModel.batteryTempChoices, id: \.self) { Text("\(Int($0))°F").tag($0) }
            }
            Picker("Low battery", selection: $model.settings.lowBattery) {
                ForEach(AppModel.lowChoices, id: \.self) { Text("\($0)%").tag($0) }
            }
            Picker("Critical battery", selection: $model.settings.criticalBattery) {
                ForEach(AppModel.criticalChoices, id: \.self) { Text("\($0)%").tag($0) }
            }
            Toggle("Turn off wake mode on critical alerts", isOn: $model.settings.autoWakeOff)
        }

        Button("Open Log…") {
            model.openLog()
        }

        Toggle("Launch at Login", isOn: Binding(
            get: { model.launchAtLogin },
            set: { model.setLaunchAtLogin($0) }
        ))

        Divider()

        Button("Quit MacAwake") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}
