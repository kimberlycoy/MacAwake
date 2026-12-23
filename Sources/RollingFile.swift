//
//  RollingFile.swift
//  MacAwake
//  Copyright (C) 2026 Kimberly Coy
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  An append-only text file in ~/Library/Logs/MacAwake. When name.ext passes
//  its size limit it moves to name.1.ext and so on, keeping five.
//

import Foundation

/// Not thread safe: use each instance from one queue.
final class RollingFile {

    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/MacAwake")
    private static let keep = 5

    private let name: String
    private let ext: String
    private let maxBytes: Int
    private let header: String

    var url: URL { path(0) }

    /// `header` is written at the top of each new file.
    init(name: String, ext: String, maxBytes: Int, header: String = "") {
        self.name = name
        self.ext = ext
        self.maxBytes = maxBytes
        self.header = header
    }

    func append(_ text: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > maxBytes {
            rotate()
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(text.utf8))
        } else {
            try? Data((header + text).utf8).write(to: url)
        }
    }

    private func path(_ n: Int) -> URL {
        Self.directory.appendingPathComponent(n == 0 ? "\(name).\(ext)" : "\(name).\(n).\(ext)")
    }

    private func rotate() {
        let fm = FileManager.default
        try? fm.removeItem(at: path(Self.keep))
        for n in stride(from: Self.keep - 1, through: 0, by: -1) {
            try? fm.moveItem(at: path(n), to: path(n + 1))
        }
    }
}
