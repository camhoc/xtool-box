// SPDX-License-Identifier: GPL-3.0-only
// Remote control: lets a helper (a person on another device, or Claude) drive the terminal through
// one GitHub issue. The app polls the issue's comments with the user's own fine-grained token and
// acts only on comments written by that same account that start with "xtool-box ".
// Commands (first line of a comment):
//   xtool-box run <command>       or "xtool-box run" with the command in the lines below (a ``` block is fine)
//   xtool-box input <text>        a line for the running command's keyboard input
//   xtool-box secret <text>       the same, but the terminal shows •••••• instead of the text
//   xtool-box stop                stops the running command (TERM, then KILL)
//   xtool-box status              app, JIT, distro and Linux state
//   xtool-box screen [chars]      the end of the terminal transcript
//   xtool-box log [app|linux] [lines]
//   xtool-box start               enables the built-in JIT if needed, then starts Linux
// Results come back as comments that start with "xtool-box result" or "xtool-box output".
// It works only while xtool-box is open on screen; iOS pauses apps in the background.

import Foundation
import Security
import SwiftUI
import UIKit

enum RemoteTokenStore {
    private static let service = "XtoolBoxRemote"
    private static let account = "github-token"

    static func token() -> String? {
        var result: AnyObject?
        let status = SecItemCopyMatching([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ] as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        let s = String(decoding: data, as: UTF8.self)
        return s.isEmpty ? nil : s
    }

    static func store(_ token: String?) {
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(item as CFDictionary)
        guard let token, !token.isEmpty else { return }
        var add = item
        add[kSecValueData as String] = Data(token.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}

@MainActor
final class RemoteControl: ObservableObject {
    static let shared = RemoteControl()

    @Published var enabled = UserDefaults.standard.bool(forKey: "remote.enabled") {
        didSet { UserDefaults.standard.set(enabled, forKey: "remote.enabled"); enabled ? begin() : end() }
    }
    @Published var repo = UserDefaults.standard.string(forKey: "remote.repo") ?? "camhoc/xtool-box-remote" {
        didSet { UserDefaults.standard.set(repo, forKey: "remote.repo") }
    }
    @Published var issue = UserDefaults.standard.object(forKey: "remote.issue") as? Int ?? 1 {
        didSet { UserDefaults.standard.set(issue, forKey: "remote.issue") }
    }
    @Published var hasToken = RemoteTokenStore.token() != nil
    @Published var status = "Off"
    @Published var login: String?

    private var task: Task<Void, Never>?
    private var lastID: Int { get { UserDefaults.standard.integer(forKey: "remote.lastID") }
                              set { UserDefaults.standard.set(newValue, forKey: "remote.lastID") } }
    private var etag: String?
    private var remoteJob: String?           // the command a remote "run" started, while it runs
    private var posted = 0                   // how much of that job's output was already posted
    private var lastOutputPost = Date.distantPast
    private var pendingStart = false
    private var lastPhase = ""

    private init() {
        Terminal.shared.onFinish = { command, code, output in
            Task { @MainActor in RemoteControl.shared.finished(command, code, output) }
        }
    }

    func setToken(_ token: String) {
        RemoteTokenStore.store(token.trimmingCharacters(in: .whitespacesAndNewlines))
        hasToken = RemoteTokenStore.token() != nil
        login = nil
        if enabled { end(); begin() }
    }

    /// Called at launch and when the app comes back on screen.
    func resume() {
        guard enabled else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        if task == nil { begin() }
    }
    func pause() { end(); if enabled { status = "Paused (xtool-box is not on screen)" } }

    private func begin() {
        guard task == nil else { return }
        guard hasToken else { status = "Paste a token first."; return }
        status = "Connecting…"
        AppLog.log("remote: on, \(repo)#\(issue)")
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                try? await Task.sleep(nanoseconds: (self.remoteJob != nil || self.pendingStart ? 3 : 5) * 1_000_000_000)
            }
        }
    }

    private func end() {
        task?.cancel(); task = nil
        etag = nil
        if !enabled { status = "Off"; AppLog.log("remote: off") }
    }

    // MARK: Polling

    private func tick() async {
        do {
            if login == nil {
                let (data, _) = try await request("GET", "/user")
                login = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["login"] as? String
                guard login != nil else { throw RemoteError("GitHub did not say who the token belongs to.") }
                if lastID == 0 { try await skipOldComments() }
                try await post("xtool-box result\nRemote control is on (xtool-box \(Self.appVersion)). " + stateLine())
            }
            try await poll()
            try await streamOutput()
            if pendingStart { try await reportStart() }
            status = "On: watching \(repo)#\(issue) as \(login ?? "?")"
        } catch {
            status = "Error: \(error.localizedDescription)"
            AppLog.log("remote: \(error.localizedDescription)")
            try? await Task.sleep(nanoseconds: 10_000_000_000)
        }
    }

    /// When first turned on, old commands in the issue are not run.
    private func skipOldComments() async throws {
        var page = 1
        var newest = 0
        while true {
            let (data, _) = try await request("GET", "/repos/\(repo)/issues/\(issue)/comments?per_page=100&page=\(page)")
            let list = (try JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
            newest = max(newest, list.compactMap { $0["id"] as? Int }.max() ?? 0)
            if list.count < 100 { break }
            page += 1
        }
        lastID = newest
    }

    private func poll() async throws {
        // Comments come oldest first; the newest are on the last page, so ask for that page.
        var path = "/repos/\(repo)/issues/\(issue)/comments?per_page=100"
        let (head, response) = try await request("GET", path, etag: etag)
        if response.statusCode == 304 { return }
        etag = response.value(forHTTPHeaderField: "ETag")
        var comments = (try JSONSerialization.jsonObject(with: head) as? [[String: Any]]) ?? []
        if let link = response.value(forHTTPHeaderField: "Link"),
           let last = link.components(separatedBy: ",").first(where: { $0.contains("rel=\"last\"") }),
           let url = last.split(separator: "<").last?.split(separator: ">").first,
           let page = URLComponents(string: String(url))?.queryItems?.first(where: { $0.name == "page" })?.value {
            path += "&page=\(page)"
            let (data, _) = try await request("GET", path)
            comments = (try JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
        }
        for c in comments {
            guard let id = c["id"] as? Int, id > lastID else { continue }
            lastID = id
            let author = (c["user"] as? [String: Any])?["login"] as? String
            let body = (c["body"] as? String ?? "").replacingOccurrences(of: "\r\n", with: "\n")
            guard author == login, body.hasPrefix("xtool-box "),
                  !body.hasPrefix("xtool-box result"), !body.hasPrefix("xtool-box output") else { continue }
            try? await react(id)
            try await handle(body)
        }
    }

    // MARK: Commands

    private func handle(_ body: String) async throws {
        var lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let first = lines.removeFirst()
        let words = first.split(separator: " ", maxSplits: 2).map(String.init)
        let verb = words.count > 1 ? words[1] : ""
        let rest = words.count > 2 ? words[2] : ""
        AppLog.log("remote: \(verb)")
        let terminal = Terminal.shared
        switch verb {
        case "run":
            var command = rest
            if command.isEmpty {
                command = lines.filter { !$0.hasPrefix("```") }.joined(separator: "\n")
            }
            command = command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !command.isEmpty else { return try await post("xtool-box result\nNo command given.") }
            guard LinuxEngine.shared.phase == .running else {
                return try await post("xtool-box result\nLinux is not running. " + stateLine())
            }
            guard !terminal.busy else {
                return try await post("xtool-box result\nBusy with `\(terminal.current ?? "?")`. Send `xtool-box stop` or wait.")
            }
            terminal.run(command)
            if terminal.busy {
                remoteJob = command
                posted = 0
                lastOutputPost = Date()
            }
        case "input", "secret":
            guard terminal.busy else { return try await post("xtool-box result\nNothing is running.") }
            terminal.send(input: rest, echo: verb == "input")
        case "stop":
            terminal.stop()
        case "status":
            try await post("xtool-box result\n" + stateLine())
        case "screen":
            let n = min(Int(rest) ?? 6000, 60000)
            try await post("xtool-box result\n" + block(String(terminal.transcript.suffix(n))))
        case "log":
            let parts = rest.split(separator: " ").map(String.init)
            let which = parts.first ?? "app"
            let count = min(parts.count > 1 ? Int(parts[1]) ?? 150 : 150, 1000)
            let text: String
            if which == "linux" {
                let t = AppLog.engineTail(count)
                text = t.map { "\($0.name)\n" + $0.text } ?? "No Linux log yet."
            } else {
                text = AppLog.shared.lines.suffix(count).joined(separator: "\n")
            }
            try await post("xtool-box result\n" + block(String(text.suffix(60000))))
        case "start":
            let engine = LinuxEngine.shared
            guard engine.phase == .idle else { return try await post("xtool-box result\n" + stateLine()) }
            engine.refreshJIT()
            pendingStart = true
            lastPhase = ""
            if engine.jitReady {
                engine.start()
            } else if BuiltInJIT.shared.paired {
                BuiltInJIT.shared.enable {
                    engine.refreshJIT()
                    if engine.jitReady { engine.start() }
                }
            } else {
                pendingStart = false
                try await post("xtool-box result\nJIT is off and this device is not paired. Enable JIT on the device.")
            }
        default:
            try await post("xtool-box result\nUnknown command `\(verb)`. Commands: run, input, secret, stop, status, screen, log, start.")
        }
    }

    /// Posts the new output of a remote command every 20 s while it runs (for questions it asks).
    private func streamOutput() async throws {
        guard remoteJob != nil, Date().timeIntervalSince(lastOutputPost) > 20 else { return }
        let out = Terminal.shared.jobOutput
        guard out.count > posted else { return }
        let new = String(out.suffix(out.count - posted))
        posted = out.count
        lastOutputPost = Date()
        try await post("xtool-box output (still running)\n" + block(String(new.suffix(60000))))
    }

    private func finished(_ command: String, _ code: String, _ output: String) {
        guard let job = remoteJob, job == command else { return }
        remoteJob = nil
        let rest = output.count > posted ? String(output.suffix(output.count - posted)) : ""
        let note = posted > 0 ? " (output after the last update)" : ""
        Task {
            try? await post("xtool-box result exit \(code)\n`\(command.prefix(200))`\(note)\n" + block(String(rest.suffix(60000))))
        }
    }

    private func reportStart() async throws {
        let engine = LinuxEngine.shared
        let phase = "\(engine.phase)"
        guard phase != lastPhase else { return }
        lastPhase = phase
        switch engine.phase {
        case .running, .failed, .ended:
            pendingStart = false
            try await post("xtool-box result\n" + stateLine())
        case .idle:
            if !BuiltInJIT.shared.busy, let e = BuiltInJIT.shared.error {
                pendingStart = false
                try await post("xtool-box result\nJIT failed: \(e)")
            }
        case .starting:
            break
        }
    }

    private func stateLine() -> String {
        let engine = LinuxEngine.shared
        let v = LinuxEngine.distroVersions
        var s = "Linux: \(engine.phase)"
        if !engine.status.isEmpty { s += " (\(engine.status))" }
        s += ". JIT: \(engine.jitReady ? "on" : "off"), paired: \(BuiltInJIT.shared.paired ? "yes" : "no")."
        s += " Distro: " + (v.map { "swift \($0["swift"] ?? "?"), xtool \($0["xtool"] ?? "?")" } ?? "not installed") + "."
        if let c = Terminal.shared.current { s += " Running: `\(c.prefix(200))`." }
        s += " iOS \(UIDevice.current.systemVersion)."
        return s
    }

    private func block(_ text: String) -> String {
        "```\n" + text.replacingOccurrences(of: "```", with: "ʼʼʼ") + "\n```"
    }

    static var appVersion: String {
        let i = Bundle.main.infoDictionary
        return "\(i?["CFBundleShortVersionString"] as? String ?? "?") (\(i?["CFBundleVersion"] as? String ?? "?"))"
    }

    // MARK: GitHub

    private func post(_ body: String) async throws {
        let payload = try JSONSerialization.data(withJSONObject: ["body": String(body.prefix(65000))])
        let (_, r) = try await request("POST", "/repos/\(repo)/issues/\(issue)/comments", body: payload)
        guard r.statusCode == 201 else { throw RemoteError("Posting a comment failed (\(r.statusCode)).") }
    }

    private func react(_ id: Int) async throws {
        let payload = try JSONSerialization.data(withJSONObject: ["content": "eyes"])
        _ = try await request("POST", "/repos/\(repo)/issues/comments/\(id)/reactions", body: payload)
    }

    private func request(_ method: String, _ path: String, etag: String? = nil, body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        guard let token = RemoteTokenStore.token() else { throw RemoteError("No token.") }
        guard let url = URL(string: "https://api.github.com" + path) else { throw RemoteError("Bad repository name.") }
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        r.httpMethod = method
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        r.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        r.setValue("xtool-box", forHTTPHeaderField: "User-Agent")
        if let etag { r.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let body { r.httpBody = body; r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await URLSession.shared.data(for: r)
        guard let http = response as? HTTPURLResponse else { throw RemoteError("No answer from GitHub.") }
        if http.statusCode == 401 { throw RemoteError("GitHub refused the token (401). Paste a new one.") }
        if http.statusCode == 403 || http.statusCode == 404 {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String ?? ""
            throw RemoteError("GitHub said \(http.statusCode) \(msg). Check that the token can read and write issues in \(repo), and that issue #\(issue) exists.")
        }
        return (data, http)
    }
}

struct RemoteError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct RemoteControlSection: View {
    @ObservedObject var remote = RemoteControl.shared
    @State private var token = ""

    var body: some View {
        Section(header: Text("Remote control"),
                footer: Text("Lets a helper run commands here through one GitHub issue, using your own token. Only comments written by the token's account that start with \"xtool-box \" are run. It works while xtool-box is open on screen, and the screen stays on while it is on.")) {
            Toggle("Remote control", isOn: $remote.enabled)
            Text(remote.status).font(.footnote).foregroundStyle(.secondary)
            TextField("owner/repo", text: $remote.repo)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Stepper("Issue #\(remote.issue)", value: $remote.issue, in: 1...100000)
            SecureField(remote.hasToken ? "Token saved (paste to replace)" : "Paste the GitHub token", text: $token)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            if !token.isEmpty {
                Button("Save token") { remote.setToken(token); token = "" }
            }
            if remote.hasToken {
                Button("Remove token", role: .destructive) { remote.setToken(""); remote.enabled = false }
            }
        }
        .onChange(of: remote.enabled) { _, on in UIApplication.shared.isIdleTimerDisabled = on || LinuxEngine.shared.phase != .idle }
    }
}
