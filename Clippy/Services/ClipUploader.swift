import AppKit
import Foundation

/// Uploads clips to clippy.asia so they can be shared as https://clippy.asia/clip/<clip uuid>.
///
/// The site never receives the video itself: it hands back signed upload instructions for its storage,
/// the app sends the files there directly, then tells the site the upload is complete.
@MainActor
final class ClipUploader: ObservableObject {
    static let shared = ClipUploader()

    enum State: Equatable {
        case rendering(Double)
        case uploading(Double)
        case finishing
        case done(URL)
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .rendering, .uploading, .finishing: return true
            case .done, .failed: return false
            }
        }
    }

    @Published private(set) var states: [UUID: State] = [:]

    /// Where the API lives. clippy.asia redirects to www, so call www directly. Can be overridden with
    /// `defaults write com.clippy.app clippyAPIBase http://localhost:3000` for local testing.
    static var apiBase: URL {
        if let override = UserDefaults.standard.string(forKey: "clippyAPIBase"),
           let url = URL(string: override) {
            return url
        }
        return URL(string: "https://www.clippy.asia")!
    }

    private init() {}

    func state(for clipID: UUID) -> State? {
        states[clipID]
    }

    func clearState(for clipID: UUID) {
        if states[clipID]?.isBusy == false {
            states[clipID] = nil
        }
    }

    @discardableResult
    func upload(clip: Clip, edit: ClipEdit) async -> URL? {
        guard states[clip.id]?.isBusy != true else { return nil }
        let clipID = clip.id
        states[clipID] = .rendering(0)

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clippy-upload-\(clip.shareID)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        do {
            let timeline = try await ClipRenderer.makeTimeline(for: clip)
            let videoURL = workDir.appendingPathComponent("video.mp4")
            try await ClipRenderer.render(timeline: timeline, edit: edit, to: videoURL, purpose: .web) { progress in
                Task { @MainActor in
                    if case .rendering = self.states[clipID] {
                        self.states[clipID] = .rendering(progress)
                    }
                }
            }
            let poster = await ClipRenderer.posterJPEG(timeline: timeline, edit: edit)
            let posterURL = workDir.appendingPathComponent("poster.jpg")
            if let poster { try poster.write(to: posterURL) }

            let videoBytes = Self.fileSize(videoURL)
            let size = timeline.naturalSize
            let duration = timeline.timeRange(for: edit).duration.seconds
            let existingToken = ClipManager.shared.clip(withID: clipID)?.upload?.token ?? clip.upload?.token

            states[clipID] = .uploading(0)
            let session = try await createSession(
                clip: clip,
                duration: duration,
                size: size,
                videoBytes: videoBytes,
                posterBytes: poster.map { Int64($0.count) },
                token: existingToken
            )
            let token = session.token ?? existingToken
            guard let token else { throw UploadError.server("The server did not return an upload token.") }

            let posterBytes = poster.map { Int64($0.count) } ?? 0
            let total = Double(videoBytes + posterBytes)
            let videoResult = try await put(file: videoURL, using: session.uploads.video) { sent in
                Task { @MainActor in
                    self.states[clipID] = .uploading(min(Double(sent) / max(total, 1), 0.99))
                }
            }
            var posterResult: BlobPutResponse?
            if poster != nil, let posterUpload = session.uploads.poster {
                posterResult = try? await put(file: posterURL, using: posterUpload) { sent in
                    Task { @MainActor in
                        self.states[clipID] = .uploading(min(Double(videoBytes + sent) / max(total, 1), 0.99))
                    }
                }
            }

            states[clipID] = .finishing
            let pageURL = try await complete(
                clip: clip,
                token: token,
                duration: duration,
                size: size,
                videoURL: videoResult.url,
                posterURL: posterResult?.url
            )

            ClipManager.shared.setUpload(ClipUploadInfo(pageURL: pageURL.absoluteString, token: token, uploadedAt: Date()), for: clipID)
            states[clipID] = .done(pageURL)
            ClippyDebugLog.shared.log("Upload", "Uploaded \(clip.shareID) → \(pageURL.absoluteString)")
            return pageURL
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            ClippyDebugLog.shared.log("Upload", "Upload of \(clip.shareID) failed: \(message)")
            states[clipID] = .failed(message)
            return nil
        }
    }

    // MARK: - API

    enum UploadError: LocalizedError {
        case server(String)

        var errorDescription: String? {
            switch self {
            case .server(let message): return message
            }
        }
    }

    struct UploadInstruction: Decodable {
        let url: URL
        let method: String
        let headers: [String: String]
    }

    private struct CreateResponse: Decodable {
        struct Uploads: Decodable {
            let video: UploadInstruction
            let poster: UploadInstruction?
        }

        let id: String
        let pageUrl: URL
        let token: String?
        let uploads: Uploads
    }

    private struct CompleteResponse: Decodable {
        let id: String
        let pageUrl: URL
    }

    private struct BlobPutResponse: Decodable {
        let url: String
    }

    private struct ErrorResponse: Decodable {
        let error: String
    }

    private func createSession(
        clip: Clip,
        duration: TimeInterval,
        size: CGSize,
        videoBytes: Int64,
        posterBytes: Int64?,
        token: String?
    ) async throws -> CreateResponse {
        var body: [String: Any] = [
            "id": clip.shareID,
            "title": clip.title,
            "duration": duration,
            "width": Int(size.width),
            "height": Int(size.height),
            "videoBytes": videoBytes
        ]
        if let posterBytes { body["posterBytes"] = posterBytes }
        let request = try jsonRequest(path: "api/clips", body: body, token: token)
        return try await send(request)
    }

    private func complete(
        clip: Clip,
        token: String,
        duration: TimeInterval,
        size: CGSize,
        videoURL: String,
        posterURL: String?
    ) async throws -> URL {
        var body: [String: Any] = [
            "title": clip.title,
            "duration": duration,
            "width": Int(size.width),
            "height": Int(size.height),
            "recordedAt": ISO8601DateFormatter().string(from: clip.createdAt),
            "videoUrl": videoURL
        ]
        if let posterURL { body["posterUrl"] = posterURL }
        let request = try jsonRequest(path: "api/clips/\(clip.shareID)/complete", body: body, token: token)
        let response: CompleteResponse = try await send(request)
        return response.pageUrl
    }

    private func jsonRequest(path: String, body: [String: Any], token: String?) throws -> URLRequest {
        var request = URLRequest(url: Self.apiBase.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Clippy-macOS", forHTTPHeaderField: "User-Agent")
        if let token { request.setValue(token, forHTTPHeaderField: "x-clip-token") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 30
        return request
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.check(response, data: data)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func put(
        file: URL,
        using instruction: UploadInstruction,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws -> BlobPutResponse {
        var request = URLRequest(url: instruction.url)
        request.httpMethod = instruction.method
        request.timeoutInterval = 600
        for (name, value) in instruction.headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let delegate = UploadProgressDelegate(onProgress: onProgress)
        let (data, response) = try await URLSession.shared.upload(for: request, fromFile: file, delegate: delegate)
        try Self.check(response, data: data)
        return try JSONDecoder().decode(BlobPutResponse.self, from: data)
    }

    private static func check(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw UploadError.server("No response from clippy.asia.") }
        guard (200..<300).contains(http.statusCode) else {
            if let error = try? JSONDecoder().decode(ErrorResponse.self, from: data) {
                throw UploadError.server(error.error)
            }
            throw UploadError.server("clippy.asia returned HTTP \(http.statusCode).")
        }
    }

    private static func fileSize(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }
}

private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let onProgress: @Sendable (Int64) -> Void

    init(onProgress: @escaping @Sendable (Int64) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        onProgress(totalBytesSent)
    }
}
