//
//  Sensors.swift
//  MacAwake
//  Copyright (C) 2026 Kimberly Coy
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Reads temperatures, battery state and lid state without needing root.
//  Temperatures come from the HID temperature sensors that Apple Silicon
//  Macs expose. That API is undocumented, so every value is optional and
//  the app keeps working if a future macOS version changes it.
//

import Foundation
import IOKit
import IOKit.ps

struct Reading: Codable, Equatable {
    var cpuC: Double?
    var batteryTempC: Double?
    var ssdC: Double?
    var batteryPercent: Int
    var charging: Bool
    var onAC: Bool
    var minutesRemaining: Int?
    var lidClosed: Bool
}

// Private IOHID symbols used by every Apple Silicon temperature reader.
@_silgen_name("IOHIDEventSystemClientCreate")
private func hidClientCreate(_ allocator: CFAllocator?) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDEventSystemClientSetMatching")
private func hidClientSetMatching(_ client: AnyObject, _ matching: CFDictionary) -> Int32
@_silgen_name("IOHIDEventSystemClientCopyServices")
private func hidClientCopyServices(_ client: AnyObject) -> Unmanaged<CFArray>?
@_silgen_name("IOHIDServiceClientCopyEvent")
private func hidServiceCopyEvent(_ service: AnyObject, _ type: Int64, _ options: Int32, _ timeout: Int64) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDServiceClientCopyProperty")
private func hidServiceCopyProperty(_ service: AnyObject, _ key: CFString) -> Unmanaged<CFTypeRef>?
@_silgen_name("IOHIDEventGetFloatValue")
private func hidEventGetFloat(_ event: AnyObject, _ field: Int32) -> Double

enum Sensors {

    private static let temperatureEventType: Int64 = 15

    private static let hidClient: AnyObject? = {
        guard let client = hidClientCreate(kCFAllocatorDefault)?.takeRetainedValue() else {
            return nil
        }
        // Usage page 0xff00, usage 5 = temperature sensors.
        let matching: [String: Any] = ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5]
        _ = hidClientSetMatching(client, matching as CFDictionary)
        return client
    }()

    static func read() -> Reading {
        let temps = temperatures()
        let power = powerSource()
        return Reading(
            cpuC: temps.filter { $0.name.contains("tdie") }.map(\.value).max(),
            batteryTempC: temps.filter { $0.name.contains("gas gauge battery") }.map(\.value).max(),
            ssdC: temps.filter { $0.name.contains("NAND") }.map(\.value).max(),
            batteryPercent: power.percent,
            charging: power.charging,
            onAC: power.onAC,
            minutesRemaining: power.minutesRemaining,
            lidClosed: isLidClosed()
        )
    }

    private static func temperatures() -> [(name: String, value: Double)] {
        guard let client = hidClient,
              let services = hidClientCopyServices(client)?.takeRetainedValue() as [AnyObject]?
        else {
            return []
        }
        var result: [(String, Double)] = []
        for service in services {
            let name = (hidServiceCopyProperty(service, "Product" as CFString)?.takeRetainedValue() as? String) ?? ""
            guard let event = hidServiceCopyEvent(service, temperatureEventType, 0, 0)?.takeRetainedValue() else {
                continue
            }
            let value = hidEventGetFloat(event, Int32(temperatureEventType << 16))
            // Sensors that aren't connected report values like -1.5.
            if value > 5 && value < 130 {
                result.append((name, value))
            }
        }
        return result
    }

    private static func powerSource() -> (percent: Int, charging: Bool, onAC: Bool, minutesRemaining: Int?) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as [CFTypeRef]?
        else {
            return (100, false, true, nil)
        }
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  let percent = desc[kIOPSCurrentCapacityKey] as? Int
            else {
                continue
            }
            let charging = desc[kIOPSIsChargingKey] as? Bool ?? false
            let onAC = (desc[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            var minutes = desc[kIOPSTimeToEmptyKey] as? Int
            if let m = minutes, m < 0 {
                minutes = nil
            }
            return (percent, charging, onAC, onAC ? nil : minutes)
        }
        return (100, false, true, nil)
    }

    private static func isLidClosed() -> Bool {
        let root = IORegistryEntryFromPath(kIOMainPortDefault, "IOService:/IOResources/IOPMrootDomain")
        guard root != 0 else {
            return false
        }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (value as? Bool) ?? false
    }
}
