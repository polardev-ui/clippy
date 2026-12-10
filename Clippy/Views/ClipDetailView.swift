import AVFoundation
import AVKit
import SwiftUI

/// The clip editor: trim the start and end, change each app's volume, export, and upload to clippy.asia.
struct ClipDetailView: View {
    let clip: Clip

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var clipManager: ClipManager
    @StateObject private var editor: ClipEditorModel
    @ObservedObject private var uploader = ClipUploader.shared
    @State private var title: String
    @State private var appeared = false
    @State private var showMixer = false
    @State private var confirmDiscard = false
    @State private var errorMessage: String?

    init(clip: Clip) {
        self.clip = clip
        _title = State(initialValue: clip.title)
        _editor = StateObject(wrappedValue: ClipEditorModel(clip: clip))
    }

    private var currentClip: Clip {
        clipManager.clip(withID: clip.id) ?? clip
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.black)
                if let player = editor.player {
                    EditorPlayerView(player: player)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else if let loadError = editor.loadError {
                    Label(loadError, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(ClippyTheme.textSecondary)
                } else {
                    ProgressView().tint(ClippyTheme.accent)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 24)
            .scaleEffect(appeared ? 1 : 0.96)
            .opacity(appeared ? 1 : 0)

            transportBar
                .padding(.horizontal, 24)
                .padding(.top, 14)

            TrimTimelineView(editor: editor)
                .frame(height: 64)
                .padding(.horizontal, 24)
                .padding(.top, 10)

            footer
                .padding(24)
        }
        .frame(minWidth: 860, minHeight: 640)
        .background(ClippyTheme.background)
        .onAppear {
            withAnimation(ClippyTheme.spring) { appeared = true }
            uploader.clearState(for: clip.id)
        }
        .task { await editor.load() }
        .onDisappear { editor.teardown() }
        .confirmationDialog("Save your edits to this clip?", isPresented: $confirmDiscard) {
            Button("Save") {
                editor.save()
                dismiss()
            }
            Button("Discard Changes", role: .destructive) { dismiss() }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Couldn't export", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            TextField("Clip title", text: $title, onCommit: saveTitle)
                .textFieldStyle(.plain)
                .font(.title2.bold())
            Spacer()
            if editor.isDirty {
                Button("Revert") { editor.revert() }
                    .buttonStyle(ClippySecondaryButtonStyle())
                Button("Save") { editor.save() }
                    .buttonStyle(.borderedProminent)
                    .tint(ClippyTheme.accent)
                    .keyboardShortcut("s", modifiers: .command)
            }
            if editor.isDirty {
                Button("Done", action: done)
                    .buttonStyle(ClippySecondaryButtonStyle())
            } else {
                Button("Done", action: done)
                    .buttonStyle(.borderedProminent)
                    .tint(ClippyTheme.accent)
            }
        }
        .padding(24)
    }

    private func done() {
        saveTitle()
        if editor.isDirty {
            confirmDiscard = true
        } else {
            dismiss()
        }
    }

    // MARK: - Transport

