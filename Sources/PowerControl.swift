//
//  PowerControl.swift
//  MacAwake
//  Copyright (C) 2026 Kimberly Coy
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Wake mode = `pmset disablesleep`, which keeps the Mac awake with the lid
//  closed, even on battery. Changing it needs root. The installer adds a
//  sudoers rule that allows exactly these two commands without a password.
//

import Foundation

enum PowerControl {

    @discardableResult
    static func run(_ path: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func isWakeModeOn() -> Bool {
        let output = run("/usr/bin/pmset", ["-g"]).output
        guard let range = output.range(of: #"SleepDisabled\s+(\d)"#, options: .regularExpression) else {
            return false
        }
        return output[range].hasSuffix("1")
    }

    /// Returns true if the change took effect.
    @discardableResult
    static func setWakeMode(_ on: Bool) -> Bool {
        let result = run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"])
        if result.status != 0 {
            Log.write("power", "couldn't set wake mode (exit \(result.status)): \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return isWakeModeOn() == on
    }

    /// Turns wake mode off first so the Mac stays asleep with the lid closed.
    static func sleepNow() {
        setWakeMode(false)
        run("/usr/bin/pmset", ["sleepnow"])
    }

    /// True if the sudoers rule from the installer is in place.
    static func canChangeWakeMode() -> Bool {
        run("/usr/bin/sudo", ["-n", "-l", "/usr/bin/pmset", "-a", "disablesleep", "0"]).status == 0
    }
}
