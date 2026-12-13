//
//  WebServer.swift
//  MacAwake
//  Copyright (C) 2026 Kimberly Coy
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Tiny HTTP/1.1 server bound to the loopback interface only. Tailscale
//  serve forwards tailnet HTTPS traffic to it and adds the caller's login
//  in the Tailscale-User-Login header, which the app checks.
//

import Foundation
import Network

struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]   // lowercased names
    let body: Data
}

struct HTTPResponse {
    var status = 200
    var contentType = "application/json"
    var body = Data()

    static func json(_ object: Any, status: Int = 200) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        return HTTPResponse(status: status, contentType: "application/json", body: data)
    }

    static func error(_ status: Int, _ message: String) -> HTTPResponse {
        .json(["error": message], status: status)
    }
}

final class HTTPServer {

    var handler: ((HTTPRequest) -> HTTPResponse)?

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "MacAwake.http")
    private static let maxRequestBytes = 64 * 1024
    private static var maxBody: Int { maxRequestBytes }

    func start(port: UInt16) throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else {
                return
            }
            var buffer = buffer
            if let data {
                buffer.append(data)
            }
            if buffer.count > Self.maxRequestBytes || error != nil {
                connection.cancel()
                return
            }
            if let request = Self.parse(buffer) {
                let response = request.method == "INVALID" ? .error(400, "bad request") : (self.handler?(request) ?? .error(500, "no handler"))
                self.send(response, on: connection)
            } else if isComplete {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    /// Returns nil until the whole request (headers and body) has arrived.
    private static func parse(_ data: Data) -> HTTPRequest? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = data.range(of: separator) else {
            return nil
        }
        let head = String(decoding: data[data.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else {
            return nil
        }
        var headers: [String: String] = [:]
        for line in lines {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[name] = value
            }
        }
        guard let length = Int(headers["content-length"] ?? "0"), length >= 0, length <= Self.maxRequestBytes else {
            return HTTPRequest(method: "INVALID", path: "", headers: [:], body: Data())
        }
        let body = data[headerEnd.upperBound...]
        guard body.count >= length else {
            return nil
        }
        let path = String(requestLine[1]).components(separatedBy: "?")[0]
        return HTTPRequest(method: String(requestLine[0]), path: path, headers: headers, body: Data(body.prefix(length)))
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection) {
        let reason = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 500: "Internal Server Error", 503: "Service Unavailable"][response.status] ?? "OK"
        var head = "HTTP/1.1 \(response.status) \(reason)\r\n"
        head += "Content-Type: \(response.contentType)\r\n"
        head += "Content-Length: \(response.body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(response.body)
        connection.send(content: out, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