    private var transportBar: some View {
        HStack(spacing: 14) {
            Button {
                editor.togglePlayback()
            } label: {
                Image(systemName: editor.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 15, weight: .bold))
                    .frame(width: 36, height: 36)
                    .background(ClippyTheme.accent)
                    .foregroundStyle(Color.black)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.space, modifiers: [])
            .disabled(editor.player == nil)

            VStack(alignment: .leading, spacing: 2) {
                Text("\(formatTime(editor.currentTime - editor.edit.trimStart)) / \(formatTime(editor.trimmedDuration))")
                    .font(.system(.callout, design: .monospaced).weight(.semibold))
                Text("Start \(formatTime(editor.edit.trimStart)) · End \(formatTime(editor.edit.trimEnd))")
                    .font(.caption)
                    .foregroundStyle(ClippyTheme.textSecondary)
            }

            Spacer()

            if editor.isTrimmed {
                Button {
                    editor.resetTrim()
                } label: {
                    Label("Reset Trim", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(ClippySecondaryButtonStyle())
            }

            Button {
                showMixer.toggle()
            } label: {
                Label("Audio", systemImage: editor.hasVolumeChanges ? "speaker.wave.2.circle.fill" : "speaker.wave.2")
            }
            .buttonStyle(ClippySecondaryButtonStyle())
            .disabled(editor.channels.isEmpty)
            .popover(isPresented: $showMixer, arrowEdge: .bottom) {
                AudioMixerView(editor: editor)
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 12) {
            Button {
                clipManager.exportClip(currentClip, edit: editor.edit) { message in
                    errorMessage = message
                }
            } label: {
                Label("Export", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(ClippySecondaryButtonStyle())

            Button {
                clipManager.revealInFinder(clip)
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
            .buttonStyle(ClippySecondaryButtonStyle())

            uploadControls

            Spacer()

            Text(clip.createdAt.formatted(date: .complete, time: .standard))
                .font(.caption)
                .foregroundStyle(ClippyTheme.textSecondary)
        }
    }

    @ViewBuilder
    private var uploadControls: some View {
        switch uploader.state(for: clip.id) {
        case .rendering(let progress):
            uploadProgress("Preparing…", progress)
        case .uploading(let progress):
            uploadProgress("Uploading…", progress)
        case .finishing:
            uploadProgress("Finishing…", 1)
        case .failed(let message):
            HStack(spacing: 8) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .frame(maxWidth: 260, alignment: .leading)
                uploadButton(label: "Try Again")
            }
        case .done(let url):
            sharedLink(url)
        case nil:
            if let upload = currentClip.upload, let url = URL(string: upload.pageURL) {
                sharedLink(url)
            } else {
                uploadButton(label: "Upload to clippy.asia")
            }
        }
    }

    private func uploadButton(label: String) -> some View {
        Button {
            startUpload()
        } label: {
            Label(label, systemImage: "icloud.and.arrow.up")
        }
        .buttonStyle(ClippySecondaryButtonStyle())
        .disabled(editor.player == nil)
        .help("Upload this clip with your edits and copy a link anyone can watch")
    }

    private func uploadProgress(_ label: String, _ progress: Double) -> some View {
        HStack(spacing: 8) {
            ProgressView(value: progress)
                .progressViewStyle(.linear)
                .tint(ClippyTheme.accent)
                .frame(width: 120)
            Text(label)
                .font(.caption)
                .foregroundStyle(ClippyTheme.textSecondary)
        }
    }

    private func sharedLink(_ url: URL) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(ClippyTheme.accent)
            Link(url.absoluteString.replacingOccurrences(of: "https://", with: ""), destination: url)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 260)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
            } label: {
                Label("Copy Link", systemImage: "link")
            }
            .buttonStyle(ClippySecondaryButtonStyle())
            Button {
                startUpload()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(ClippySecondaryButtonStyle())
            .help("Upload again with your current edits (same link)")
        }
    }

    private func startUpload() {
        saveTitle()
        if editor.isDirty { editor.save() }
        let clipToUpload = currentClip
        let edit = editor.edit
        Task {
            if let url = await uploader.upload(clip: clipToUpload, edit: edit) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
            }
        }
    }

    private func saveTitle() {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != currentClip.title else { return }
        clipManager.renameClip(clip, title: trimmed)
    }
}

func formatTime(_ seconds: TimeInterval) -> String {
    let clamped = max(0, seconds)
    let minutes = Int(clamped) / 60
    let secs = clamped - Double(minutes * 60)
    return String(format: "%d:%04.1f", minutes, secs)
}

// MARK: - Model

@MainActor
final class ClipEditorModel: ObservableObject {
    static let minimumLength: TimeInterval = 0.5

    let clipID: UUID
    @Published private(set) var player: AVPlayer?
    @Published private(set) var channels: [ClipAudioChannel] = []
    @Published private(set) var duration: TimeInterval
    @Published private(set) var thumbnails: [NSImage] = []
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var loadError: String?
    @Published var edit: ClipEdit {
        didSet { applyAudioMix() }
    }

    private var savedEdit: ClipEdit
    private var timeline: ClipRenderer.Timeline?
    private var timeObserver: Any?
    private var clip: Clip

    init(clip: Clip) {
        self.clip = clip
        clipID = clip.id
        duration = clip.duration
        let initial = clip.edit ?? .neutral(for: clip.duration)
        edit = initial
        savedEdit = initial
    }

    var isDirty: Bool { edit != savedEdit }
    var trimmedDuration: TimeInterval { max(0, edit.trimEnd - edit.trimStart) }
    var isTrimmed: Bool { edit.trimStart > 0.01 || edit.trimEnd < duration - 0.01 }
    var hasVolumeChanges: Bool { edit.volumes.values.contains { abs($0 - 1) > 0.001 } }

