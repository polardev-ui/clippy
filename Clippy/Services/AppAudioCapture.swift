import AppKit
import CoreAudio
import CoreMedia
import Foundation
import ScreenCaptureKit

/// An audio source recorded on its own track so its volume can be changed after a clip is made.
struct AudioStemSource: Hashable, Sendable {
    static let otherID = "other"

    /// "app:<bundle id>" for one app, or `otherID` for every app without its own track.
    let id: String
    let name: String
    let bundleID: String?

    static let other = AudioStemSource(id: otherID, name: "Other apps", bundleID: nil)

    static func app(bundleID: String, name: String) -> AudioStemSource {
        AudioStemSource(id: "app:\(bundleID)", name: name, bundleID: bundleID)
    }
}

/// Lists the processes that are currently playing audio, using Core Audio's process objects (macOS 14.2+).
enum AudioProcessScanner {
    struct AudibleProcess: Hashable {
        let pid: pid_t
        let bundleID: String
    }

    static func audibleProcesses() -> [AudibleProcess] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        return objects.compactMap { object in
            guard uint32(object, kAudioProcessPropertyIsRunningOutput) == 1 else { return nil }
            guard let pid = pid(object), pid != ownPID else { return nil }
            let bundleID = string(object, kAudioProcessPropertyBundleID)
                ?? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
            guard let bundleID, !bundleID.isEmpty else { return nil }
            return AudibleProcess(pid: pid, bundleID: bundleID)
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func pid(_ object: AudioObjectID) -> pid_t? {
        var address = address(kAudioProcessPropertyPID)
        var value: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

/// Records each app that is playing sound on its own audio stream, plus one stream for everything else.
///
/// ScreenCaptureKit mixes all system audio together, so the main capture stream can't be split after the
/// fact. Instead, every app that starts playing audio gets an audio-only `SCStream` filtered to that app,
/// and an "Other apps" stream captures the rest with those apps excluded. The segment writer stores each
/// stream as its own track.
@MainActor
final class AppAudioCapture {
    typealias Sink = @Sendable (String, CMSampleBuffer) -> Void

    static let maxAppStreams = 6
    private static let pollInterval: UInt64 = 2_000_000_000
    /// Apps that stay silent this long lose their dedicated track.
    private static let idleTimeout: TimeInterval = 180

    private struct AppStream {
        let source: AudioStemSource
        let app: SCRunningApplication
        let stream: SCStream
        let output: StemStreamOutput
        var lastAudible: Date
    }

    /// Fired with the full list of sources ("Other apps" first) whenever an app gains or loses its own track.
    var onSourcesChanged: (([AudioStemSource]) -> Void)?

    private let display: SCDisplay
    private let sink: Sink
    private let queue = DispatchQueue(label: "com.clippy.appaudio", qos: .userInitiated)
    private var appStreams: [String: AppStream] = [:]
    private var otherStream: SCStream?
    private var otherOutput: StemStreamOutput?
    private var otherExcluded: Set<String> = []
    private var knownApps: [SCRunningApplication] = []
    private var lastContentRefresh = Date.distantPast
    /// Audio processes that matched no app at the last refresh (system daemons and the like).
    private var unmatchedBundleIDs: Set<String> = []
    private var pollTask: Task<Void, Never>?
    private var isRunning = false

    init(display: SCDisplay, sink: @escaping Sink) {
        self.display = display
        self.sink = sink
    }

    func start() async {
        guard !isRunning else { return }
        isRunning = true
        await startOtherStream()
        publishSources()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.sleep(nanoseconds: Self.pollInterval)
            }
        }
    }

    func stop() async {
        isRunning = false
        pollTask?.cancel()
        pollTask = nil
        for entry in appStreams.values {
            try? await entry.stream.stopCapture()
        }
        appStreams.removeAll()
        if let otherStream {
            try? await otherStream.stopCapture()
        }
        otherStream = nil
        otherOutput = nil
        otherExcluded = []
    }

    /// The writer opened a segment holding these per-app tracks. Apps with their own track in the file
    /// are removed from "Other apps" so their sound isn't recorded twice; apps without one are put back.
    func segmentLayoutChanged(_ layout: [AudioStemSource]) {
        guard isRunning, let otherStream else { return }
        let excluded = Set(layout.compactMap(\.bundleID))
        guard excluded != otherExcluded else { return }
        let apps = knownApps.filter { excluded.contains($0.bundleIdentifier) }
        let filter = SCContentFilter(display: display, excludingApplications: apps, exceptingWindows: [])
        otherExcluded = excluded
        Task {
            do {
                try await otherStream.updateContentFilter(filter)
            } catch {
                ClippyDebugLog.shared.log("AppAudio", "Could not update Other apps filter: \(error.localizedDescription)")
            }
        }
    }

    private func poll() async {
        guard isRunning else { return }
        let audible = AudioProcessScanner.audibleProcesses()
        let now = Date()

        var apps = knownApps
        let newlyUnmatched = audible.contains {
            resolveApp(for: $0.bundleID, in: apps) == nil && !unmatchedBundleIDs.contains($0.bundleID)
        }
        if newlyUnmatched || now.timeIntervalSince(lastContentRefresh) > 30 || apps.isEmpty {
            if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) {
                apps = content.applications
                knownApps = apps
                lastContentRefresh = now
                unmatchedBundleIDs = Set(audible.map(\.bundleID).filter { resolveApp(for: $0, in: apps) == nil })
            }
        }

        var changed = false
        let ownBundle = Bundle.main.bundleIdentifier
        for process in audible {
            guard let app = resolveApp(for: process.bundleID, in: apps),
                  app.bundleIdentifier != ownBundle else { continue }
            let key = app.bundleIdentifier
            if appStreams[key] != nil {
                appStreams[key]?.lastAudible = now
            } else if appStreams.count < Self.maxAppStreams, await startAppStream(for: app) {
                changed = true
            }
        }

        let runningIDs = Set(apps.map(\.bundleIdentifier))
        for (key, entry) in appStreams {
            let quit = !runningIDs.contains(key) && !apps.isEmpty
            let idle = now.timeIntervalSince(entry.lastAudible) > Self.idleTimeout
            guard quit || idle else { continue }
            try? await entry.stream.stopCapture()
            appStreams[key] = nil
            changed = true
            ClippyDebugLog.shared.log("AppAudio", "Stopped separate track for \(entry.source.name) (\(quit ? "quit" : "idle"))")
        }

        if changed { publishSources() }
    }

