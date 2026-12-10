import Foundation

enum ClipDuration: Int, CaseIterable, Identifiable, Codable {
    case fifteen = 15
    case thirty = 30
    case sixty = 60

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .fifteen: return "15 seconds"
        case .thirty: return "30 seconds"
        case .sixty: return "1 minute"
        }
    }

    var shortLabel: String {
        switch self {
        case .fifteen: return "15s"
        case .thirty: return "30s"
        case .sixty: return "1m"
        }
    }

    var seconds: TimeInterval { TimeInterval(rawValue) }
}

struct Clip: Identifiable, Codable, Equatable {
    let id: UUID
    let createdAt: Date
    let duration: TimeInterval
    let fileName: String
    var title: String
    /// Per-app audio recorded alongside the clip, one audio file each, so app volumes can be changed after clipping.
    var audioStems: [ClipAudioStem]?
    /// Non-destructive edits (trim and volumes). The original file is never modified.
    var edit: ClipEdit?
    /// Set once the clip has been uploaded to clippy.asia.
    var upload: ClipUploadInfo?

    var fileURL: URL {
        ClipStorage.libraryDirectory.appendingPathComponent(fileName)
    }

    var stemsDirectory: URL {
        ClipStorage.libraryDirectory.appendingPathComponent("\((fileName as NSString).deletingPathExtension).stems", isDirectory: true)
    }

    var availableStems: [ClipAudioStem] {
        (audioStems ?? []).filter { FileManager.default.fileExists(atPath: stemsDirectory.appendingPathComponent($0.fileName).path) }
    }

    func stemURL(_ stem: ClipAudioStem) -> URL {
        stemsDirectory.appendingPathComponent(stem.fileName)
    }

    /// The trim range in seconds, clamped to the recorded duration.
    var trimRange: ClosedRange<TimeInterval> {
        guard let edit else { return 0...duration }
        let start = min(max(0, edit.trimStart), duration)
        let end = min(max(start, edit.trimEnd), duration)
        return start...end
    }

    var effectiveDuration: TimeInterval {
        trimRange.upperBound - trimRange.lowerBound
    }

    var isEdited: Bool {
        guard let edit else { return false }
        return !edit.isNeutral(forDuration: duration)
    }

    /// The UUID as it appears in clippy.asia links.
    var shareID: String { id.uuidString.lowercased() }

    init(id: UUID = UUID(), createdAt: Date = Date(), duration: TimeInterval, fileName: String, title: String? = nil, audioStems: [ClipAudioStem]? = nil) {
        self.id = id
        self.createdAt = createdAt
        self.duration = duration
        self.fileName = fileName
        self.title = title ?? Self.defaultTitle(for: createdAt)
        self.audioStems = audioStems
    }

    static func defaultTitle(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return "Clip · \(formatter.string(from: date))"
    }
}

/// One app's audio, captured on its own so its volume can be changed after the clip is made.
struct ClipAudioStem: Codable, Equatable, Identifiable, Hashable {
    /// "app:<bundle id>" for a single app, or "other" for every app without its own stem.
    let id: String
    let name: String
    let bundleID: String?
    let fileName: String
}

/// Keys used for volume levels in `ClipEdit.volumes`.
enum ClipAudioKey {
    static let system = "system"
    static let microphone = "mic"
}

struct ClipEdit: Codable, Equatable {
    var trimStart: TimeInterval
    var trimEnd: TimeInterval
    /// Linear gain per audio source, 0...2 (1 = unchanged). Missing keys mean 1.
    var volumes: [String: Float]

    static let maxVolume: Float = 2

    static func neutral(for duration: TimeInterval) -> ClipEdit {
        ClipEdit(trimStart: 0, trimEnd: duration, volumes: [:])
    }

    func volume(for key: String) -> Float {
        volumes[key] ?? 1
    }

    func isNeutral(forDuration duration: TimeInterval) -> Bool {
        trimStart <= 0.01 && trimEnd >= duration - 0.01 && volumes.values.allSatisfy { abs($0 - 1) < 0.001 }
    }
}

struct ClipUploadInfo: Codable, Equatable {
    var pageURL: String
    /// Secret returned by the server on first upload; needed to replace the upload later.
    var token: String
    var uploadedAt: Date
}

struct HotkeyBinding: Codable, Equatable {
    var keyCode: UInt16
    var modifiers: UInt

    static let `default` = HotkeyBinding(keyCode: 40, modifiers: NSEvent.ModifierFlags.command.rawValue)

    var displayString: String {
        var parts: [String] = []
        let flags = NSEvent.ModifierFlags(rawValue: modifiers)
        if flags.contains(.control) { parts.append("⌃") }
        if flags.contains(.option) { parts.append("⌥") }
        if flags.contains(.shift) { parts.append("⇧") }
        if flags.contains(.command) { parts.append("⌘") }
        parts.append(keyCodeToString(keyCode))
        return parts.joined()
    }

    private func keyCodeToString(_ code: UInt16) -> String {
        switch Int(code) {
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 31: return "O"
        case 32: return "U"
        case 34: return "I"
        case 35: return "P"
        case 37: return "L"
        case 38: return "J"
        case 40: return "K"
        case 45: return "N"
        case 46: return "M"
        case 49: return "Space"
        case 53: return "Esc"
        default:
            if let scalar = UnicodeScalar(code) {
                return String(Character(scalar)).uppercased()
            }
            return "Key \(code)"
        }
    }
}

import AppKit
