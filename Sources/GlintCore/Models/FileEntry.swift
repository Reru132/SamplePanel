import Foundation

public enum MusicFileCategory: String, Sendable, CaseIterable {
    case audio
    case midi
    case impulseResponse
    case sampler
    case preset
    case other

    public static let audioExtensions: Set<String> = [
        "wav", "aiff", "aif", "aifc", "flac", "mp3", "m4a", "aac", "caf", "alac",
        "w64", "rf64", "ogg", "opus", "wv", "au", "snd"
    ]

    public static let midiExtensions: Set<String> = [
        "mid", "midi", "smf"
    ]

    public static let impulseResponseExtensions: Set<String> = [
        "ir", "sdir", "kipr"
    ]

    public static let samplerExtensions: Set<String> = [
        "sfz", "sf2", "sf3", "exs", "nki", "nkm", "nkb", "nksf", "adv",
        "multisample", "dspreset", "gig", "rx2", "rex", "sfark", "xpm", "akp", "dwp"
    ]

    public static let presetExtensions: Set<String> = [
        "vstpreset", "aupreset", "fxp", "fxb", "fst", "bwpreset", "bwclip",
        "adg", "alc", "amxd", "nmsv", "h2p", "vital", "vitalbank", "serumpreset",
        "phaseplant", "patch", "preset", "rpl", "rfxchain", "tracktemplate",
        "syx", "scl", "tun", "kbm", "tfx", "pst"
    ]

    private static let extensionToCategory: [String: MusicFileCategory] = {
        var map: [String: MusicFileCategory] = [:]
        map.reserveCapacity(
            audioExtensions.count + midiExtensions.count + impulseResponseExtensions.count
                + samplerExtensions.count + presetExtensions.count
        )
        for ext in presetExtensions { map[ext] = .preset }
        for ext in samplerExtensions { map[ext] = .sampler }
        for ext in midiExtensions { map[ext] = .midi }
        for ext in audioExtensions { map[ext] = .audio }
        for ext in impulseResponseExtensions { map[ext] = .impulseResponse }
        return map
    }()

    /// Single source of truth determining whether a file format belongs to music production
    /// and should be displayed in folder listings and search results.
    public var isMusicProductionFile: Bool {
        self != .other
    }

    public static func isImpulseResponseDirectory(_ parentPath: String) -> Bool {
        guard !parentPath.isEmpty else { return false }
        let lowerParent = parentPath.lowercased()
        return lowerParent.contains("impulse")
            || lowerParent.contains("/ir/")
            || lowerParent.hasSuffix("/ir")
            || lowerParent.contains("/irs/")
            || lowerParent.hasSuffix("/irs")
    }

    /// Classifies an already-lowercased extension using a precomputed directory IR flag (single hash lookup).
    public static func classify(lowercasedExtension lower: String, isIRDirectory: Bool) -> MusicFileCategory {
        guard let base = extensionToCategory[lower] else { return .other }
        return (base == .audio && isIRDirectory) ? .impulseResponse : base
    }

    public static func classify(extension ext: String, parentPath: String = "") -> MusicFileCategory {
        guard let base = extensionToCategory[ext.lowercased()] else { return .other }
        return (base == .audio && isImpulseResponseDirectory(parentPath)) ? .impulseResponse : base
    }

    public static func classify(url: URL) -> MusicFileCategory {
        classify(extension: url.pathExtension, parentPath: url.deletingLastPathComponent().path)
    }

    public var symbolName: String {
        switch self {
        case .audio: return "waveform"
        case .midi: return "pianokeys"
        case .impulseResponse: return "waveform.path.ecg"
        case .sampler: return "shippingbox"
        case .preset: return "slider.horizontal.3"
        case .other: return "doc"
        }
    }

    public var displayName: String {
        switch self {
        case .audio: return "Audio"
        case .midi: return "MIDI"
        case .impulseResponse: return "Impulse Response"
        case .sampler: return "Sampler"
        case .preset: return "Preset"
        case .other: return "File"
        }
    }
}

