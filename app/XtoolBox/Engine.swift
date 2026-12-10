// SPDX-License-Identifier: GPL-3.0-only
// Madeira's Linux engine (ObeliskCore: LKD + FEX), with nothing else: no Wine, no display server,
// no Direct3D. It runs the Debian x86-64 distro and, in it, the guest agent (agent.sh) that the
// terminal talks to. The start sequence follows Madeira's ObeliskLinux.swift and ObeliskHello:
// JIT region from StikDebug below 64 GiB, arena opened, debugger detached, execution probe, run.

import Foundation
import UIKit

final class LinuxEngine: ObservableObject {
    static let shared = LinuxEngine()

    enum Phase: Equatable {
        case idle               // Linux not started in this launch
        case starting
        case running            // agent answered
        case ended(Int32)       // the guest ended; the app must restart for another run
        case failed(String)
    }

    @Published var phase: Phase = .idle
    @Published var status = ""
    @Published var jitReady = jp_is_debugged() && jp_is_traced()
    @Published var arenaMB = UserDefaults.standard.object(forKey: "arenaMB") as? Int ?? 1024
    @Published var swapMB = UserDefaults.standard.object(forKey: "swapMB") as? Int ?? 4096
    @Published var ramBudgetMB = UserDefaults.standard.object(forKey: "ramBudgetMB") as? Int ?? 4500

    // MARK: Folders

