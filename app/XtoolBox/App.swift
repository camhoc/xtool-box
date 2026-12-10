// SPDX-License-Identifier: GPL-3.0-only
// xtool-box: build iOS apps on the device with xtool, on Madeira's Linux engine.

import SwiftUI
import UniformTypeIdentifiers

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        if identifier == Distro.sessionID { Distro.shared.backgroundCompletion = completionHandler }
        Distro.shared.reconnect()
    }
}

@main
struct XtoolBoxApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    init() {
        LinuxEngine.launch()
        let info = Bundle.main.infoDictionary ?? [:]
        AppLog.log("xtool-box \(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?")) started, \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)")
        if let v = LinuxEngine.distroVersions { AppLog.log("distro installed: \(v)") } else { AppLog.log("no distro installed yet") }
        Distro.shared.reconnect()
    }
    var body: some Scene {
        WindowGroup { RootView() }
    }
}

struct RootView: View {
    @ObservedObject var engine = LinuxEngine.shared
    @ObservedObject var distro = Distro.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            Group {
                if engine.phase == .running {
                    TerminalView()
                } else {
                    SetupView()
                }
            }
            .navigationTitle("xtool-box")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink { LogView() } label: { Image(systemName: "doc.text.magnifyingglass") }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink { SettingsView() } label: { Image(systemName: "gearshape") }
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { engine.refreshJIT(); RemoteControl.shared.resume() }
            if phase == .background { RemoteControl.shared.pause() }
        }
        .onAppear { RemoteControl.shared.resume() }
    }
}

// MARK: - Setup

struct SetupView: View {
    @ObservedObject var engine = LinuxEngine.shared
    @ObservedObject var distro = Distro.shared
    @ObservedObject var jit = BuiltInJIT.shared
    @ObservedObject var pairing = OnDevicePairing.shared
    @State private var importing = false
    @State private var importingPairing = false   // what the importer is for; kept until the next pick