public struct FileEntry: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let fileExtension: String
    public let parentPath: String
    public let displayParentPath: String
    public let libraryID: UUID?
    public let libraryName: String?
    public let category: MusicFileCategory
    public let fileSize: Int64
    public let modificationTime: TimeInterval
    public let isDirectory: Bool
    public var metadata: FileMetadataRecord?
    public var usageStats: FileUsageStats?
    public var similarityTier: Int?

    public var url: URL {
        URL(fileURLWithPath: path, isDirectory: isDirectory)
    }

    public var badgeText: String {
        if isDirectory { return "DIR" }
        let ext = fileExtension.uppercased()
        return ext.isEmpty ? "FILE" : ext
    }

    public var isSupportedMusicFile: Bool {
        !isDirectory && category.isMusicProductionFile
    }

    public var isPreviewableAudio: Bool {
        guard !isDirectory else { return false }
        return MusicFileCategory.audioExtensions.contains(fileExtension) || fileExtension == "sdir"
    }

    public var isPreviewableMIDI: Bool {
        !isDirectory && category == .midi
    }

    internal static func extractLowercasedExtension(from fileName: String) -> String {
        let utf8 = fileName.utf8
        guard let dot = utf8.lastIndex(of: UInt8(ascii: ".")), dot != utf8.startIndex else { return "" }
        let afterDot = utf8.index(after: dot)
        guard afterDot < utf8.endIndex else { return "" }
        let slice = utf8[afterDot...]
        var needsLower = false
        var allASCII = true
        for b in slice {
            if b >= 0x80 { allASCII = false; break }
            if b >= 65 && b <= 90 { needsLower = true }
        }
        if allASCII {
            if !needsLower { return String(fileName[afterDot...]) }
            return String(unsafeUninitializedCapacity: slice.count) { out in
                var i = 0
                for b in slice {
                    out[i] = (b >= 65 && b <= 90) ? (b | 32) : b
                    i += 1
                }
                return i
            }
        }
        return fileName[afterDot...].lowercased()
    }

    /// Fast internal initializer for callers that already hold standardized paths (e.g. SQLite rows & directory scans),
    /// avoiding redundant `NSString.standardizingPath` and `URL` allocations per entry.
    internal init(
        preStandardizedPath: String,
        name: String,
        parentPath: String,
        displayParentPath: String,
        libraryID: UUID? = nil,
        libraryName: String? = nil,
        category: MusicFileCategory,
        fileSize: Int64 = 0,
        modificationTime: TimeInterval = 0,
        isDirectory: Bool = false,
        metadata: FileMetadataRecord? = nil,
        usageStats: FileUsageStats? = nil,
        similarityTier: Int? = nil
    ) {
        self.path = preStandardizedPath
        self.name = name
        self.fileExtension = isDirectory ? "" : Self.extractLowercasedExtension(from: name)
        self.parentPath = parentPath
        self.displayParentPath = displayParentPath
        self.libraryID = libraryID
        self.libraryName = libraryName
        self.category = isDirectory ? .other : category
        self.fileSize = fileSize
        self.modificationTime = modificationTime
        self.isDirectory = isDirectory
        self.metadata = metadata
        self.usageStats = usageStats
        self.similarityTier = similarityTier
    }

    public init(
        path: String,
        name: String? = nil,
        parentPath: String? = nil,
        displayParentPath: String? = nil,
        libraryID: UUID? = nil,
        libraryName: String? = nil,
        category: MusicFileCategory? = nil,
        fileSize: Int64 = 0,
        modificationTime: TimeInterval = 0,
        isDirectory: Bool = false,
        metadata: FileMetadataRecord? = nil,
        usageStats: FileUsageStats? = nil,
        similarityTier: Int? = nil
    ) {
        let standardized = (path as NSString).standardizingPath
        self.path = standardized
        let resolvedName: String
        let resolvedParent: String
        if let name, let parentPath {
            resolvedName = name
            resolvedParent = parentPath
        } else {
            let url = URL(fileURLWithPath: standardized, isDirectory: isDirectory)
            resolvedName = name ?? url.lastPathComponent
            resolvedParent = parentPath ?? url.deletingLastPathComponent().path
        }
        self.name = resolvedName
        self.fileExtension = isDirectory ? "" : Self.extractLowercasedExtension(from: resolvedName)
        self.parentPath = resolvedParent
        self.displayParentPath = displayParentPath ?? (resolvedParent as NSString).abbreviatingWithTildeInPath
        self.libraryID = libraryID
        self.libraryName = libraryName
        self.category = isDirectory ? .other : (category ?? MusicFileCategory.classify(extension: self.fileExtension, parentPath: resolvedParent))
        self.fileSize = fileSize
        self.modificationTime = modificationTime
        self.isDirectory = isDirectory
        self.metadata = metadata
        self.usageStats = usageStats
        self.similarityTier = similarityTier
    }
}