    static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    /// The guest's /home/user. In Documents, so it shows in the Files app (Xcode.xip goes here,
    /// and xtool's IPAs come out here).
    static var home: URL { documents.appendingPathComponent("home", isDirectory: true) }
    static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("xtool-box", isDirectory: true)
    }
    static var root: URL { support.appendingPathComponent("distro/root", isDirectory: true) }
    static var logs: URL { documents.appendingPathComponent("logs", isDirectory: true) }
    static var jobs: URL { home.appendingPathComponent(".xtool-box/jobs", isDirectory: true) }

    static var distroVersions: [String: String]? {
        guard let text = try? String(contentsOf: root.appendingPathComponent("etc/xtool-box/versions"), encoding: .utf8) else { return nil }
        var out: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { out[parts[0]] = parts[1] }
        }
        return out
    }

    // MARK: ObeliskCore

    private typealias Done = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Void
    private struct Core {
        typealias Version = @convention(c) () -> UInt32
        typealias Arena = @convention(c) (UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<CChar>?, Int) -> UnsafePointer<CChar>?
        typealias Run = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<UnsafePointer<CChar>?>?, Int32, Done?, UnsafeMutableRawPointer?) -> Int32
        typealias Probe = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Int32
        typealias SizeSetter = @convention(c) (Int) -> Void
        typealias StageSetter = @convention(c) (UnsafePointer<CChar>?) -> Void
        let arena: Arena
        let run: Run
        let probe: Probe
        let setCodeCacheMax: SizeSetter
        let setStage: StageSetter

        init() throws {
            guard let path = Bundle.main.privateFrameworksURL?.appendingPathComponent("ObeliskCore.framework/ObeliskCore").path,
                  let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
                let why = dlerror().map { String(cString: $0) } ?? "not bundled"
                throw EngineError.message("The Linux engine (ObeliskCore) could not load: \(why)")
            }
            func symbol<T>(_ name: String, _: T.Type) throws -> T {
                guard let p = dlsym(handle, name) else { throw EngineError.message("The Linux engine has no \(name).") }
                return unsafeBitCast(p, to: T.self)
            }
            let version = try symbol("md_obelisk_abi_version", Version.self)()
            guard version >= 5 else { throw EngineError.message("Linux engine ABI \(version) is too old (need 5).") }
            arena = try symbol("md_obelisk_arena_open", Arena.self)
            run = try symbol("md_obelisk_run", Run.self)
            probe = try symbol("md_obelisk_jit_probe", Probe.self)
            setCodeCacheMax = try symbol("md_obelisk_set_code_cache_max", SizeSetter.self)
            setStage = try symbol("md_obelisk_set_stage", StageSetter.self)
        }
    }

    enum EngineError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let t) = self { return t }; return nil }
    }

    private var core: Core?

    /// Called once at launch, before anything else maps memory.
    static func launch() {
        jp_capture_launch_state()
        let mb = UserDefaults.standard.object(forKey: "arenaMB") as? Int ?? 1024
        _ = xb_reserve_low(mb << 20)
    }

    // MARK: JIT (StikDebug)

    func enableJIT() {
        guard let script = Bundle.main.url(forResource: "madeira-jit", withExtension: "js").flatMap({ try? Data(contentsOf: $0) }),
              let bundleID = Bundle.main.bundleIdentifier else {
            status = "The JIT script is missing from this build."
            return
        }
        var c = URLComponents()
        c.scheme = "stikdebug"
        c.host = "enable-jit"
        c.queryItems = [
            URLQueryItem(name: "bundle-id", value: bundleID),
            URLQueryItem(name: "pid", value: String(getpid())),
            URLQueryItem(name: "script-data", value: script.base64EncodedString()),
        ]
        guard let url = c.url else { return }
        status = "Opening StikDebug…"
        AppLog.log("jit: opening StikDebug")
        UIApplication.shared.open(url, options: [:]) { ok in
            if !ok { self.status = "StikDebug is not installed, or it refused the request." ; return }
            self.waitForDebugger(deadline: Date().addingTimeInterval(90))
        }
    }

    private func waitForDebugger(deadline: Date) {
        if jp_is_debugged() && jp_is_traced() {
            jitReady = true
            status = "JIT is on."
            AppLog.log("jit: debugger attached")
            return
        }
        if Date() > deadline {
            status = "StikDebug did not attach within 90 seconds. Check its pairing file and VPN, then try again."
            AppLog.log("jit: no debugger after 90 s")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.waitForDebugger(deadline: deadline) }
    }

    func refreshJIT() { jitReady = jp_is_debugged() && jp_is_traced() }

    // MARK: Start Linux

    func start() {
        guard phase == .idle else { return }
        refreshJIT()
        guard !jp_traced_at_launch() else {
            phase = .failed("This launch was started from a debugger (Xcode). Open xtool-box from the Home Screen.")
            return
        }
        guard jitReady else { status = "Enable JIT first."; return }
        guard Self.distroVersions != nil else { status = "Install the Linux distro first."; return }
        let loaded: Core
        do { loaded = try Core() } catch { phase = .failed(error.localizedDescription); return }
        core = loaded
        phase = .starting
        status = "Preparing JIT memory…"
        UserDefaults.standard.set(arenaMB, forKey: "arenaMB")
        UserDefaults.standard.set(swapMB, forKey: "swapMB")
        UserDefaults.standard.set(ramBudgetMB, forKey: "ramBudgetMB")
        UIApplication.shared.isIdleTimerDisabled = true
        let arenaBytes = arenaMB << 20, swap = Int32(swapMB), budget = ramBudgetMB
        AppLog.log("linux: starting, JIT \(arenaMB) MB, swap \(swapMB) MB, RAM budget \(budget) MB")

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let log = try Self.prepareFolders()
                jp_install_trap_fallback()
                xb_release_low()
                guard let rx = JIT26PrepareRegion(nil, arenaBytes) else {
                    if jp_is_traced() { JIT26Detach() }
                    throw EngineError.message("StikDebug did not give a JIT region of \(arenaBytes >> 20) MB. Try a smaller JIT size in Settings.")
                }
                guard UInt(bitPattern: rx) + UInt(arenaBytes) <= 0x10_0000_0000 else {
                    if jp_is_traced() { JIT26Detach() }
                    throw EngineError.message(String(format: "The JIT region landed at 0x%lx, above 64 GiB, where JIT code does not run. Close the app from the app switcher and try again.", UInt(bitPattern: rx)))
                }
                var details = [CChar](repeating: 0, count: 1024)
                if let error = loaded.arena(rx, arenaBytes, &details, details.count) {
                    if jp_is_traced() { JIT26Detach() }
                    throw EngineError.message(String(cString: error) + ": " + String(cString: details))
                }
                // The engine needs no debugger once its arena is open (Madeira and ObeliskHello).
                AppLog.log(String(format: "linux: JIT region 0x%lx, arena open", UInt(bitPattern: rx)))
                JIT26Detach()
                guard let rw = jp_make_rw_alias(rx, 16384), loaded.probe(rx, rw) == 42 else {
                    throw EngineError.message("The JIT execution check did not return 42.")
                }
                loaded.setCodeCacheMax(192 << 20)
                "xtool-box".withCString { loaded.setStage($0) }

                // Settings Madeira and ObeliskHello run Linux with (memory, futex parking, caches).
                for (key, value) in [
                    ("LKD_SWAP_MIN_MB", "1"), ("LKD_RAM_BUDGET_MB", String(budget)), ("LKD_FS_CACHE", "1"),
                    ("OBH_JIT_PARK_FUTEX", "1"), ("OBH_CONTEXT_CAPS", "4"), ("OBH_LOOKUP_VM_GB", "4"),
                    ("FEXDARWIN_TRACE", "0"),
                ] { setenv(key, value, 1) }
                for key in ["FEXDARWIN_ROOT_RO", "OBH_NO_ARENA", "OBH_TRACE_SIGNALS", "OBH_FEX_CONFIG", "LKD_SWAP_DONOR"] { unsetenv(key) }
                let home = Self.home.path
                guard !home.contains(":"), !home.contains(";") else { throw EngineError.message("The home path contains a mount separator.") }
                setenv("FEXDARWIN_BIND", "/home/user=\(home)", 1)

                let args = ["/bin/bash", "/home/user/.xtool-box/agent.sh"]
                let strings = args.map { strdup($0)! }
                defer { strings.forEach { free($0) } }
                var argv: [UnsafePointer<CChar>?] = strings.map { UnsafePointer($0) }
                argv.append(nil)
                DispatchQueue.main.async { self.status = "Starting Linux…" }
                AppLog.log("linux: JIT probe OK; running agent, log \(log.lastPathComponent)")
                let rc = Self.root.path.withCString { root in
                    log.path.withCString { logPath in
                        argv.withUnsafeBufferPointer { buffer in
                            loaded.run(root, logPath, buffer.baseAddress, swap, { _, code in
                                DispatchQueue.main.async { LinuxEngine.shared.ended(code) }
                            }, nil)
                        }
                    }
                }
                guard rc == 0 else { throw EngineError.message("The Linux engine refused to start (\(rc)).") }
                self.waitForAgent(deadline: Date().addingTimeInterval(600))
            } catch {
                AppLog.log("linux: failed: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.phase = .failed(error.localizedDescription + " Close the app from the app switcher before trying again.")
                    UIApplication.shared.isIdleTimerDisabled = false
                }
            }
        }
    }

    private func waitForAgent(deadline: Date) {
        let ready = Self.jobs.appendingPathComponent("ready")
        if let text = try? String(contentsOf: ready, encoding: .utf8) {
            AppLog.log("linux: \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
            DispatchQueue.main.async {
                if self.phase == .starting { self.phase = .running }
                self.status = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return
        }
        if Date() > deadline {
            DispatchQueue.main.async { self.status = "Linux started, but the terminal agent has not answered after 10 minutes. See Files › xtool-box › logs." }
            return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { self.waitForAgent(deadline: deadline) }
    }

    private func ended(_ code: Int32) {
        AppLog.log("linux: ended with status \(code)")
        phase = .ended(code)
        status = "Linux ended (status \(code)). Close xtool-box from the app switcher and open it again to start Linux again."
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// Home, jobs folder, the agent script, and a fresh log file. Returns the log path.
    private static func prepareFolders() throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: jobs, withIntermediateDirectories: true)
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        // Old jobs from an earlier launch.
        for name in (try? fm.contentsOfDirectory(atPath: jobs.path)) ?? [] where name != "cwd" {
            try? fm.removeItem(at: jobs.appendingPathComponent(name))
        }
        guard let agent = Bundle.main.url(forResource: "agent", withExtension: "sh") else {
            throw EngineError.message("agent.sh is missing from this build.")
        }
        let target = home.appendingPathComponent(".xtool-box/agent.sh")
        try? fm.removeItem(at: target)
        try fm.copyItem(at: agent, to: target)
        // Guest temporary files live in the distro's /tmp.
        try fm.createDirectory(at: root.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        chmod(root.appendingPathComponent("tmp").path, 0o1777)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let log = logs.appendingPathComponent("linux-\(stamp).log")
        // Keep the last 5 logs.
        let old = ((try? fm.contentsOfDirectory(atPath: logs.path)) ?? []).filter { $0.hasPrefix("linux-") }.sorted()
        for name in old.dropLast(4) { try? fm.removeItem(at: logs.appendingPathComponent(name)) }
        return log
    }
}
