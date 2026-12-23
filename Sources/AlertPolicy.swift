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
    /// Why the Mac shouldn't be kept awake right now, or nil if it's fine.
    var criticalReason: String?
    /// Hot enough to sleep the Mac even with the lid open and someone using it.
    var isTooHotToRun = false
}

/// CPU temperature is deliberately not used. Apple Silicon runs near 212°F
/// under sustained load and slows itself down to stay safe. The battery is the
/// part that heat damages, and it has no way to cool itself while work goes on.
struct AlertPolicy {

    /// 50°C. Lithium-ion cells are typically rated to 55-60°C (131-140°F) while
    /// discharging, so this leaves a margin.
    static let batterySleepF: Double = 122
    /// 55°C, the low end of that rating. Past this the Mac sleeps even with the
    /// lid open, because it otherwise never idles to sleep during a long job.
    static let batteryEmergencyF: Double = 131
    /// 45°C, the usual upper limit for charging a lithium-ion cell.
    static let batteryResumeF: Double = 113
    /// Long enough to ignore a bad sensor reading; a battery warms slowly.
    static let sustainedSeconds: TimeInterval = 2 * 60
    /// How often to repeat the warning while the battery stays hot. Reaching
    /// the sleep limit is reported separately, without waiting for this.
    static let heatAlertInterval: TimeInterval = 30 * 60
    /// Readings normally arrive every 15 seconds. A longer gap means the Mac
    /// slept, and heat before the gap says nothing about heat during it.
    static let maxReadingGap: TimeInterval = 60
    static let batteryMarginPercent = 3

    private var overSleepLimit = SustainedCondition()
    private var overEmergencyLimit = SustainedCondition()
    private var lastReadingAt: Date?
    private var lastHeatAlert: Date?
    private var activeChargeAlerts: Set<String> = []

    mutating func evaluate(_ reading: Reading, settings: AlertSettings, now: Date) -> AlertDecision {
        var decision = AlertDecision()
        let batteryF = reading.batteryTempC.map(Self.fahrenheit)

        if let batteryF, batteryF >= settings.batteryTempAlertF, heatAlertIsDue(now: now) {
            decision.alerts.append(Alert(title: "Mac battery is hot", body: "Battery is at \(Int(batteryF))°F.", tag: "batteryTemp"))
        }
        if chargeAlertIsDue("low", limit: settings.lowBattery, reading: reading) {
            decision.alerts.append(Alert(title: "Mac battery low", body: "Battery is at \(reading.batteryPercent)%.", tag: "low"))
        }
        if chargeAlertIsDue("critical", limit: settings.criticalBattery, reading: reading) {
            decision.alerts.append(Alert(title: "Mac battery critical", body: "Battery is at \(reading.batteryPercent)%.", tag: "critical"))
        }

        let isContinuous = lastReadingAt.map { now.timeIntervalSince($0) <= Self.maxReadingGap } ?? false
        lastReadingAt = now
        let degrees = batteryF ?? 0
        let isOverSleepLimit = overSleepLimit.hasHeld(degrees >= Self.batterySleepF, isContinuous: isContinuous, now: now)
        decision.isTooHotToRun = overEmergencyLimit.hasHeld(degrees >= Self.batteryEmergencyF, isContinuous: isContinuous, now: now)
        if decision.isTooHotToRun {
            // Measure again from here, so a failed sleep retries every 2
            // minutes instead of on every reading.
            overEmergencyLimit = SustainedCondition()
        }

        if isOverSleepLimit {
            decision.criticalReason = "Battery is too hot, at \(Int(degrees))°F."
        } else if !reading.onAC && reading.batteryPercent <= settings.criticalBattery {
            decision.criticalReason = "Battery charge is critical, at \(reading.batteryPercent)%."
        }
        return decision
    }

    /// True once the battery is clear of its limits by a margin, so wake mode
    /// doesn't flap on and off.
    static func isSafeToResume(_ reading: Reading, settings: AlertSettings) -> Bool {
        let temperatureOK = reading.batteryTempC.map { fahrenheit($0) < batteryResumeF } ?? true
        let chargeOK = reading.onAC || reading.batteryPercent > settings.criticalBattery + batteryMarginPercent
        return temperatureOK && chargeOK
    }

    private mutating func heatAlertIsDue(now: Date) -> Bool {
        if let last = lastHeatAlert, now.timeIntervalSince(last) < Self.heatAlertInterval {
            return false
        }
        lastHeatAlert = now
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

/// Tracks whether something has been true on every reading for long enough.
private struct SustainedCondition {
    private var since: Date?

    mutating func hasHeld(_ isTrue: Bool, isContinuous: Bool, now: Date) -> Bool {
        guard isTrue else {
            since = nil
            return false
        }
        guard let since, isContinuous else {
            self.since = now
            return false
        }
        return now.timeIntervalSince(since) >= AlertPolicy.sustainedSeconds
    }
}
