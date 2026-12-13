import Foundation
import UIKit

/// Uploads finished recordings to the MuseKnock Worker, using the exact same
/// contract as the existing "ててトーク" shortcut:
///   POST https://museknock.santailingmu1.workers.dev/v1/audio
///   Authorization: Bearer <token>
///   X-Audio-Recorded-At: <ISO8601>
///   Body: the raw audio file
/// Recordings live in the Pending folder until the upload succeeds, so a
/// failed upload never loses audio; pending files are retried on app launch.
final class Uploader: ObservableObject {
    static let shared = Uploader()

    static let endpoint = URL(string: "https://museknock.santailingmu1.workers.dev/v1/audio")!

    @Published private(set) var pendingCount: Int = 0
    @Published private(set) var isUploading = false
    @Published var lastError: String?

    private init() { refreshPendingCount() }

    static var pendingDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Pending", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func pendingFiles() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: pendingDirectory, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return files.filter { $0.pathExtension == "m4a" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func refreshPendingCount() {
        pendingCount = Self.pendingFiles().count
    }

    /// Upload one file. On success the file is deleted; on failure it stays pending.
    func upload(fileURL: URL, recordedAt: Date) async -> Bool {
        guard let token = KeychainStore.loadToken(), !token.isEmpty else {
            await MainActor.run { self.lastError = "トークンが未設定です（設定タブで入力してください）" }
            return false
        }
        await MainActor.run { self.isUploading = true }
        defer { Task { @MainActor in self.isUploading = false } }

        // Keep the upload alive if the user locks the screen or switches
        // apps right after speaking (background-task grace, ~30 s).
        let bgTask = await MainActor.run {
            UIApplication.shared.beginBackgroundTask(withName: "AudioUpload") {}
        }
        defer {
            if bgTask != .invalid {
                Task { @MainActor in UIApplication.shared.endBackgroundTask(bgTask) }
            }
        }

        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        request.setValue(formatter.string(from: recordedAt), forHTTPHeaderField: "X-Audio-Recorded-At")
        request.setValue("audio/mp4", forHTTPHeaderField: "Content-Type")

        do {
            let (_, response) = try await URLSession.shared.upload(for: request, fromFile: fileURL)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                await MainActor.run { self.lastError = "送信失敗（HTTP \(code)）。ファイルは保持されています" }
                return false
            }
            try? FileManager.default.removeItem(at: fileURL)
            await MainActor.run {
                self.lastError = nil
                self.refreshPendingCount()
            }
            return true
        } catch {
            await MainActor.run { self.lastError = "送信失敗（通信エラー）。ファイルは保持されています" }
            return false
        }
    }

    /// Retry everything pending. The recorded-at timestamp is recovered from
    /// the file name (audio_yyyyMMdd_HHmmss.m4a, local time).
    func retryPending() async {
        for file in Self.pendingFiles() {
            let date = Self.recordedAt(from: file) ?? Date()
            _ = await upload(fileURL: file, recordedAt: date)
        }
        await MainActor.run { self.refreshPendingCount() }
    }

    static func fileName(for date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return "audio_\(f.string(from: date)).m4a"
    }

    static func recordedAt(from file: URL) -> Date? {
        let name = file.deletingPathExtension().lastPathComponent
        guard name.hasPrefix("audio_") else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f.date(from: String(name.dropFirst("audio_".count)))
    }
}
