// SPDX-License-Identifier: GPL-3.0-only
// Downloads the newest published Linux distro (or takes one picked in Files) and installs it.

import Foundation
import UIKit

final class Distro: NSObject, ObservableObject, URLSessionDownloadDelegate {
    static let shared = Distro()

    @Published var versions = LinuxEngine.distroVersions
    @Published var working = false
    @Published var progress: Double = 0
    @Published var status = ""

    private var session: URLSession?
    private var manifest: DistroManifest?
    private var continuation: CheckedContinuation<URL, Error>?

    var installed: Bool { versions != nil }

    // MARK: Download

    func download() {
        guard !working else { return }
        working = true
        progress = 0
        status = "Looking for the newest distro…"
        Task {
            do {
                let (manifest, archiveURL) = try await newestRelease()
                await MainActor.run {
                    self.manifest = manifest
                    self.status = "Downloading \(ByteCountFormatter.string(fromByteCount: manifest.size, countStyle: .file))…"
                }
                let file = try await fetch(archiveURL)
                try await install(file, expectedSHA: manifest.sha256, deleteAfter: true)
            } catch {
                await MainActor.run { self.fail(error) }
            }
        }
    }

    private func newestRelease() async throws -> (DistroManifest, URL) {
        struct Asset: Decodable { let name: String; let browser_download_url: URL }
        struct Release: Decodable { let tag_name: String; let draft: Bool; let assets: [Asset] }
        var request = URLRequest(url: DistroInstaller.releases)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, _) = try await URLSession.shared.data(for: request)
        let releases = try JSONDecoder().decode([Release].self, from: data)
        for release in releases where !release.draft {
            guard let json = release.assets.first(where: { $0.name.hasPrefix("xtool-box-distro") && $0.name.hasSuffix(".json") }) else { continue }
            let (manifestData, _) = try await URLSession.shared.data(from: json.browser_download_url)
            let manifest = try JSONDecoder().decode(DistroManifest.self, from: manifestData)
            guard let archive = release.assets.first(where: { $0.name == manifest.file }) else { continue }
            return (manifest, archive.browser_download_url)
        }
        throw DistroError.message("No published distro was found yet. Use Install from Files with a distro from the Actions build.")
    }

    private func fetch(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<URL, Error>) in
            continuation = c
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForResource = 6 * 3600
            session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            session?.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : (manifest?.size ?? 0)
        guard total > 0 else { return }
        DispatchQueue.main.async { self.progress = Double(totalBytesWritten) / Double(total) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The temporary file disappears after this call: move it now.
        let target = LinuxEngine.support.appendingPathComponent("distro-download.tar.xz")
        do {
            try FileManager.default.createDirectory(at: LinuxEngine.support, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: location, to: target)
            continuation?.resume(returning: target)
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            continuation?.resume(throwing: error)
            continuation = nil
        }
        session.finishTasksAndInvalidate()
    }

    // MARK: Install from Files

    func installFromFile(_ url: URL) {
        guard !working else { return }
        working = true
        progress = 0
        status = "Copying the file…"
        Task {
            do {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                try await install(url, expectedSHA: nil, deleteAfter: false)
            } catch {
                await MainActor.run { self.fail(error) }
            }
        }
    }

    // MARK: Install

    private func install(_ archive: URL, expectedSHA: String?, deleteAfter: Bool) async throws {
        await MainActor.run { UIApplication.shared.isIdleTimerDisabled = true }
        defer { DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = false } }
        if let expectedSHA {
            await MainActor.run { self.status = "Checking the download…"; self.progress = 0 }
            let sha = try DistroInstaller.sha256(of: archive)
            guard sha == expectedSHA else { throw DistroError.message("The download is damaged (checksum mismatch). Try again.") }
        }
        let fm = FileManager.default
        let size = (try? fm.attributesOfItem(atPath: archive.path)[.size] as? Int64) ?? 0
        let distro = LinuxEngine.support.appendingPathComponent("distro", isDirectory: true)
        let fresh = LinuxEngine.support.appendingPathComponent("distro.new", isDirectory: true)
        try? fm.removeItem(at: fresh)
        await MainActor.run { self.status = "Unpacking Linux (this takes a few minutes)…" }
        var last = Date.distantPast
        let result = try DistroInstaller.unpack(tarXZ: archive, into: fresh.appendingPathComponent("root")) { read in
            guard size > 0, Date().timeIntervalSince(last) > 0.25 else { return }
            last = Date()
            DispatchQueue.main.async { self.progress = Double(read) / Double(size) }
        }
        // The new root replaces the old one only once it is complete. /home/user is not in it.
        try? fm.removeItem(at: distro)
        try fm.moveItem(at: fresh, to: distro)
        if deleteAfter { try? fm.removeItem(at: archive) }
        await MainActor.run {
            self.versions = LinuxEngine.distroVersions
            self.working = false
            self.progress = 1
            self.status = "Installed: \(result.files) files, \(result.links) links."
        }
    }

    private func fail(_ error: Error) {
        working = false
        status = error.localizedDescription
    }
}
