import AppKit
import AVFoundation
import CoreMedia
import Foundation

/// One adjustable audio source in a clip: an app, "Other apps", all system audio, or the microphone.
struct ClipAudioChannel: Identifiable, Equatable {
    enum Kind: Equatable {
        case app
        case otherApps
        case system
        case microphone
    }

    let key: String
    let name: String
    let bundleID: String?
    let kind: Kind

    var id: String { key }
}

/// Builds a playable, editable timeline for a clip and renders it to a file with trim and volumes applied.
enum ClipRenderer {
    enum Purpose {
        /// A local file saved by the user.
        case file
        /// An MP4 for clippy.asia: H.264/AAC, at most 1080p, with the index at the front for streaming.
        case web
    }

    enum RenderError: LocalizedError {
        case missingVideo
        case exportFailed(String?)

        var errorDescription: String? {
            switch self {
            case .missingVideo: return "This clip's video file is missing or unreadable."
            case .exportFailed(let detail): return detail ?? "Could not render the clip."
            }
        }
    }

    /// Every audio source is inserted twice, because AVFoundation volume only goes from 0 to 1.
    /// Giving each copy half the gain lets volumes reach 200% without an audio tap.
    private static let copiesPerChannel = 2

    final class Timeline {
        let composition: AVMutableComposition
        let duration: TimeInterval
        let channels: [ClipAudioChannel]
        let naturalSize: CGSize
        private let tracks: [String: [AVMutableCompositionTrack]]
        /// Asset tracks only hold their asset weakly; keep the sources alive alongside the composition.
        private let sourceAssets: [AVAsset]

        fileprivate init(
            composition: AVMutableComposition,
            duration: TimeInterval,
            channels: [ClipAudioChannel],
            naturalSize: CGSize,
            tracks: [String: [AVMutableCompositionTrack]],
            sourceAssets: [AVAsset]
        ) {
            self.sourceAssets = sourceAssets
            self.composition = composition
            self.duration = duration
            self.channels = channels
            self.naturalSize = naturalSize
            self.tracks = tracks
        }

        func audioMix(for edit: ClipEdit) -> AVAudioMix {
            var parameters: [AVMutableAudioMixInputParameters] = []
            for channel in channels {
                let gain = min(max(edit.volume(for: channel.key), 0), ClipEdit.maxVolume)
                for track in tracks[channel.key] ?? [] {
                    let params = AVMutableAudioMixInputParameters(track: track)
                    params.setVolume(gain / Float(copiesPerChannel), at: .zero)
                    parameters.append(params)
                }
            }
            let mix = AVMutableAudioMix()
            mix.inputParameters = parameters
            return mix
        }

        func timeRange(for edit: ClipEdit) -> CMTimeRange {
            let start = min(max(0, edit.trimStart), duration)
            let end = min(max(start + 0.1, edit.trimEnd), duration)
            return CMTimeRange(
                start: CMTime(seconds: start, preferredTimescale: 600),
                end: CMTime(seconds: end, preferredTimescale: 600)
            )
        }
    }

