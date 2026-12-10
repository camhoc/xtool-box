// SPDX-License-Identifier: GPL-3.0-or-later
// Built-in JIT, as in Madeira (app/Madeira/JITSetup.swift): the pairing file lives in the
// Keychain, and the JIT helper extension attaches to xtool-box with it, with no StikDebug app.

import Foundation
import Security
import SwiftUI

/// This device's remote pairing file (RPPairing plist), kept in the Keychain, this device only.
enum PairingFileStore {
    private static let service = "XtoolBoxJITPairing"
    private static let account = "rppairing"

    static var isStored: Bool { (try? data()) != nil }

    static func data() throws -> Data {
        var result: AnyObject?
        let status = SecItemCopyMatching([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ] as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data, !data.isEmpty else {
            throw NSError(domain: "XtoolBoxJIT", code: 11, userInfo: [NSLocalizedDescriptionKey: "No pairing file is stored. Pair this device first."])
        }
        return data
    }

    /// Validates an RPPairing plist (as StikDebug and Madeira use) and stores it.
    static func store(_ data: Data) throws {
        guard !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let d = plist as? [String: Any],
              let pub = d["public_key"] as? Data, pub.count == 32,
              let priv = d["private_key"] as? Data, priv.count == 32,
              let id = d["identifier"] as? String, !id.isEmpty else {
            throw NSError(domain: "XtoolBoxJIT", code: 10, userInfo: [NSLocalizedDescriptionKey: "That is not a remote pairing file (RPPairing plist)."])
        }
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(item as CFDictionary)
        var add = item
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: "XtoolBoxJIT", code: 12, userInfo: [NSLocalizedDescriptionKey: "The pairing file could not be saved in the Keychain (\(status)). Unlock the device and try again."])
        }
    }

    static func importFile(_ url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try store(Data(contentsOf: url))
    }
}

@MainActor
final class BuiltInJIT: ObservableObject {
    static let shared = BuiltInJIT()

    @Published var paired = PairingFileStore.isStored
    @Published var busy = false
    @Published var status: String?
    @Published var error: String?
    @Published var loopback: String?

    var available: Bool { MadeiraBuiltInJIT.isAvailable }

    func storeOnDevicePairing(_ data: Data) throws {
        try PairingFileStore.store(data)
        paired = true
        AppLog.log("jit: on-device pairing stored")
    }

    func importPairing(_ url: URL) {
        do {
            try PairingFileStore.importFile(url)
            paired = true
            error = nil
            AppLog.log("jit: pairing file imported")
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Whether lockdownd answers through the loopback VPN (LocalDevVPN or Madeira's VPN).
    func checkLoopback() {
        LoopbackProbe.check(timeout: 0.6) { result in
            self.loopback = result.reachable
                ? "Loopback VPN: connected (\(Int(result.milliseconds)) ms)"
                : "Loopback VPN: not reachable (\(result.detail)). Turn on LocalDevVPN (or Madeira's VPN), on Wi-Fi."
            AppLog.log("jit: loopback \(result.reachable ? "ok" : "failed"): \(result.detail)")
        }
    }

    /// Asks the helper to attach to xtool-box and run the JIT script, then waits for the debugger.
    func enable(onReady: @escaping () -> Void) {
        if let reason = MadeiraBuiltInJIT.unavailableReason { error = reason; return }
        run(onReady: onReady)
    }

    private func run(onReady: @escaping () -> Void) {
        guard let pairing = try? PairingFileStore.data() else { error = "Pair this device first."; return }
        guard let script = Bundle.main.url(forResource: "madeira-jit", withExtension: "js").flatMap({ try? Data(contentsOf: $0) }) else {
            error = "The JIT script is missing from this build."; return
        }
        busy = true
        error = nil
        status = "Starting the JIT helper…"
        AppLog.log("jit: built-in enable for pid \(getpid())")
        var finished = false
        let deadline = Date().addingTimeInterval(90)
        func poll() {
            guard !finished else { return }
            if jp_is_debugged() && jp_is_traced() {
                finished = true
                busy = false
                status = "JIT is on."
                AppLog.log("jit: built-in helper attached")
                onReady()
            } else if Date() > deadline {
                finished = true
                busy = false
                error = "The JIT helper did not attach within 90 seconds. Check the loopback VPN, then try again."
                AppLog.log("jit: built-in helper did not attach in 90 s")
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { poll() }
            }
        }
        MadeiraBuiltInJIT.send(.enable(targetPID: getpid(), pairingData: pairing, scriptBase64: script.base64EncodedString()),
                               started: { [weak self] in
                                   self?.status = "Waiting for the JIT helper to attach…"
                                   poll()
                               },
                               completion: { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let response):
                AppLog.log("jit: helper says: \(response.message)")
                if !response.success && !finished {
                    finished = true
                    busy = false
                    error = response.message
                }
            case .failure(let failure):
                if !finished {
                    finished = true
                    busy = false
                    error = failure.localizedDescription
                }
            }
        })
    }
}
