import AVFoundation
import Foundation

enum ClipStorage {
    static var libraryDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Clippy/Clips", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var indexURL: URL {
        libraryDirectory.deletingLastPathComponent().appendingPathComponent("clips.json")
    }
}

@MainActor
final class ClipManager: ObservableObject {
    static let shared = ClipManager()

    @Published private(set) var clips: [Clip] = []

    private var indexURL: URL { ClipStorage.indexURL }

    private init() {
        loadClips()
    }

    func loadClips() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([Clip].self, from: data) else {
            clips = []
            return
        }
        clips = decoded.filter { FileManager.default.fileExists(atPath: $0.fileURL.path) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func addClip(from sourceURL: URL, duration: TimeInterval, stems: [ClipExporter.ExportedStem] = []) async throws -> Clip {
        guard await ClipExporter.isPlayableVideo(at: sourceURL) else {
            throw ClipManagerError.unplayableExport
        }
        let fileName = "clip_\(UUID().uuidString).mov"
        let destination = ClipStorage.libraryDirectory.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: sourceURL, to: destination)
        guard await ClipExporter.isPlayableVideo(at: destination) else {
            try? FileManager.default.removeItem(at: destination)
            throw ClipManagerError.unplayableExport
        }
        var clip = Clip(duration: duration, fileName: fileName)
        clip.audioStems = copyStems(stems, for: clip)
        clips.insert(clip, at: 0)
        saveIndex()
        return clip
    }

    enum ClipManagerError: LocalizedError {
        case unplayableExport

        var errorDescription: String? {
            "The exported clip could not be verified as playable video."
        }
    }

    private func copyStems(_ stems: [ClipExporter.ExportedStem], for clip: Clip) -> [ClipAudioStem]? {
        guard !stems.isEmpty else { return nil }
        try? FileManager.default.createDirectory(at: clip.stemsDirectory, withIntermediateDirectories: true)
        var copied: [ClipAudioStem] = []
        for (index, stem) in stems.enumerated() {
            let fileName = "\(index).m4a"
            let destination = clip.stemsDirectory.appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: destination)
            guard (try? FileManager.default.copyItem(at: stem.url, to: destination)) != nil else { continue }
            copied.append(ClipAudioStem(id: stem.source.id, name: stem.source.name, bundleID: stem.source.bundleID, fileName: fileName))
        }
        guard copied.contains(where: { $0.id == AudioStemSource.otherID }) else {
            try? FileManager.default.removeItem(at: clip.stemsDirectory)
            return nil
        }
        return copied
    }

    func clip(withID id: UUID) -> Clip? {
        clips.first { $0.id == id }
    }

    func saveEdit(_ edit: ClipEdit?, for clipID: UUID) {
        guard let index = clips.firstIndex(where: { $0.id == clipID }) else { return }
        let duration = clips[index].duration
        clips[index].edit = edit.flatMap { $0.isNeutral(forDuration: duration) ? nil : $0 }
        saveIndex()
    }

    func setUpload(_ upload: ClipUploadInfo, for clipID: UUID) {
        guard let index = clips.firstIndex(where: { $0.id == clipID }) else { return }
        clips[index].upload = upload
        saveIndex()
    }

    func deleteClip(_ clip: Clip) {
        try? FileManager.default.removeItem(at: clip.fileURL)
        try? FileManager.default.removeItem(at: clip.stemsDirectory)
        clips.removeAll { $0.id == clip.id }
        saveIndex()
    }

    func renameClip(_ clip: Clip, title: String) {
        guard let index = clips.firstIndex(where: { $0.id == clip.id }) else { return }
        clips[index].title = title
        saveIndex()
    }

    func revealInFinder(_ clip: Clip) {
        NSWorkspace.shared.activateFileViewerSelecting([clip.fileURL])
    }

    /// Saves the clip to a file the user picks. Edited clips are rendered with their trim and volumes.
    func exportClip(_ clip: Clip, edit: ClipEdit? = nil, onError: ((String) -> Void)? = nil) {
        let edit = edit ?? clip.edit
        let needsRender = edit.map { !$0.isNeutral(forDuration: clip.duration) } ?? false
        let panel = NSSavePanel()
        panel.allowedContentTypes = needsRender ? [.mpeg4Movie] : [.quickTimeMovie]
        let baseName = clip.title
            .components(separatedBy: CharacterSet(charactersIn: "/:\\"))
            .joined(separator: "-")
        panel.nameFieldStringValue = baseName + (needsRender ? ".mp4" : ".mov")
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            try? FileManager.default.removeItem(at: url)
            guard needsRender, let edit else {
                do {
                    try FileManager.default.copyItem(at: clip.fileURL, to: url)
                } catch {
                    onError?(error.localizedDescription)
                }
                return
            }
            Task { @MainActor in
                do {
                    try await ClipRenderer.render(clip: clip, edit: edit, to: url, purpose: .file)
                } catch {
                    onError?(error.localizedDescription)
                }
            }
        }
    }

    private func saveIndex() {
        guard let data = try? JSONEncoder().encode(clips) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }
}

import AppKit