    func load() async {
        guard player == nil else { return }
        do {
            let timeline = try await ClipRenderer.makeTimeline(for: clip)
            self.timeline = timeline
            channels = timeline.channels
            if abs(timeline.duration - duration) > 0.05 {
                // The recorded duration is approximate; the file is the source of truth.
                let wasFullLength = edit.trimEnd >= duration - 0.01
                duration = timeline.duration
                var adjusted = edit
                adjusted.trimEnd = wasFullLength ? duration : min(adjusted.trimEnd, duration)
                adjusted.trimStart = min(adjusted.trimStart, max(0, adjusted.trimEnd - Self.minimumLength))
                if savedEdit == edit { savedEdit = adjusted }
                edit = adjusted
            }

            let item = AVPlayerItem(asset: timeline.composition)
            item.audioMix = timeline.audioMix(for: edit)
            let player = AVPlayer(playerItem: item)
            player.actionAtItemEnd = .pause
            self.player = player
            seek(to: edit.trimStart)
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(value: 1, timescale: 30),
                queue: .main
            ) { [weak self] time in
                MainActor.assumeIsolated {
                    self?.tick(time.seconds)
                }
            }
            await generateThumbnails(for: timeline)
        } catch {
            loadError = error.localizedDescription
        }
    }

    func teardown() {
        player?.pause()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player = nil
    }

    private func tick(_ seconds: TimeInterval) {
        guard seconds.isFinite else { return }
        currentTime = seconds
        let playing = (player?.rate ?? 0) != 0
        if playing, seconds >= edit.trimEnd - 0.02 {
            player?.pause()
            seek(to: edit.trimEnd)
        }
        isPlaying = (player?.rate ?? 0) != 0
    }

    func togglePlayback() {
        guard let player else { return }
        if player.rate != 0 {
            player.pause()
            isPlaying = false
            return
        }
        if currentTime >= edit.trimEnd - 0.05 || currentTime < edit.trimStart {
            seek(to: edit.trimStart)
        }
        player.play()
        isPlaying = true
    }

    func seek(to seconds: TimeInterval) {
        let clamped = min(max(seconds, 0), duration)
        currentTime = clamped
        player?.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    func scrub(to seconds: TimeInterval) {
        player?.pause()
        isPlaying = false
        seek(to: min(max(seconds, edit.trimStart), edit.trimEnd))
    }

    func setTrimStart(_ seconds: TimeInterval) {
        player?.pause()
        edit.trimStart = min(max(0, seconds), edit.trimEnd - Self.minimumLength)
        seek(to: edit.trimStart)
    }

    func setTrimEnd(_ seconds: TimeInterval) {
        player?.pause()
        edit.trimEnd = max(min(duration, seconds), edit.trimStart + Self.minimumLength)
        seek(to: edit.trimEnd)
    }

    func resetTrim() {
        edit.trimStart = 0
        edit.trimEnd = duration
        seek(to: 0)
    }

    func volume(for key: String) -> Float {
        edit.volume(for: key)
    }

    func setVolume(_ value: Float, for key: String) {
        let clamped = min(max(value, 0), ClipEdit.maxVolume)
        if abs(clamped - 1) < 0.02 {
            edit.volumes[key] = nil
        } else {
            edit.volumes[key] = clamped
        }
    }

    func save() {
        ClipManager.shared.saveEdit(edit, for: clipID)
        savedEdit = edit
    }

    func revert() {
        edit = savedEdit
        seek(to: min(max(currentTime, edit.trimStart), edit.trimEnd))
    }

    private func applyAudioMix() {
        guard let timeline, let item = player?.currentItem else { return }
        item.audioMix = timeline.audioMix(for: edit)
    }

    private func generateThumbnails(for timeline: ClipRenderer.Timeline) async {
        let generator = AVAssetImageGenerator(asset: timeline.composition)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 135)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        let count = 12
        var images: [NSImage] = []
        for index in 0..<count {
            let seconds = timeline.duration * (Double(index) + 0.5) / Double(count)
            if let cgImage = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image {
                images.append(NSImage(cgImage: cgImage, size: .zero))
            }
        }
        thumbnails = images
    }
}

// MARK: - Player

private struct EditorPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player { nsView.player = player }
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: ()) {
        nsView.player?.pause()
        nsView.player = nil
    }
}

// MARK: - Trim timeline

private struct TrimTimelineView: View {
    @ObservedObject var editor: ClipEditorModel

