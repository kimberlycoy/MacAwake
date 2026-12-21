//
//  WebPush.swift
//  MacAwake
//  Copyright (C) 2026 Kimberly Coy
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Sends Web Push notifications straight from the Mac (VAPID, RFC 8292,
//  and aes128gcm encryption, RFC 8291), so no cloud backend is needed.
//  Subscriptions and the VAPID key live in ~/Library/Application Support/MacAwake.
//

import Foundation
import CryptoKit

struct PushSubscription: Codable, Equatable {
    struct Keys: Codable, Equatable {
        let p256dh: String
        let auth: String
    }
    let endpoint: String
    let keys: Keys
}

enum PushResult {
    case delivered
    case noDevices
    case failed
}

final class WebPush {

    /// Contact URL sent to the push service. It is the Mac's own tailnet address.
    var subject = "mailto:macawake@localhost"

    private(set) var subscriptions: [PushSubscription] = []
    private let privateKey: P256.Signing.PrivateKey
    private let directory: URL

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        directory = base.appendingPathComponent("MacAwake", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let keyFile = directory.appendingPathComponent("vapid.key")
        if let data = try? Data(contentsOf: keyFile), let key = try? P256.Signing.PrivateKey(rawRepresentation: data) {
            privateKey = key
        } else {
            privateKey = P256.Signing.PrivateKey()
            try? privateKey.rawRepresentation.write(to: keyFile, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFile.path)
        }
        if let data = try? Data(contentsOf: directory.appendingPathComponent("subscriptions.json")),
           let saved = try? JSONDecoder().decode([PushSubscription].self, from: data) {
            subscriptions = saved
        }
    }

    var applicationServerKey: String {
        Self.base64url(privateKey.publicKey.x963Representation)
    }

    /// Only real push services are allowed, so a caller can't make the Mac
    /// send requests to arbitrary addresses.
    static func isAllowedEndpoint(_ endpoint: String) -> Bool {
        guard let url = URL(string: endpoint), url.scheme == "https", let host = url.host?.lowercased() else {
            return false
        }
        return ["push.apple.com", "fcm.googleapis.com", "push.services.mozilla.com", "notify.windows.com"]
            .contains { host == $0 || host.hasSuffix("." + $0) }
    }

    func add(_ subscription: PushSubscription) {
        subscriptions.removeAll { $0.endpoint == subscription.endpoint }
        subscriptions.append(subscription)
        save()
    }

    func remove(endpoint: String) {
        subscriptions.removeAll { $0.endpoint == endpoint }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(subscriptions) {
            try? data.write(to: directory.appendingPathComponent("subscriptions.json"), options: .atomic)
        }
    }

    // MARK: Sending

    func send(title: String, body: String, tag: String) async -> PushResult {
        guard !subscriptions.isEmpty else {
            Log.write("push", "not sent, no devices subscribed: \(title)")
            return .noDevices
        }
        let payload = (try? JSONSerialization.data(withJSONObject: ["title": title, "body": body, "tag": tag])) ?? Data()
        var anyDelivered = false
        for subscription in subscriptions {
            switch await deliver(payload, to: subscription) {
            case .delivered:
                anyDelivered = true
            case .gone:
                remove(endpoint: subscription.endpoint)
            case .failed:
                break
            }
        }
        Log.write("push", "\(anyDelivered ? "delivered" : "failed"): \(title) - \(body)")
        return anyDelivered ? .delivered : .failed
    }

    private enum Outcome {
        case delivered, gone, failed
    }

    private func deliver(_ payload: Data, to subscription: PushSubscription) async -> Outcome {
        guard Self.isAllowedEndpoint(subscription.endpoint),
              let url = URL(string: subscription.endpoint),
              let scheme = url.scheme, let host = url.host,
              let body = try? encrypt(payload, for: subscription),
              let jwt = try? vapidToken(audience: "\(scheme)://\(host)")
        else {
            return .failed
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("vapid t=\(jwt), k=\(applicationServerKey)", forHTTPHeaderField: "Authorization")
        request.setValue("aes128gcm", forHTTPHeaderField: "Content-Encoding")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("3600", forHTTPHeaderField: "TTL")
        request.setValue("high", forHTTPHeaderField: "Urgency")
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
            case 200..<300:
                return .delivered
            case 404, 410:
                return .gone
            default:
                Log.write("push", "push service answered \(status)")
                return .failed
            }
        } catch {
            Log.write("push", "request failed: \(error.localizedDescription)")
            return .failed
        }
    }

    private func vapidToken(audience: String) throws -> String {
        let header = Self.base64url(Data(#"{"typ":"JWT","alg":"ES256"}"#.utf8))
        let claims: [String: Any] = ["aud": audience, "exp": Int(Date().timeIntervalSince1970) + 12 * 3600, "sub": subject]
        let claimsData = try JSONSerialization.data(withJSONObject: claims)
        let signingInput = "\(header).\(Self.base64url(claimsData))"
        let signature = try privateKey.signature(for: Data(signingInput.utf8))
        return "\(signingInput).\(Self.base64url(signature.rawRepresentation))"
    }

    /// RFC 8291 message encryption with a single aes128gcm record.
    private func encrypt(_ plaintext: Data, for subscription: PushSubscription) throws -> Data {
        guard let uaPublicData = Self.decodeBase64url(subscription.keys.p256dh),
              let authSecret = Self.decodeBase64url(subscription.keys.auth)
        else {
            throw CocoaError(.coderInvalidValue)
        }
        let uaPublic = try P256.KeyAgreement.PublicKey(x963Representation: uaPublicData)
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let ephemeralPublic = ephemeral.publicKey.x963Representation
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: uaPublic)

        var keyInfo = Data("WebPush: info\0".utf8)
        keyInfo.append(uaPublicData)
        keyInfo.append(ephemeralPublic)
        let ikm = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: authSecret, sharedInfo: keyInfo, outputByteCount: 32)

        let salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
        let contentKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: Data("Content-Encoding: aes128gcm\0".utf8), outputByteCount: 16)
        let nonceBytes = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: Data("Content-Encoding: nonce\0".utf8), outputByteCount: 12)
        let nonce = try AES.GCM.Nonce(data: nonceBytes.withUnsafeBytes { Data($0) })

        var padded = plaintext
        padded.append(0x02)   // last-record delimiter
        let sealed = try AES.GCM.seal(padded, using: contentKey, nonce: nonce)

        var body = salt
        body.append(contentsOf: [0x00, 0x00, 0x10, 0x00])   // record size 4096
        body.append(UInt8(ephemeralPublic.count))
        body.append(ephemeralPublic)
        body.append(sealed.ciphertext)
        body.append(sealed.tag)
        return body
    }

    // MARK: base64url

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decodeBase64url(_ string: String) -> Data? {
        var s = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 {
            s += "="
        }
        return Data(base64Encoded: s)
    }
}
