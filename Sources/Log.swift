//
//  Log.swift
//  MacAwake
//  Copyright (C) 2026 Kimberly Coy
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Append-only log at ~/Library/Logs/MacAwake/macawake.log, one line per
//  event: "2026-12-21 11:13:04 -0500 [wake] on (reason: default)". See
//  RollingFile for how old lines are kept.
//

import Foundation

enum Log {

    private static let file = RollingFile(name: "macawake", ext: "log", maxBytes: 2_000_000)
    static var fileURL: URL { file.url }

    private static let queue = DispatchQueue(label: "MacAwake.log")
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return f
    }()

    static func timestamp() -> String {
        formatter.string(from: Date())
    }

    /// `category` groups lines for grep: app, wake, power, sleep, sensors,
    /// alert, push, http, apps, settings, tailscale.
    static func write(_ category: String, _ message: String) {
        let line = "\(timestamp()) [\(category)] \(sanitize(message))\n"
        NSLog("MacAwake [\(category)] \(message)")
        queue.async {
            file.append(line)
        }
    }

    /// One event per line: escapes control characters (a request can carry
    /// newlines in its path or headers) and caps the scanned input at 1,000
    /// characters so a huge request can't make logging slow.
    static func sanitize(_ message: String) -> String {
        let limit = 1000
        let scalars = message.unicodeScalars
        var out = ""
        out.reserveCapacity(limit)
        for scalar in scalars.prefix(limit) {
            switch scalar.value {
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0..<0x20, 0x7F, 0x2028, 0x2029: out += String(format: "\\x%02X", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        // Only the first `limit` scalars were scanned, so the cost is bounded.
        return scalars.dropFirst(limit).isEmpty ? out : out + "...(truncated)"
    }

    /// Blocks until queued lines are written. Call before the app exits.
    static func flush() {
        queue.sync {}
    }

}