    /// Matches an audio process to an app. Helper processes (e.g. "com.hnc.Discord.helper") belong to
    /// the app whose bundle ID they start with.
    private func resolveApp(for bundleID: String, in apps: [SCRunningApplication]) -> SCRunningApplication? {
        if let exact = apps.first(where: { $0.bundleIdentifier == bundleID }) {
            return exact
        }
        // Safari plays web audio from WebKit's helper processes.
        if bundleID.hasPrefix("com.apple.WebKit"),
           let safari = apps.first(where: { $0.bundleIdentifier == "com.apple.Safari" }) {
            return safari
        }
        return apps
            .filter { !$0.bundleIdentifier.isEmpty && bundleID.hasPrefix($0.bundleIdentifier + ".") }
            .max { $0.bundleIdentifier.count < $1.bundleIdentifier.count }
    }

    private func publishSources() {
        let apps = appStreams.values
            .map(\.source)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        onSourcesChanged?([AudioStemSource.other] + apps)
    }

    private func startOtherStream() async {
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let output = StemStreamOutput(sourceID: AudioStemSource.otherID, sink: sink)
        guard let stream = await startAudioStream(filter: filter, output: output) else { return }
        otherStream = stream
        otherOutput = output
    }

    private func startAppStream(for app: SCRunningApplication) async -> Bool {
        let name = app.applicationName.isEmpty ? app.bundleIdentifier : app.applicationName
        let source = AudioStemSource.app(bundleID: app.bundleIdentifier, name: name)
        let filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
        let output = StemStreamOutput(sourceID: source.id, sink: sink)
        guard let stream = await startAudioStream(filter: filter, output: output) else { return false }
        appStreams[app.bundleIdentifier] = AppStream(source: source, app: app, stream: stream, output: output, lastAudible: Date())
        ClippyDebugLog.shared.log("AppAudio", "Recording \(name) on its own track")
        return true
    }

    private func startAudioStream(filter: SCContentFilter, output: StemStreamOutput) async -> SCStream? {
        let config = SCStreamConfiguration()
        // Audio is all we want; keep the video side as cheap as ScreenCaptureKit allows.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.queueDepth = 3
        config.showsCursor = false
        config.capturesAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true

        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        do {
            try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: queue)
            // A screen output avoids ScreenCaptureKit logging a dropped frame every second.
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
            return stream
        } catch {
            ClippyDebugLog.shared.log("AppAudio", "Could not start audio stream (\(output.sourceID)): \(error.localizedDescription)")
            return nil
        }
    }
}

private final class StemStreamOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    let sourceID: String
    private let sink: AppAudioCapture.Sink

    init(sourceID: String, sink: @escaping AppAudioCapture.Sink) {
        self.sourceID = sourceID
        self.sink = sink
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid else { return }
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopy(allocator: kCFAllocatorDefault, sampleBuffer: sampleBuffer, sampleBufferOut: &copy) == noErr,
              let copy else { return }
        sink(sourceID, copy)
    }
}