    var body: some View {
        List {
            Section {
                Text("Runs Debian Linux with Swift and xtool on this device, through Madeira's Linux engine. It is the same as using xtool in WSL on a PC.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("1. Linux distro") {
                if let v = distro.versions {
                    Label("Installed: Swift \(v["swift"] ?? "?"), xtool \(v["xtool"] ?? "?"), Debian \(v["debian"] ?? "?")", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                if distro.working {
                    ProgressView(value: distro.progress)
                    Text(distro.status).font(.footnote).monospacedDigit()
                    if distro.downloading { Button("Pause download") { distro.pause() } }
                } else {
                    if distro.paused { Button("Resume download") { distro.resumeDownload() } }
                    Button(distro.installed ? "Download the newest distro again" : "Download and install (890 MB)") { distro.download() }
                    Button("Install from Files (.tar.xz)") { importingPairing = false; importing = true }
                    if !distro.status.isEmpty { Text(distro.status).font(.footnote).foregroundStyle(.secondary) }
                }
            }
            Section("2. JIT") {
                if engine.jitReady {
                    Label("JIT is on", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    if !jit.paired {
                        if OnDevicePairing.isSupported {
                            Button("Pair this device (once)") { OnDevicePairing.shared.start() }
                                .disabled(pairing.active)
                            OnDevicePairingPanel()
                        }
                        Button("Import a pairing file instead") { importingPairing = true; importing = true }
                    } else {
                        Button(jit.busy ? "Enabling JIT…" : "Enable JIT (built-in)") {
                            jit.enable { engine.refreshJIT() }
                        }
                        .disabled(jit.busy)
                    }
                    if let s = jit.status, jit.busy { Text(s).font(.footnote) }
                    if let e = jit.error { Text(e).font(.footnote).foregroundStyle(.red) }
                    if let l = jit.loopback { Text(l).font(.footnote).foregroundStyle(.secondary) }
                    Button("Check the loopback VPN") { jit.checkLoopback() }.font(.footnote)
                    Button("Use StikDebug instead") { engine.enableJIT() }.font(.footnote)
                    Text("Built-in JIT needs LocalDevVPN (or Madeira's VPN) connected, on Wi-Fi or with no network, not cellular data. Open xtool-box from the Home Screen.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("3. Start Linux") {
                switch engine.phase {
                case .idle:
                    Button("Start Linux") { engine.start() }
                        .disabled(!engine.jitReady || !distro.installed)
                case .starting:
                    HStack { ProgressView(); Text("Starting… the first start can take a minute.") }
                case .running:
                    Text("Running")
                case .ended(let code):
                    Text("Linux ended (status \(code)). Close xtool-box from the app switcher and open it again.")
                case .failed(let message):
                    Text(message).foregroundStyle(.red)
                }
                if !engine.status.isEmpty { Text(engine.status).font(.footnote).foregroundStyle(.secondary) }
            }
            Section("Files") {
                Text("Your Linux home folder is Files › On My iPhone › xtool-box › home. Put Xcode.xip there for xtool setup; your projects and built IPAs are there too. Logs: the button at the top left, or xtool-box › logs.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        // One importer for both (SwiftUI honours only one fileImporter per view).
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            guard case .success(let url) = result else { return }
            if importingPairing { jit.importPairing(url) } else { distro.installFromFile(url) }
        }
        .onAppear { if !engine.jitReady { jit.checkLoopback() } }
    }
}

// MARK: - Terminal

struct TerminalView: View {
    @ObservedObject var terminal = Terminal.shared
    @ObservedObject var engine = LinuxEngine.shared
    @State private var line = ""
    @State private var secret = false
    @FocusState private var focused: Bool

    private let shortcuts: [(String, String)] = [
        ("Versions", "swift --version; xtool --version"),
        ("xtool setup", "xtool setup"),
        ("New app", "xtool new Hello"),
        ("Build IPA", "cd ~/Hello && xtool dev build --ipa"),
        ("Folder", "pwd; ls -la"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    Text(terminal.transcript.isEmpty ? engine.status : terminal.transcript)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                    Color.clear.frame(height: 1).id("end")
                }
                .background(Color.black)
                .foregroundStyle(Color.green)
                .onChange(of: terminal.transcript) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(shortcuts, id: \.0) { item in
                        Button(item.0) { terminal.run(item.1) }
                            .buttonStyle(.bordered).disabled(terminal.busy)
                    }
                }.padding(.horizontal, 8)
            }.padding(.vertical, 6)
            HStack {
                Group {
                    if secret {
                        SecureField(terminal.busy ? "Input (hidden)" : "Command", text: $line)
                    } else {
                        TextField(terminal.busy ? "Input for the running command" : "Command", text: $line)
                    }
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(.body, design: .monospaced))
                .focused($focused)
                .onSubmit(submit)
                Button { secret.toggle() } label: { Image(systemName: secret ? "eye.slash" : "eye") }
                if terminal.busy {
                    Button("Stop", role: .destructive) { terminal.stop() }
                }
                Button("Send", action: submit)
            }
            .padding(8)
        }
    }

    private func submit() {
        let text = line
        line = ""
        if terminal.busy { terminal.send(input: text, echo: !secret) } else { terminal.run(text) }
        secret = false
        focused = true
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var engine = LinuxEngine.shared

    var body: some View {
        Form {
            Section(footer: Text("Takes effect at the next start of Linux. The JIT size is reserved when the app opens, so close and reopen the app after changing it.")) {
                Stepper("JIT memory: \(engine.arenaMB) MB", value: $engine.arenaMB, in: 256...1536, step: 128)
                Stepper("Linux RAM before swap: \(engine.ramBudgetMB) MB", value: $engine.ramBudgetMB, in: 1024...8192, step: 256)
                Stepper("Swap file: \(engine.swapMB == 0 ? "off" : "\(engine.swapMB) MB")", value: $engine.swapMB, in: 0...8192, step: 1024)
            }
            .onChange(of: engine.arenaMB) { _, v in UserDefaults.standard.set(v, forKey: "arenaMB") }
            .onChange(of: engine.ramBudgetMB) { _, v in UserDefaults.standard.set(v, forKey: "ramBudgetMB") }
            .onChange(of: engine.swapMB) { _, v in UserDefaults.standard.set(v, forKey: "swapMB") }
            RemoteControlSection()
            Section("About") {
                Text("xtool-box is GPL-3.0. The Linux engine is from Madeira (LKD from voile-lkd, FEX). Swift is from swift.org and xtool from xtool-org. Apple's SDK is never included: xtool setup makes it from your own Xcode.xip.")
                    .font(.footnote)
            }
        }
        .navigationTitle("Settings")
    }
}
