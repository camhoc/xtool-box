// SPDX-License-Identifier: GPL-3.0-only
// The app's own log: what the app did (downloads, installs, JIT, engine start), with times.
// Kept in Files › xtool-box › logs › app.log and shown on the Log screen.

import Foundation
import SwiftUI

final class AppLog: ObservableObject {
    static let shared = AppLog()

    @Published private(set) var lines: [String] = []
    private let queue = DispatchQueue(label: "xtool-box.log")
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static var file: URL { LinuxEngine.logs.appendingPathComponent("app.log") }

    private init() {
        try? FileManager.default.createDirectory(at: LinuxEngine.logs, withIntermediateDirectories: true)
        // Start each launch with the previous log moved aside, so app.log is this launch.
        let fm = FileManager.default
        let previous = LinuxEngine.logs.appendingPathComponent("app-previous.log")
        if fm.fileExists(atPath: Self.file.path) {
            try? fm.removeItem(at: previous)
            try? fm.moveItem(at: Self.file, to: previous)
        }
        fm.createFile(atPath: Self.file.path, contents: nil)
    }

    static func log(_ message: String) { shared.add(message) }

    private func add(_ message: String) {
        let line = "\(formatter.string(from: Date())) \(message)"
        queue.async {
            if let h = try? FileHandle(forWritingTo: Self.file) {
                h.seekToEndOfFile()
                h.write(Data((line + "\n").utf8))
                try? h.close()
            }
        }
        DispatchQueue.main.async {
            self.lines.append(line)
            if self.lines.count > 2000 { self.lines.removeFirst(500) }
        }
    }

    /// The newest engine log (Linux output), last `count` lines.
    static func engineTail(_ count: Int = 200) -> (name: String, text: String)? {
        let fm = FileManager.default
        guard let name = ((try? fm.contentsOfDirectory(atPath: LinuxEngine.logs.path)) ?? [])
            .filter({ $0.hasPrefix("linux-") }).sorted().last else { return nil }
        let url = LinuxEngine.logs.appendingPathComponent(name)
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let size = h.seekToEndOfFile()
        h.seek(toFileOffset: size > 256_000 ? size - 256_000 : 0)
        let text = String(decoding: h.readDataToEndOfFile(), as: UTF8.self)
        return (name, text.split(separator: "\n", omittingEmptySubsequences: false).suffix(count).joined(separator: "\n"))
    }
}

struct LogView: View {
    @ObservedObject var log = AppLog.shared
    @State private var showEngine = false
    @State private var engine: (name: String, text: String)?

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $showEngine) {
                Text("App").tag(false)
                Text("Linux engine").tag(true)
            }
            .pickerStyle(.segmented)
            .padding(8)
            ScrollViewReader { proxy in
                ScrollView {
                    Text(showEngine ? (engine.map { "\($0.name)\n\n\($0.text)" } ?? "No engine log yet. It appears after Start Linux.")
                                    : log.lines.joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                    Color.clear.frame(height: 1).id("end")
                }
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: log.lines.count) { _, _ in if !showEngine { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: showEngine) { _, _ in engine = AppLog.engineTail(); proxy.scrollTo("end", anchor: .bottom) }
            }
        }
        .navigationTitle("Log")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { engine = AppLog.engineTail() } label: { Image(systemName: "arrow.clockwise") }
                if showEngine, let name = engine?.name {
                    ShareLink(item: LinuxEngine.logs.appendingPathComponent(name))
                } else {
                    ShareLink(item: AppLog.file)
                }
            }
        }
        .onAppear { engine = AppLog.engineTail() }
    }
}