public struct AudioMetadata: Hashable, Sendable {
    public let duration: TimeInterval
    public let sampleRate: Double
    public let channelCount: Int
    public let bitDepth: Int?
    public let formatLabel: String

    public init(
        duration: TimeInterval,
        sampleRate: Double,
        channelCount: Int,
        bitDepth: Int?,
        formatLabel: String
    ) {
        self.duration = duration
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.bitDepth = bitDepth
        self.formatLabel = formatLabel
    }

    public static func formatSampleRate(_ sampleRate: Double) -> String? {
        guard sampleRate > 0 else { return nil }
        let khz = sampleRate / 1000.0
        if abs(khz - khz.rounded()) < 0.01 {
            return "\(Int(khz.rounded())) kHz"
        }
        return String(format: "%.1f kHz", khz)
    }

    public static func formatChannels(_ channelCount: Int) -> String? {
        switch channelCount {
        case 1: return "Mono"
        case 2: return "Stereo"
        case let n where n > 0: return "\(n)ch"
        default: return nil
        }
    }

    public var summaryText: String {
        var parts: [String] = []
        if let sr = Self.formatSampleRate(sampleRate) { parts.append(sr) }
        if let bitDepth, bitDepth > 0 { parts.append("\(bitDepth)-bit") }
        if let ch = Self.formatChannels(channelCount) { parts.append(ch) }
        parts.append(Self.formatDuration(duration))
        return parts.joined(separator: " · ")
    }

    public static func formatDuration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let totalSeconds = Int(seconds)
        let mins = totalSeconds / 60
        let secs = totalSeconds % 60
        if seconds < 10 {
            let tenths = Int((seconds - Double(totalSeconds)) * 10)
            return String(format: "%d:%02d.%d", mins, secs, tenths)
        }
        return String(format: "%d:%02d", mins, secs)
    }
}

public struct MIDIMetadata: Hashable, Sendable {
    public let duration: TimeInterval
    public let bpm: Double
    public let hasExplicitTempo: Bool
    public let trackCount: Int
    public let noteCount: Int
    public let timeSignature: String
    public let keySignature: MusicalKey?

    public init(
        duration: TimeInterval,
        bpm: Double,
        hasExplicitTempo: Bool = true,
        trackCount: Int,
        noteCount: Int,
        timeSignature: String,
        keySignature: MusicalKey? = nil
    ) {
        self.duration = duration
        self.bpm = bpm
        self.hasExplicitTempo = hasExplicitTempo
        self.trackCount = trackCount
        self.noteCount = noteCount
        self.timeSignature = timeSignature
        self.keySignature = keySignature
    }

    public var summaryText: String {
        var parts: [String] = []
        if hasExplicitTempo && bpm > 0 {
            parts.append(String(format: "%.0f BPM", bpm))
        }
        if let keySignature {
            parts.append(keySignature.displayName)
        }
        parts.append("\(noteCount) notes")
        parts.append(trackCount == 1 ? "1 track" : "\(trackCount) tracks")
        parts.append(AudioMetadata.formatDuration(duration))
        return parts.joined(separator: " · ")
    }
}