    static func makeTimeline(for clip: Clip) async throws -> Timeline {
        let asset = AVURLAsset(url: clip.fileURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let sourceVideo = try await asset.loadTracks(withMediaType: .video).first else {
            throw RenderError.missingVideo
        }
        let assetDuration = try await asset.load(.duration)
        let fullRange = CMTimeRange(start: .zero, duration: assetDuration)

        let composition = AVMutableComposition()
        guard let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw RenderError.missingVideo
        }
        let videoRange = CMTimeRangeGetIntersection(try await sourceVideo.load(.timeRange), otherRange: fullRange)
        try videoTrack.insertTimeRange(videoRange, of: sourceVideo, at: videoRange.start)
        videoTrack.preferredTransform = try await sourceVideo.load(.preferredTransform)
        let naturalSize = try await sourceVideo.load(.naturalSize)

        let audio = try await asset.loadTracks(withMediaType: .audio).sorted { $0.trackID < $1.trackID }
        var sourceAssets: [AVAsset] = [asset]
        var channels: [ClipAudioChannel] = []
        var tracks: [String: [AVMutableCompositionTrack]] = [:]

        func add(_ source: AVAssetTrack, as channel: ClipAudioChannel) async {
            guard let available = try? await source.load(.timeRange) else { return }
            let range = CMTimeRangeGetIntersection(available, otherRange: fullRange)
            guard range.duration.seconds > 0 else { return }
            var copies: [AVMutableCompositionTrack] = []
            for _ in 0..<copiesPerChannel {
                guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
                      (try? track.insertTimeRange(range, of: source, at: range.start)) != nil else { continue }
                copies.append(track)
            }
            guard !copies.isEmpty else { return }
            tracks[channel.key] = copies
            channels.append(channel)
        }

        let stems = clip.availableStems
        var usedStems = false
        if !stems.isEmpty {
            let ordered = stems.filter { $0.id != AudioStemSource.otherID } + stems.filter { $0.id == AudioStemSource.otherID }
            for stem in ordered {
                let stemAsset = AVURLAsset(url: clip.stemURL(stem), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                guard let source = try? await stemAsset.loadTracks(withMediaType: .audio).first else { continue }
                sourceAssets.append(stemAsset)
                let isOther = stem.id == AudioStemSource.otherID
                await add(source, as: ClipAudioChannel(
                    key: stem.id,
                    name: stem.name,
                    bundleID: stem.bundleID,
                    kind: isOther ? .otherApps : .app
                ))
            }
            usedStems = channels.contains { $0.kind == .otherApps }
            if !usedStems {
                // Without "Other apps" the stems can't stand in for system audio; start over with the full mix.
                for key in tracks.keys { tracks[key]?.forEach { composition.removeTrack($0) } }
                tracks = [:]
                channels = []
            }
        }
        if !usedStems, let system = audio.first {
            await add(system, as: ClipAudioChannel(key: ClipAudioKey.system, name: "System audio", bundleID: nil, kind: .system))
        }
        if audio.count >= 2 {
            await add(audio[1], as: ClipAudioChannel(key: ClipAudioKey.microphone, name: "Microphone", bundleID: nil, kind: .microphone))
        }

        return Timeline(
            composition: composition,
            duration: assetDuration.seconds,
            channels: channels,
            naturalSize: naturalSize,
            tracks: tracks,
            sourceAssets: sourceAssets
        )
    }

    /// Renders the clip with its trim and volumes applied.
    static func render(
        clip: Clip,
        edit: ClipEdit,
        to url: URL,
        purpose: Purpose,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        let timeline = try await makeTimeline(for: clip)
        try await render(timeline: timeline, edit: edit, to: url, purpose: purpose, onProgress: onProgress)
    }

    static func render(
        timeline: Timeline,
        edit: ClipEdit,
        to url: URL,
        purpose: Purpose,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        try? FileManager.default.removeItem(at: url)
        let preset: String
        switch purpose {
        case .file: preset = AVAssetExportPresetHighestQuality
        case .web: preset = AVAssetExportPreset1920x1080
        }
        guard let exporter = AVAssetExportSession(asset: timeline.composition, presetName: preset) else {
            throw RenderError.exportFailed("This Mac can't encode the clip.")
        }
        exporter.timeRange = timeline.timeRange(for: edit)
        exporter.audioMix = timeline.audioMix(for: edit)
        exporter.shouldOptimizeForNetworkUse = purpose == .web

        let progressTask = Task {
            for await state in exporter.states(updateInterval: 0.25) {
                if case .exporting(let progress) = state {
                    onProgress?(progress.fractionCompleted)
                }
            }
        }
        defer { progressTask.cancel() }
        do {
            try await exporter.export(to: url, as: .mp4)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw RenderError.exportFailed(error.localizedDescription)
        }
        onProgress?(1)
    }

    /// A JPEG still from shortly after the trimmed start, for link previews.
    static func posterJPEG(timeline: Timeline, edit: ClipEdit, maxWidth: CGFloat = 1280) async -> Data? {
        let range = timeline.timeRange(for: edit)
        let offset = min(0.5, range.duration.seconds / 2)
        let time = range.start + CMTime(seconds: offset, preferredTimescale: 600)
        let generator = AVAssetImageGenerator(asset: timeline.composition)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxWidth, height: maxWidth)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        guard let image = try? await generator.image(at: time).image else { return nil }
        let rep = NSBitmapImageRep(cgImage: image)
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82])
    }
}
