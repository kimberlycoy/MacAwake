//
//  Log.swift
//  MacAwake
//  Copyright (C) 2026 Kimberly Coy
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Append-only log at ~/Library/Logs/MacAwake/macawake.log, one line per
//  event: "2026-12-21 11:13:04 -0500 [wake] on (reason: default)". When the
//  file passes 2 MB it moves to macawake.1.log and so on, keeping five.
//

import Foundation

enum Log {

    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/MacAwake")
    static let fileURL = directory.appendingPathComponent("macawake.log")

    private static let maxBytes = 2_000_000
    private static let keep = 5
    private static let queue = DispatchQueue(label: "MacAwake.log")
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return f
    }()

    /// `category` groups lines for grep: app, wake, power, sleep, sensors,
    /// alert, push, http, apps, settings, tailscale.
    static func write(_ category: String, _ message: String) {
        let line = "\(formatter.string(from: Date())) [\(category)] \(message)\n"
        NSLog("MacAwake [\(category)] \(message)")
        queue.async {
            append(line)
        }
    }

    /// Blocks until queued lines are written. Call before the app exits.
    static func flush() {
        queue.sync {}
    }

    private static func append(_ line: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: fileURL.path))?[.size] as? Int, size > maxBytes {
            rotate()
        }
        guard let data = line.data(using: .utf8) else {
            return
        }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: fileURL)
        }
    }

    private static func rotate() {
        let fm = FileManager.default
        func path(_ n: Int) -> URL {
            directory.appendingPathComponent(n == 0 ? "macawake.log" : "macawake.\(n).log")
        }
        try? fm.removeItem(at: path(keep))
        for n in stride(from: keep - 1, through: 0, by: -1) {
            try? fm.moveItem(at: path(n), to: path(n + 1))
        }
    }
}
