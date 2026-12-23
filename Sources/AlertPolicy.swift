//
//  AlertPolicy.swift
//  MacAwake
//  Copyright (C) 2026 Kimberly Coy
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Decides which alerts to send and when conditions are bad enough to turn
//  wake mode off. Takes readings and times and returns decisions, so it can
//  be tested without sensors or a clock.
//

import Foundation

struct AlertSettings: Codable, Equatable {
    var cpuAlertF: Double = 176
    var batteryTempAlertF: Double = 113
    var lowBattery: Int = 20
    var criticalBattery: Int = 10
    var autoWakeOff: Bool = true
}

struct Alert: Equatable {
    let title: String
    let body: String
    let tag: String
}

struct AlertDecision: Equatable {
    var alerts: [Alert] = []
    /// Bad enough that the Mac shouldn't be kept awake.
    var isCritical = false
}

struct AlertPolicy {

    /// Short CPU spikes are normal on Apple Silicon, so only steady heat counts.
    static let cpuSustainedSeconds: TimeInterval = 2 * 60
    /// Temperatures hover around the limit during long jobs, so this applies
    /// even if the temperature drops and comes back.
    static let heatAlertInterval: TimeInterval = 60 * 60
    /// Readings normally arrive every 15 seconds. A longer gap means the Mac
    /// slept, and heat before the gap says nothing about heat during it.
    static let maxReadingGap: TimeInterval = 60
    static let temperatureMarginF: Double = 5
    static let batteryMarginPercent = 3

    private var cpuHotSince: Date?
    private var lastReadingAt: Date?
    private var lastHeatAlert: [String: Date] = [:]
    private var activeChargeAlerts: Set<String> = []

    mutating func evaluate(_ reading: Reading, settings: AlertSettings, now: Date) -> AlertDecision {
        var decision = AlertDecision()

        if let cpuF = reading.cpuC.map(Self.fahrenheit),
           cpuHasStayedHot(cpuF >= settings.cpuAlertF, now: now) {
            decision.isCritical = true
            if heatAlertIsDue("cpu", now: now) {
                decision.alerts.append(Alert(title: "Mac CPU is hot", body: "CPU has stayed hot and is at \(Int(cpuF))°F.", tag: "cpu"))
            }
        }
        if reading.cpuC == nil {
            cpuHotSince = nil
        }
        lastReadingAt = now

        if let batteryF = reading.batteryTempC.map(Self.fahrenheit), batteryF >= settings.batteryTempAlertF {
            decision.isCritical = true
            if heatAlertIsDue("batteryTemp", now: now) {
                decision.alerts.append(Alert(title: "Mac battery is hot", body: "Battery is at \(Int(batteryF))°F.", tag: "batteryTemp"))
            }
        }

        if chargeAlertIsDue("low", limit: settings.lowBattery, reading: reading) {
            decision.alerts.append(Alert(title: "Mac battery low", body: "Battery is at \(reading.batteryPercent)%.", tag: "low"))
        }
        if chargeAlertIsDue("critical", limit: settings.criticalBattery, reading: reading) {
            decision.alerts.append(Alert(title: "Mac battery critical", body: "Battery is at \(reading.batteryPercent)%.", tag: "critical"))
        }
        if !reading.onAC && reading.batteryPercent <= settings.criticalBattery {
            decision.isCritical = true
        }
        return decision
    }

    /// True once temperatures and charge are clear of their limits by a
    /// margin, so wake mode doesn't flap on and off.
    static func isSafeToResume(_ reading: Reading, settings: AlertSettings) -> Bool {
        let cpuOK = reading.cpuC.map { fahrenheit($0) < settings.cpuAlertF - temperatureMarginF } ?? true
        let batteryOK = reading.batteryTempC.map { fahrenheit($0) < settings.batteryTempAlertF - temperatureMarginF } ?? true
        let chargeOK = reading.onAC || reading.batteryPercent > settings.criticalBattery + batteryMarginPercent
        return cpuOK && batteryOK && chargeOK
    }

    private mutating func cpuHasStayedHot(_ isHot: Bool, now: Date) -> Bool {
        guard isHot else {
            cpuHotSince = nil
            return false
        }
        let readingsAreContinuous = lastReadingAt.map { now.timeIntervalSince($0) <= Self.maxReadingGap } ?? false
        guard let since = cpuHotSince, readingsAreContinuous else {
            cpuHotSince = now
            return false
        }
        return now.timeIntervalSince(since) >= Self.cpuSustainedSeconds
    }

    private mutating func heatAlertIsDue(_ key: String, now: Date) -> Bool {
        if let last = lastHeatAlert[key], now.timeIntervalSince(last) < Self.heatAlertInterval {
            return false
        }
        lastHeatAlert[key] = now
        return true
    }

    /// Charge alerts fire once, then not again until the battery recovers.
    private mutating func chargeAlertIsDue(_ key: String, limit: Int, reading: Reading) -> Bool {
        if reading.onAC || reading.batteryPercent > limit + Self.batteryMarginPercent {
            activeChargeAlerts.remove(key)
            return false
        }
        return reading.batteryPercent <= limit && activeChargeAlerts.insert(key).inserted
    }

    private static func fahrenheit(_ celsius: Double) -> Double {
        (celsius * 9 / 5 + 32).rounded()
    }
}