    private let handleWidth: CGFloat = 12

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width - handleWidth * 2, 1)
            let duration = max(editor.duration, 0.1)
            let startX = handleWidth + CGFloat(editor.edit.trimStart / duration) * width
            let endX = handleWidth + CGFloat(editor.edit.trimEnd / duration) * width
            let playX = handleWidth + CGFloat(min(max(editor.currentTime, 0), duration) / duration) * width
            let height = geometry.size.height

            ZStack(alignment: .topLeading) {
                filmstrip
                    .frame(width: width, height: height - 8)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .offset(x: handleWidth, y: 4)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0).onChanged { value in
                            let x = value.location.x
                            editor.scrub(to: Double(x / width) * duration)
                        }
                    )

                // Dim the parts that are cut off.
                Rectangle()
                    .fill(Color.black.opacity(0.62))
                    .frame(width: max(0, startX - handleWidth), height: height - 8)
                    .offset(x: handleWidth, y: 4)
                    .allowsHitTesting(false)
                Rectangle()
                    .fill(Color.black.opacity(0.62))
                    .frame(width: max(0, handleWidth + width - endX), height: height - 8)
                    .offset(x: endX, y: 4)
                    .allowsHitTesting(false)

                // Selection frame.
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(ClippyTheme.accent, lineWidth: 3)
                    .frame(width: max(0, endX - startX), height: height - 2)
                    .offset(x: startX, y: 1)
                    .allowsHitTesting(false)

                // Playhead.
                Capsule()
                    .fill(Color.white)
                    .frame(width: 3, height: height + 6)
                    .shadow(color: .black.opacity(0.6), radius: 2)
                    .offset(x: playX - 1.5, y: -3)
                    .allowsHitTesting(false)

                handle(systemImage: "chevron.compact.left")
                    .offset(x: startX - handleWidth, y: 0)
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .named("timeline")).onChanged { value in
                            editor.setTrimStart(Double((value.location.x - handleWidth) / width) * duration)
                        }
                    )
                    .help("Drag to set where the clip starts")

                handle(systemImage: "chevron.compact.right")
                    .offset(x: endX, y: 0)
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .named("timeline")).onChanged { value in
                            editor.setTrimEnd(Double((value.location.x - handleWidth) / width) * duration)
                        }
                    )
                    .help("Drag to set where the clip ends")
            }
            .frame(width: geometry.size.width, height: height, alignment: .topLeading)
            .coordinateSpace(name: "timeline")
        }
    }

    private var filmstrip: some View {
        HStack(spacing: 0) {
            if editor.thumbnails.isEmpty {
                ClippyTheme.surfaceElevated
            } else {
                ForEach(Array(editor.thumbnails.enumerated()), id: \.offset) { _, image in
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
            }
        }
        .background(ClippyTheme.surfaceElevated)
    }

    private func handle(systemImage: String) -> some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(ClippyTheme.accent)
            .frame(width: handleWidth)
            .overlay(
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .heavy))
                    .foregroundStyle(Color.black.opacity(0.75))
            )
            .contentShape(Rectangle().inset(by: -6))
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
    }
}

// MARK: - Audio mixer

private struct AudioMixerView: View {
    @ObservedObject var editor: ClipEditorModel

    private var hasPerAppAudio: Bool {
        editor.channels.contains { $0.kind == .app || $0.kind == .otherApps }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Audio")
                    .font(.headline)
                Spacer()
                if editor.hasVolumeChanges {
                    Button("Reset") {
                        editor.edit.volumes = [:]
                    }
                    .buttonStyle(ClippySecondaryButtonStyle())
                }
            }

            ForEach(editor.channels) { channel in
                AudioChannelRow(
                    channel: channel,
                    volume: Binding(
                        get: { editor.volume(for: channel.key) },
                        set: { editor.setVolume($0, for: channel.key) }
                    )
                )
            }

            if !hasPerAppAudio {
                Text("This clip was recorded before Clippy kept each app's sound separate, so its system audio can only be adjusted as a whole.")
                    .font(.caption)
                    .foregroundStyle(ClippyTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Each app that was playing sound got its own track. Apps that started making sound less than a few seconds before you clipped may be in Other apps.")
                    .font(.caption)
                    .foregroundStyle(ClippyTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
        .frame(width: 380)
    }
}

private struct AudioChannelRow: View {
    let channel: ClipAudioChannel
    @Binding var volume: Float
    @State private var volumeBeforeMute: Float = 1

    var body: some View {
        HStack(spacing: 10) {
            icon
                .frame(width: 26, height: 26)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(channel.name)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    Text("\(Int((volume * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(volume == 0 ? Color.orange : ClippyTheme.textSecondary)
                }
                Slider(
                    value: Binding(get: { Double(volume) }, set: { volume = Float($0) }),
                    in: 0...Double(ClipEdit.maxVolume)
                )
                .tint(ClippyTheme.accent)
                .controlSize(.small)
            }

            Button {
                if volume == 0 {
                    volume = volumeBeforeMute > 0 ? volumeBeforeMute : 1
                } else {
                    volumeBeforeMute = volume
                    volume = 0
                }
            } label: {
                Image(systemName: volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .frame(width: 18)
            }
            .buttonStyle(ClippySecondaryButtonStyle())
            .help(volume == 0 ? "Unmute \(channel.name)" : "Mute \(channel.name)")
        }
    }

    @ViewBuilder
    private var icon: some View {
        if let bundleID = channel.bundleID,
           let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: appURL.path))
                .resizable()
                .scaledToFit()
        } else {
            Image(systemName: symbolName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(ClippyTheme.accent)
                .frame(width: 26, height: 26)
                .background(ClippyTheme.surfaceElevated)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }

    private var symbolName: String {
        switch channel.kind {
        case .app: return "app.fill"
        case .otherApps: return "square.stack.3d.up.fill"
        case .system: return "speaker.wave.3.fill"
        case .microphone: return "mic.fill"
        }
    }
}
