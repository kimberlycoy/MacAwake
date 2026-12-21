//
//  AppLauncher.swift
//  MacAwake
//  Copyright (C) 2026 Kimberly Coy
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Starts and quits the apps listed in
//  ~/Library/Application Support/MacAwake/apps.json. The iPhone can only
//  pick an app from this list by name; it never sends a path or a command.
//
//  Example apps.json:
//  {
//    "apps": [
//      {
//        "name": "Notes",
//        "launch": "/System/Applications/Notes.app",
//        "match": { "prefix": "/System/Applications/Notes.app/Contents/MacOS/Notes" }
//      }
//    ]
//  }
//
//  "launch" is opened with /usr/bin/open. If "args" is given, the app is opened
//  with "open -n <launch> --args <args>", and every Start opens a new window
//  even when the app is already running. Chrome uses this to open a window in
//  a given profile: "args": ["--profile-directory=Profile 1"]. Chrome runs all
//  profiles in one process, so "startOnly": true hides Quit on those rows
//  (Quit would close every profile). "match" decides whether the app is
//  running: a process whose command line starts with "prefix", contains
//  "contains" (if given), and doesn't contain "notContains" (if given). Use
//  contains / notContains to tell apart two instances of one app that run
//  with different --user-data-dir values. A leading ~ in a path is expanded.
//

import AppKit
import Foundation

struct ManagedApp: Codable, Equatable {
    struct Match: Codable, Equatable {
        var prefix: String
        var contains: String?
        var notContains: String?
    }
    var name: String
    var launch: String
    var match: Match
    var args: [String]?
    var startOnly: Bool?
}

struct AppsFile: Codable {
    var apps: [ManagedApp]
}

struct AppState: Equatable {
    let name: String
    let running: Bool
    let startOnly: Bool
}

final class AppLauncher {

    static let fileURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("MacAwake/apps.json")
    }()

    /// Reads the list fresh each time, so edits to the file apply without a restart.
    func load() -> [ManagedApp] {
        let url = Self.fileURL
        if !FileManager.default.fileExists(atPath: url.path) {
            let empty = #"{\#n  "apps": []\#n}\#n"#
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(empty.utf8).write(to: url)
            return []
        }
        guard let data = try? Data(contentsOf: url) else {
            return []
        }
        do {
            return try JSONDecoder().decode(AppsFile.self, from: data).apps
        } catch {
            Log.write("apps", "couldn't read apps.json: \(error)")
            return []
        }
    }

    func states() -> [AppState] {
        let apps = load()
        guard !apps.isEmpty else {
            return []
        }
        let processes = Self.processList()
        return apps.map { AppState(name: $0.name, running: Self.pid(for: $0, in: processes) != nil, startOnly: $0.startOnly ?? false) }
    }

    func isRunning(_ name: String) -> Bool? {
        guard let app = load().first(where: { $0.name == name }) else {
            return nil
        }
        return Self.pid(for: app, in: Self.processList()) != nil
    }

    /// Returns false if no app has that name.
    @discardableResult
    func start(_ name: String) -> Bool {
        guard let app = load().first(where: { $0.name == name }) else {
            return false
        }
        // An app with args opens a new window every time (a profile window).
        if app.args != nil || Self.pid(for: app, in: Self.processList()) == nil {
            Log.write("apps", "start \(name)")
            open(app)
        } else {
            Log.write("apps", "start \(name): already running")
        }
        return true
    }

    func startAll() {
        let processes = Self.processList()
        for app in load() where Self.pid(for: app, in: processes) == nil {
            Log.write("apps", "start \(app.name) (start all)")
            open(app)
        }
    }

    private func open(_ app: ManagedApp) {
        if let args = app.args {
            PowerControl.run("/usr/bin/open", ["-n", Self.expand(app.launch), "--args"] + args)
        } else {
            PowerControl.run("/usr/bin/open", [Self.expand(app.launch)])
        }
    }

    @discardableResult
    func quit(_ name: String) -> Bool {
        guard let app = load().first(where: { $0.name == name }) else {
            return false
        }
        if app.startOnly == true {
            return true
        }
        if let pid = Self.pid(for: app, in: Self.processList()) {
            Log.write("apps", "quit \(name) (pid \(pid))")
            if let running = NSRunningApplication(processIdentifier: pid) {
                running.terminate()
            } else {
                kill(pid, SIGTERM)
            }
        }
        return true
    }

    private static func expand(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }

    private static func pid(for app: ManagedApp, in processes: [(pid: pid_t, command: String)]) -> pid_t? {
        let prefix = expand(app.match.prefix)
        return processes.first { process in
            process.command.hasPrefix(prefix)
                && (app.match.contains.map { process.command.contains(expand($0)) } ?? true)
                && !(app.match.notContains.map { process.command.contains(expand($0)) } ?? false)
        }?.pid
    }

    private static func processList() -> [(pid: pid_t, command: String)] {
        let output = PowerControl.run("/bin/ps", ["-axo", "pid=,command="]).output
        return output.split(separator: "\n").compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let space = trimmed.firstIndex(of: " "), let pid = pid_t(trimmed[..<space]) else {
                return nil
            }
            return (pid, String(trimmed[space...]).trimmingCharacters(in: .whitespaces))
        }
    }
}
