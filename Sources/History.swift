//
//  History.swift
//  MacAwake
//  Copyright (C) 2026 Kimberly Coy
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Writes one line a minute to ~/Library/Logs/MacAwake/history.csv, so the
//  limits in AlertPolicy can be checked against what this Mac really does.
//

import Foundation
import IOKit

/// What the Mac was doing and what the battery was like, besides Reading.
struct MachineLoad {
    var batteryWatts: Double?      // negative while discharging
    var cycleCount: Int?
    var fullChargeMAh: Int?
    var thermalState: String
    var loadAverage: Double
    var topProcess: String
    var topProcessCPU: String

    static func current() -> MachineLoad {
        let battery = batteryProperties()
        var watts: Double?
        if let millivolts = battery["Voltage"] as? NSNumber, let milliamps = battery["Amperage"] as? NSNumber {
            // Amperage is a signed value that some tools show as a huge unsigned one.
            watts = millivolts.doubleValue * Double(milliamps.int64Value) / 1_000_000
        }
        let batteryData = battery["BatteryData"] as? [String: Any]
        var load = 0.0
        getloadavg(&load, 1)
        let top = topProcess()
        return MachineLoad(
            batteryWatts: watts,
            cycleCount: battery["CycleCount"] as? Int,
            fullChargeMAh: (battery["AppleRawMaxCapacity"] ?? batteryData?["AppleRawMaxCapacity"]) as? Int,
            thermalState: describe(ProcessInfo.processInfo.thermalState),
            loadAverage: load,
            topProcess: top.name,
            topProcessCPU: top.cpu
        )
    }

    /// macOS's own judgment of how hot the Mac is.
    static func describe(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private static func batteryProperties() -> [String: Any] {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else {
            return [:]
        }
        defer { IOObjectRelease(service) }
        var properties: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS else {
            return [:]
        }
        return properties?.takeRetainedValue() as? [String: Any] ?? [:]
    }

    /// Process name only (no path or arguments), sorted by CPU by ps -r.
    private static func topProcess() -> (name: String, cpu: String) {
        let lines = PowerControl.run("/bin/ps", ["-Aceo", "pcpu=,comm=", "-r"]).output.split(separator: "\n")
        let parts = lines.first?.split(separator: " ", maxSplits: 1) ?? []
        guard parts.count == 2 else {
            return ("", "")
        }
        return (parts[1].trimmingCharacters(in: .whitespaces), String(parts[0]))
    }
}

/// Collects the readings from one minute and turns them into a CSV line.
struct HistoryMinute {

    static let header = "time,cpu_avg_f,cpu_max_f,battery_avg_f,battery_max_f,ssd_max_f,charge_pct,on_ac,charging,battery_watts,"
        + "lid_closed,wake_mode,thermal_state,load_1m,top_process,top_process_cpu_pct,cycles,full_charge_mah\n"

    private(set) var readings: [Reading] = []

    mutating func add(_ reading: Reading) {
        readings.append(reading)
    }

    func csvLine(time: String, wakeMode: Bool, load: MachineLoad) -> String? {
        guard let last = readings.last else {
            return nil
        }
        let cpu = readings.compactMap(\.cpuC)
        let battery = readings.compactMap(\.batteryTempC)
        let fields: [String] = [
            time,
            Self.fahrenheit(Self.average(cpu)), Self.fahrenheit(cpu.max()),
            Self.fahrenheit(Self.average(battery)), Self.fahrenheit(battery.max()),
            Self.fahrenheit(readings.compactMap(\.ssdC).max()),
            String(last.batteryPercent), Self.flag(last.onAC), Self.flag(last.charging),
            load.batteryWatts.map { String(format: "%.1f", $0) } ?? "",
            Self.flag(last.lidClosed), Self.flag(wakeMode), load.thermalState,
            String(format: "%.2f", load.loadAverage),
            load.topProcess.replacingOccurrences(of: ",", with: " "), load.topProcessCPU,
            load.cycleCount.map(String.init) ?? "", load.fullChargeMAh.map(String.init) ?? "",
        ]
        return fields.joined(separator: ",") + "\n"
    }

    private static func average(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    private static func fahrenheit(_ celsius: Double?) -> String {
        celsius.map { String(format: "%.1f", $0 * 9 / 5 + 32) } ?? ""
    }

    private static func flag(_ value: Bool) -> String {
        value ? "1" : "0"
    }
}

@MainActor
final class History {

    private static let readingsPerLine = 4   // one minute at one reading every 15 seconds

    // About 170 KB a day, so six files hold roughly six months.
    private let file = RollingFile(name: "history", ext: "csv", maxBytes: 5_000_000, header: HistoryMinute.header)
    private var minute = HistoryMinute()

    func record(_ reading: Reading, wakeMode: Bool) {
        minute.add(reading)
        if minute.readings.count >= Self.readingsPerLine {
            writeLine(wakeMode: wakeMode)
        }
    }

    /// Writes what has been collected so far. Call before the Mac sleeps.
    func writeLine(wakeMode: Bool) {
        if let line = minute.csvLine(time: Log.timestamp(), wakeMode: wakeMode, load: .current()) {
            file.append(line)
        }
        minute = HistoryMinute()
    }
}
