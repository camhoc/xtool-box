// SPDX-License-Identifier: GPL-3.0-only
// Downloads the newest published Linux distro (or takes one picked in Files) and installs it.
// The download is a background URLSession download: it goes on when the screen locks or the app
// is in the background, resumes after a dropped connection, and survives the app being closed.

import Foundation
import UIKit

final class Distro: NSObject, ObservableObject, URLSessionDownloadDelegate {
    static let shared = Distro()
    static let sessionID = "com.camhoc.xtoolbox.distro"

    @Published var versions = LinuxEngine.distroVersions
    @Published var working = false
    @Published var downloading = false
    @Published var paused = false
    @Published var progress: Double = 0
    @Published var status = ""

    /// Set by the app delegate when iOS wakes the app for finished background transfers.
    var backgroundCompletion: (() -> Void)?

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        config.timeoutIntervalForResource = 24 * 3600
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }()

    private var task: URLSessionDownloadTask?
    private var retries = 0
    private var lastBytes: Int64 = 0
    private var lastTime = Date()
    private var lastData = Date()
    private var speed: Double = 0
    private var stallTimer: Timer?

    private static var resumeFile: URL { LinuxEngine.support.appendingPathComponent("distro-download.resume") }
    private static let manifestKey = "pendingDistroManifest"

    var installed: Bool { versions != nil }

    private var pendingManifest: DistroManifest? {
        get { UserDefaults.standard.data(forKey: Self.manifestKey).flatMap { try? JSONDecoder().decode(DistroManifest.self, from: $0) } }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: Self.manifestKey) }
            else { UserDefaults.standard.removeObject(forKey: Self.manifestKey) }
        }
    }

    /// At launch: reattach to a download that was running when the app was closed.
    func reconnect() {
        session.getAllTasks { tasks in
            guard let running = tasks.compactMap({ $0 as? URLSessionDownloadTask }).first else {
                if FileManager.default.fileExists(atPath: Self.resumeFile.path), self.pendingManifest != nil {
                    DispatchQueue.main.async {
                        self.paused = true
                        self.status = "The download was interrupted. Tap Resume download to continue where it stopped."
                    }
                }
                return
            }
            AppLog.log("download: reattached to the running background download")
            self.task = running
            DispatchQueue.main.async {
                self.working = true
                self.downloading = true
                self.status = "Downloading (continuing in the background)…"
                self.startStallTimer()
                UIApplication.shared.isIdleTimerDisabled = true
            }
        }
    }

    // MARK: Download

    func download() {
        guard !working else { return }
        working = true
        downloading = true
        paused = false
        progress = 0
        retries = 0
        status = "Looking for the newest distro…"
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            do {
                let (manifest, archiveURL) = try await newestRelease()
                AppLog.log("download: \(manifest.file), \(manifest.size) bytes, from \(archiveURL.absoluteString)")
                let resume = (pendingManifest?.sha256 == manifest.sha256) ? try? Data(contentsOf: Self.resumeFile) : nil
                pendingManifest = manifest
                await MainActor.run {
                    self.status = resume == nil ? "Starting the download…" : "Resuming the download…"
                    self.start(url: archiveURL, resumeData: resume)
                }
            } catch {
                AppLog.log("download: could not start: \(error.localizedDescription)")
                await MainActor.run { self.fail(error) }
            }
        }
    }

    private func start(url: URL?, resumeData: Data?) {
        let t: URLSessionDownloadTask
        if let resumeData {
            t = session.downloadTask(withResumeData: resumeData)
            AppLog.log("download: resuming with saved resume data (\(resumeData.count) bytes)")
        } else if let url {
            t = session.downloadTask(with: url)
        } else { return }
        try? FileManager.default.removeItem(at: Self.resumeFile)
        task = t
        lastBytes = 0
        lastTime = Date()
        lastData = Date()
        speed = 0
        t.resume()
        startStallTimer()
    }

    func pause() {
        task?.cancel(byProducingResumeData: { data in
            if let data { self.saveResume(data) }
            AppLog.log("download: paused by the user")
        })
    }

    func resumeDownload() {
        guard !working else { return }
        working = true
        downloading = true
        paused = false
        UIApplication.shared.isIdleTimerDisabled = true
        if let data = try? Data(contentsOf: Self.resumeFile) {
            status = "Resuming the download…"
            start(url: nil, resumeData: data)
        } else {
            working = false
            download()
        }
    }

    private func saveResume(_ data: Data) {
        try? FileManager.default.createDirectory(at: LinuxEngine.support, withIntermediateDirectories: true)
        try? data.write(to: Self.resumeFile)
    }

    private func newestRelease() async throws -> (DistroManifest, URL) {
        struct Asset: Decodable { let name: String; let browser_download_url: URL }
        struct Release: Decodable { let tag_name: String; let draft: Bool; let assets: [Asset] }
        var request = URLRequest(url: DistroInstaller.releases)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw DistroError.message("GitHub answered \(http.statusCode) when asked for the releases. Try again in a few minutes.")
        }
        let releases = try JSONDecoder().decode([Release].self, from: data)
        for release in releases where !release.draft {
            guard let json = release.assets.first(where: { $0.name.hasPrefix("xtool-box-distro") && $0.name.hasSuffix(".json") }) else { continue }
            let (manifestData, _) = try await URLSession.shared.data(from: json.browser_download_url)
            let manifest = try JSONDecoder().decode(DistroManifest.self, from: manifestData)
            guard let archive = release.assets.first(where: { $0.name == manifest.file }) else { continue }
            AppLog.log("download: newest release \(release.tag_name)")
            return (manifest, archive.browser_download_url)
        }
        throw DistroError.message("No published distro was found yet. Use Install from Files instead.")
    }

    private func startStallTimer() {
        stallTimer?.invalidate()
        stallTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            guard let self, self.downloading else { return }
            let quiet = Date().timeIntervalSince(self.lastData)
            if quiet >= 60 {
                self.status = "No data for \(Int(quiet)) s. Still trying; check the connection. Downloads continue in the background."
                if Int(quiet) % 120 < 15 { AppLog.log("download: no data for \(Int(quiet)) s") }
            }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData written: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : (pendingManifest?.size ?? 0)
        let now = Date()
        lastData = now
        let dt = now.timeIntervalSince(lastTime)
        guard dt >= 1 || totalBytesWritten == total else { return }
        if lastBytes > 0 || dt < 30 {
            let instant = Double(totalBytesWritten - lastBytes) / max(dt, 0.001)
            speed = speed == 0 ? instant : speed * 0.7 + instant * 0.3
        }
        lastBytes = totalBytesWritten
        lastTime = now
        let mb = { (b: Int64) in String(format: "%.0f", Double(b) / 1_000_000) }
        var text = "Downloading \(mb(totalBytesWritten)) of \(mb(total)) MB"
        if speed > 0 {
            text += String(format: " · %.1f MB/s", speed / 1_000_000)
            let left = Double(total - totalBytesWritten) / speed
            if left.isFinite, left > 0 { text += " · about \(left < 90 ? "\(Int(left)) s" : "\(Int(left / 60)) min") left" }
        }
        let fraction = total > 0 ? Double(totalBytesWritten) / Double(total) : 0
        DispatchQueue.main.async {
            self.progress = fraction
            self.status = text
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The temporary file disappears after this call: move it now.
        let target = LinuxEngine.support.appendingPathComponent("distro-download.tar.xz")
        do {
            try FileManager.default.createDirectory(at: LinuxEngine.support, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: location, to: target)
        } catch {
            AppLog.log("download: could not keep the finished file: \(error.localizedDescription)")
            DispatchQueue.main.async { self.fail(error) }
            return
        }
        let http = downloadTask.response as? HTTPURLResponse
        AppLog.log("download: finished, HTTP \(http?.statusCode ?? 0)")
        let manifest = pendingManifest
        DispatchQueue.main.async {
            self.downloading = false
            self.stallTimer?.invalidate()
            Task {
                do {
                    try await self.install(target, expectedSHA: manifest?.sha256, deleteAfter: true)
                    self.pendingManifest = nil
                } catch {
                    AppLog.log("install: failed: \(error.localizedDescription)")
                    await MainActor.run { self.fail(error) }
                }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let ns = error as NSError
        let cancelledByUser = ns.code == NSURLErrorCancelled
        if let data = ns.userInfo[NSURLSessionDownloadTaskResumeData] as? Data { saveResume(data) }
        AppLog.log("download: stopped: \(ns.domain) \(ns.code) \(ns.localizedDescription)")
        let canResume = FileManager.default.fileExists(atPath: Self.resumeFile.path)
        if !cancelledByUser, canResume, retries < 5 {
            retries += 1
            DispatchQueue.main.async { self.status = "Connection dropped. Resuming in 5 s (try \(self.retries) of 5)…" }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                if let data = try? Data(contentsOf: Self.resumeFile) { self.start(url: nil, resumeData: data) }
            }
            return
        }
        DispatchQueue.main.async {
            self.working = false
            self.downloading = false
            self.paused = canResume
            self.stallTimer?.invalidate()
            UIApplication.shared.isIdleTimerDisabled = false
            self.status = cancelledByUser ? "Paused." : "The download stopped: \(ns.localizedDescription)"
            if canResume { self.status += " Tap Resume download to continue where it stopped." }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }

    // MARK: Install from Files

    func installFromFile(_ url: URL) {
        guard !working else { return }
        working = true
        progress = 0
        status = "Opening the file…"
        AppLog.log("install: from file \(url.lastPathComponent)")
        Task {
            do {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                try await install(url, expectedSHA: nil, deleteAfter: false)
            } catch {
                AppLog.log("install: failed: \(error.localizedDescription)")
                await MainActor.run { self.fail(error) }
            }
        }
    }

    // MARK: Install

    private func install(_ archive: URL, expectedSHA: String?, deleteAfter: Bool) async throws {
        await MainActor.run {
            self.working = true
            UIApplication.shared.isIdleTimerDisabled = true
        }
        // A little extra time if the user leaves the app; unpacking still needs the app open.
        let background = await MainActor.run { UIApplication.shared.beginBackgroundTask(withName: "unpack") }
        defer {
            DispatchQueue.main.async {
                UIApplication.shared.isIdleTimerDisabled = false
                UIApplication.shared.endBackgroundTask(background)
            }
        }
        let fm = FileManager.default
        let size = (try? fm.attributesOfItem(atPath: archive.path)[.size] as? Int64) ?? 0
        AppLog.log("install: \(archive.lastPathComponent), \(size) bytes")
        if let expectedSHA {
            await MainActor.run { self.status = "Checking the download…"; self.progress = 0 }
            let sha = try DistroInstaller.sha256(of: archive)
            guard sha == expectedSHA else {
                try? fm.removeItem(at: archive)
                throw DistroError.message("The download is damaged (checksum mismatch). Tap Download again.")
            }
            AppLog.log("install: checksum OK")
        }
        let distro = LinuxEngine.support.appendingPathComponent("distro", isDirectory: true)
        let fresh = LinuxEngine.support.appendingPathComponent("distro.new", isDirectory: true)
        try? fm.removeItem(at: fresh)
        await MainActor.run { self.status = "Unpacking Linux (several minutes; keep xtool-box open)…" }
        var last = Date.distantPast
        let started = Date()
        let result = try DistroInstaller.unpack(tarXZ: archive, into: fresh.appendingPathComponent("root")) { read in
            guard size > 0, Date().timeIntervalSince(last) > 0.5 else { return }
            last = Date()
            let fraction = Double(read) / Double(size)
            DispatchQueue.main.async {
                self.progress = fraction
                self.status = String(format: "Unpacking Linux… %.0f%% (keep xtool-box open)", fraction * 100)
            }
        }
        // The new root replaces the old one only once it is complete. /home/user is not in it.
        try? fm.removeItem(at: distro)
        try fm.moveItem(at: fresh, to: distro)
        if deleteAfter { try? fm.removeItem(at: archive) }
        AppLog.log("install: done in \(Int(Date().timeIntervalSince(started))) s: \(result.files) files, \(result.links) links, \(result.directories) folders")
        await MainActor.run {
            self.versions = LinuxEngine.distroVersions
            self.working = false
            self.paused = false
            self.progress = 1
            self.status = "Installed: \(result.files) files, \(result.links) links."
        }
    }

    private func fail(_ error: Error) {
        working = false
        downloading = false
        stallTimer?.invalidate()
        UIApplication.shared.isIdleTimerDisabled = false
        status = error.localizedDescription
    }
}
