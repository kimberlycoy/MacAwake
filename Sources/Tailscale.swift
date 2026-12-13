//
//  Tailscale.swift
//  MacAwake
//  Copyright (C) 2026 Kimberly Coy
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Finds the Tailscale command line tool, reads who owns this Mac on the
//  tailnet, and publishes the local web server to the tailnet over HTTPS
//  (tailnet only, never Funnel).
//

import Foundation

enum Tailscale {

    /// Port that Tailscale serves the app on. Tailscale only allows 443,
    /// 8443 and 10000, and the first two are in use here already.
    static let httpsPort = 10000

    struct Identity {
        let dnsName: String
        let login: String
    }

    static var cli: String? {
        [
            "/usr/local/bin/tailscale",
            "/opt/homebrew/bin/tailscale",
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        ].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func identity() -> Identity? {
        guard let cli,
              let data = PowerControl.run(cli, ["status", "--json"]).output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let me = json["Self"] as? [String: Any],
              var dns = me["DNSName"] as? String,
              let userID = me["UserID"] as? Int,
              let users = json["User"] as? [String: Any],
              let user = users[String(userID)] as? [String: Any],
              let login = user["LoginName"] as? String
        else {
            return nil
        }
        if dns.hasSuffix(".") {
            dns.removeLast()
        }
        return Identity(dnsName: dns, login: login.lowercased())
    }

    /// Adds a tailnet-only HTTPS listener that forwards to the local server.
    /// Safe to repeat; it leaves other serve settings alone.
    @discardableResult
    static func publish(localPort: UInt16) -> Bool {
        guard let cli else {
            return false
        }
        let result = PowerControl.run(cli, ["serve", "--bg", "--https=\(httpsPort)", "http://127.0.0.1:\(localPort)"])
        if result.status != 0 {
            NSLog("MacAwake: tailscale serve failed: \(result.output)")
        }
        return result.status == 0
    }
}
