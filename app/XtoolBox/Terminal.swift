// SPDX-License-Identifier: GPL-3.0-only
// The terminal: sends one command at a time to the guest agent (agent.sh) through files in
// /home/user/.xtool-box/jobs, and shows what the command prints.

import Foundation

final class Terminal: ObservableObject {
    static let shared = Terminal()

    @Published var transcript = ""
    @Published var busy = false
    @Published var current: String?

    private var job: URL?
    private var offset: UInt64 = 0
    private var timer: Timer?
    private var counter = 0
    private let limit = 400_000
    /// Output of the running command alone (for remote control), and who to tell when it ends.
    private(set) var jobOutput = ""
    var onFinish: ((_ command: String, _ code: String, _ output: String) -> Void)?

    func run(_ command: String) {
        let command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty, !busy else { return }
        if command == "clear" { transcript = ""; return }
        counter += 1
        let id = String(format: "%06d", counter)
        let base = LinuxEngine.jobs.appendingPathComponent(id)
        let tmp = LinuxEngine.jobs.appendingPathComponent(id + ".tmp")
        do {
            try FileManager.default.createDirectory(at: LinuxEngine.jobs, withIntermediateDirectories: true)
            try (command + "\n").write(to: tmp, atomically: true, encoding: .utf8)
            // The agent only picks up *.cmd, so the rename makes the command appear whole.
            try FileManager.default.moveItem(at: tmp, to: base.appendingPathExtension("cmd"))
        } catch {
            append("\n[could not send the command: \(error.localizedDescription)]\n")
            return
        }
        append("\n$ \(command)\n")
        AppLog.log("terminal: $ \(command)")
        job = base
        offset = 0
        jobOutput = ""
        busy = true
        current = command
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in self?.poll() }
    }

    /// A line typed while a command runs goes to its keyboard input (e.g. xtool's login questions).
    func send(input: String, echo: Bool = true) {
        guard busy, let job else { return }
        let url = job.appendingPathExtension("in")
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        handle.write(Data((input + "\n").utf8))
        append(echo ? input + "\n" : "••••••\n")
    }

    func stop() {
        guard busy, let job else { return }
        FileManager.default.createFile(atPath: job.appendingPathExtension("kill").path, contents: nil)
        append("^C\n")
    }

    private func poll() {
        guard let job else { return }
        readOutput(job.appendingPathExtension("out"))
        let rcURL = job.appendingPathExtension("rc")
        if let rc = try? String(contentsOf: rcURL, encoding: .utf8) {
            readOutput(job.appendingPathExtension("out"))
            let code = rc.trimmingCharacters(in: .whitespacesAndNewlines)
            if code != "0" { append("[exit \(code)]\n") }
            AppLog.log("terminal: exit \(code)")
            timer?.invalidate(); timer = nil
            let finished = current ?? ""
            busy = false
            current = nil
            onFinish?(finished, code, jobOutput)
            for ext in ["out", "rc"] { try? FileManager.default.removeItem(at: job.appendingPathExtension(ext)) }
            self.job = nil
        }
    }

    private func readOutput(_ url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        handle.seek(toFileOffset: offset)
        let data = handle.readDataToEndOfFile()
        guard !data.isEmpty else { return }
        offset += UInt64(data.count)
        let text = Self.clean(String(decoding: data, as: UTF8.self))
        jobOutput += text
        if jobOutput.count > 200_000 { jobOutput = String(jobOutput.suffix(150_000)) }
        append(text)
    }

    private func append(_ text: String) {
        transcript += text
        if transcript.count > limit { transcript = String(transcript.suffix(limit * 3 / 4)) }
    }

    /// Drops terminal colour codes and turns carriage-return progress lines into their last state.
    static func clean(_ text: String) -> String {
        var out = text.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: "\r\n", with: "\n")
        out = out.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.split(separator: "\r").last.map(String.init) ?? "" }
            .joined(separator: "\n")
        return out
    }
}
