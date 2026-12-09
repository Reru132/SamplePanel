import Foundation

public enum MusicalMode: String, Hashable, Sendable, CaseIterable {
    case major
    case minor

    public var displayName: String {
        switch self {
        case .major: return "Major"
        case .minor: return "Minor"
        }
    }
}

/// Shared zero-allocation note letter + accidental parser used by `MusicalKey`, `RootNote`, and `FilenameMetadataParser`.
internal enum NoteSpelling {
    @inline(__always)
    static func basePitchClass(ascii byte: UInt8) -> Int? {
        switch byte | 32 {
        case UInt8(ascii: "c"): return 0
        case UInt8(ascii: "d"): return 2
        case UInt8(ascii: "e"): return 4
        case UInt8(ascii: "f"): return 5
        case UInt8(ascii: "g"): return 7
        case UInt8(ascii: "a"): return 9
        case UInt8(ascii: "b"): return 11
        default: return nil
        }
    }

    @inline(__always)
    static func basePitchClass(_ ch: Character) -> Int? {
        ch.asciiValue.flatMap(basePitchClass(ascii:))
    }

    @inline(__always)
    private static func hasASCIIPrefixCaseInsensitive(_ slice: Substring, _ lowerTarget: StaticString) -> Bool {
        let utf8 = slice.utf8
        let targetLen = lowerTarget.utf8CodeUnitCount
        guard utf8.count >= targetLen else { return false }
        return lowerTarget.withUTF8Buffer { tBuf in
            var idx = utf8.startIndex
            for i in 0..<targetLen {
                if (utf8[idx] | 32) != tBuf[i] { return false }
                idx = utf8.index(after: idx)
            }
            return true
        }
    }

    /// Parses a leading pitch letter (`A`–`G`, case-insensitive) and optional accidental
    /// (`#`/`♯`/`sharp`, `b`/`♭`/`flat`), returning normalized pitch class `0...11`, accidental `-1/0/+1`, and remainder.
    static func parsePrefix(
        _ slice: Substring,
        allowWordAccidental: Bool = false,
        allowSeparatorBeforeAccidental: Bool? = nil,
        allowUppercaseFlat: Bool = false
    ) -> (pitchClass: Int, accidental: Int, rest: Substring)? {
        guard let firstByte = slice.utf8.first, let basePC = basePitchClass(ascii: firstByte) else { return nil }
        var rest = slice.dropFirst()
        if allowSeparatorBeforeAccidental ?? allowWordAccidental {
            while let c = rest.first, c == " " || c == "_" || c == "-" {
                rest = rest.dropFirst()
            }
        }
        var accidental = 0
        if let next = rest.first {
            if next == "#" || next == "♯" {
                accidental = 1
                rest = rest.dropFirst()
            } else if next == "b" || next == "♭" || (allowUppercaseFlat && next == "B") {
                accidental = -1
                rest = rest.dropFirst()
            } else if allowWordAccidental {
                if hasASCIIPrefixCaseInsensitive(rest, "sharp") {
                    accidental = 1
                    rest = rest.dropFirst(5)
                } else if hasASCIIPrefixCaseInsensitive(rest, "flat") {
                    accidental = -1
                    rest = rest.dropFirst(4)
                }
            }
        }
        return (((basePC + accidental) % 12 + 12) % 12, accidental, rest)
    }
}

/// Canonical musical tonality (key signature) using pitch class `0...11` (C = 0 ... B = 11) and mode.
/// Enharmonic spellings (e.g. C#m and Dbm) normalize to the same `(tonic, mode)` for accurate search.
/// Strictly distinct from single-note fundamental pitch (`RootNote`).
public struct MusicalKey: Hashable, Sendable {
    /// Pitch class 0...11 where 0 = C, 1 = C#/Db, 2 = D, ..., 9 = A, 10 = Bb/A#, 11 = B.
    public let tonic: Int
    public let mode: MusicalMode

    private static let majorNames = ["C", "Db", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
    private static let minorNames = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "G#", "A", "Bb", "B"]

    public init(tonic: Int, mode: MusicalMode) {
        self.tonic = ((tonic % 12) + 12) % 12
        self.mode = mode
    }

    public var displayName: String {
        mode == .major ? Self.majorNames[tonic] : "\(Self.minorNames[tonic])m"
    }

    public var longDisplayName: String {
        mode == .major ? "\(Self.majorNames[tonic]) major" : "\(Self.minorNames[tonic]) minor"
    }

    public static let allKeys: [MusicalKey] = (0..<12).flatMap { pc in
        [MusicalKey(tonic: pc, mode: .major), MusicalKey(tonic: pc, mode: .minor)]
    }

    /// Parses common studio key strings: `"Am"`, `"A minor"`, `"C"`, `"Cmaj"`, `"F#m"`, `"Db"`,
    /// `"gSharp minor"`, `"bFlat major"`, `"C# min"`, and Camelot wheel codes (`"8A"`, `"8B"`).
    public init?(parsing raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let camelot = Self.parseCamelot(trimmed) {
            self = camelot
            return
        }

        guard let (pc, _, afterNote) = NoteSpelling.parsePrefix(trimmed[...], allowWordAccidental: true, allowUppercaseFlat: true) else {
            return nil
        }

        var suffixBytes: [UInt8] = []
        suffixBytes.reserveCapacity(8)
        for ch in afterNote {
            if ch == " " || ch == "_" || ch == "-" { continue }
            guard let ascii = ch.asciiValue else { return nil }
            suffixBytes.append(ascii | 32)
            if suffixBytes.count > 6 { return nil }
        }

        let parsedMode: MusicalMode
        switch String(decoding: suffixBytes, as: UTF8.self) {
        case "", "maj", "major": parsedMode = .major
        case "m", "min", "minor": parsedMode = .minor
        default: return nil
        }
        self.init(tonic: pc, mode: parsedMode)
    }

    /// Builds a `MusicalKey` from Standard MIDI File Key Signature meta event (`0x59`).
    public init?(midiSharpsFlats sf: Int8, isMinor: Bool) {
        guard sf >= -7 && sf <= 7 else { return nil }
        let majorPC = (Int(sf) * 7 % 12 + 12) % 12
        let pc = isMinor ? (majorPC + 9) % 12 : majorPC
        self.init(tonic: pc, mode: isMinor ? .minor : .major)
    }

    private static func parseCamelot(_ raw: String) -> MusicalKey? {
        let utf8 = raw.utf8
        guard utf8.count == 2 || utf8.count == 3, let lastByte = utf8.last else { return nil }
        let letter = lastByte & ~32
        guard letter == UInt8(ascii: "A") || letter == UInt8(ascii: "B") else { return nil }
        guard let num = Int(raw.dropLast()), (1...12).contains(num) else { return nil }
        return letter == UInt8(ascii: "A")
            ? MusicalKey(tonic: (num * 7 + 1) % 12, mode: .minor)
            : MusicalKey(tonic: (num * 7 + 4) % 12, mode: .major)
    }
}

/// Fundamental pitch of a single-note / monophonic sample (e.g. an 808 bass or synth one-shot).
/// Kept explicitly separate from `MusicalKey` so single-note pitch is never confused with major/minor tonality.
public struct RootNote: Hashable, Sendable {
    public let pitchClass: Int
    public let octave: Int?
    public let midiNote: Int?

    private static let noteNames = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]

    public init(pitchClass: Int, octave: Int? = nil, midiNote: Int? = nil) {
        self.pitchClass = ((pitchClass % 12) + 12) % 12
        self.octave = octave
        self.midiNote = midiNote
    }

    public init?(midiNote: Int) {
        guard (0...127).contains(midiNote) else { return nil }
        self.pitchClass = midiNote % 12
        self.octave = (midiNote / 12) - 1
        self.midiNote = midiNote
    }

    public init?(parsing raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let (pc, _, rest) = NoteSpelling.parsePrefix(trimmed[...], allowUppercaseFlat: true) else { return nil }
        if rest.isEmpty {
            self.init(pitchClass: pc, octave: nil, midiNote: nil)
            return
        }
        guard let oct = Int(rest), (-1...8).contains(oct) else { return nil }
        let midi = (oct + 1) * 12 + pc
        guard (0...127).contains(midi) else { return nil }
        self.init(pitchClass: pc, octave: oct, midiNote: midi)
    }

    public var displayName: String {
        let name = Self.noteNames[pitchClass]
        return octave.map { "\(name)\($0)" } ?? name
    }
}

public enum MetadataSource: String, Hashable, Sendable {
    case none, embedded, midi, filename, analyzed

    public var displayLabel: String {
        switch self {
        case .none: return "Unknown"
        case .embedded: return "Embedded"
        case .midi: return "MIDI"
        case .filename: return "Filename"
        case .analyzed: return "Analyzed"
        }
    }
}

public enum AnalysisStatus: String, Hashable, Sendable {
    case pending, done, notApplicable, failed

    public var displayLabel: String {
        switch self {
        case .pending: return "Pending"
        case .done: return "Analyzed"
        case .notApplicable: return "Not Applicable"
        case .failed: return "Failed"
        }
    }
}

/// Materialized analysis state codes stored on `files.(meta_ok, feat_state, mus_state)`.
/// Numeric encoding: 0 = pending, 1 = done, 2 = failed, 3 = notApplicable.
internal struct AnalysisFlags: Equatable, Sendable {
    let metaOK: Int32
    let featState: Int32
    let musState: Int32
}

/// Lightweight summary of an `audio_embeddings` row for pure Swift flag/merge checks.
internal struct ExistingEmbeddingMeta: Sendable {
    let fileSize: Int64
    let mtime: TimeInterval
    let modelVersion: Int
    let dimensions: Int
    let vectorByteLength: Int
    let status: AnalysisStatus
    let updatedAt: TimeInterval

    var effectiveStatus: AnalysisStatus {
        switch status {
        case .failed, .notApplicable:
            return status
        case .done:
            let expectedDim = AudioFeatureExtractor.expectedDimensions
            let expectedBytes = expectedDim * MemoryLayout<Float16>.stride
            return (dimensions == expectedDim && vectorByteLength == expectedBytes) ? .done : .pending
        case .pending:
            return .pending
        }
    }
}

/// Single source of truth for BPM / Key / RootNote authority, eligibility, multi-source merging,
/// and materialized index flags — shared across `MetadataExtractor`, `MusicalAnalyzer`,
/// `BackgroundAnalysisCoordinator`, and `SQLiteSearchIndex`.
internal enum AnalysisAuthority {
    static let authoritativeFilenameBPMConfidence: Double = 0.80
    static let authoritativeFilenameKeyConfidence: Double = 0.90
    static let minRootNoteDuration: TimeInterval = 0.30
    static let minMusicalAnalysisDuration: TimeInterval = 1.5

    @inline(__always)
    static func signaturesMatch(_ sizeA: Int64, _ mtimeA: TimeInterval, _ sizeB: Int64, _ mtimeB: TimeInterval) -> Bool {
        sizeA == sizeB && abs(mtimeA - mtimeB) < 0.001
    }

    static func hasAuthoritativeBPM(_ meta: FileMetadataRecord?) -> Bool {
        guard let meta, meta.bpm != nil else { return false }
        if meta.bpmSource == .embedded || meta.bpmSource == .midi { return true }
        return meta.bpmSource == .filename && (meta.bpmConfidence ?? 0) >= authoritativeFilenameBPMConfidence
    }

    static func hasAuthoritativeKey(_ meta: FileMetadataRecord?) -> Bool {
        guard let meta, meta.musicalKey != nil else { return false }
        if meta.keySource == .embedded || meta.keySource == .midi { return true }
        return meta.keySource == .filename && (meta.keyConfidence ?? 0) >= authoritativeFilenameKeyConfidence
    }

    static func hasExactAuthoritativeRoot(_ meta: FileMetadataRecord?) -> Bool {
        guard let meta, meta.rootNote != nil else { return false }
        if meta.rootNoteSource == .embedded || meta.rootNoteSource == .midi { return true }
        return meta.rootNoteSource == .filename && meta.rootNote?.octave != nil
    }

    static func hasCompletedBPM(_ meta: FileMetadataRecord?) -> Bool {
        hasAuthoritativeBPM(meta) || hasCompleted(meta, since: FileMetadataRecord.bpmAnalysisVersion,
            preservingValueOnFailure: meta?.bpmSource == .analyzed && meta?.bpm != nil)
    }

    static func hasCompletedKey(_ meta: FileMetadataRecord?) -> Bool {
        hasAuthoritativeKey(meta) || hasCompleted(meta, since: FileMetadataRecord.currentKeyAnalysisVersion)
    }

    static func hasCompletedRoot(_ meta: FileMetadataRecord?) -> Bool {
        if hasExactAuthoritativeRoot(meta) { return true }
        guard let meta, meta.musicalAnalysisVersion >= FileMetadataRecord.rootAnalysisVersion else { return false }
        if meta.musicalAnalysisStatus == .notApplicable, let duration = meta.duration,
           duration >= minRootNoteDuration && duration < minMusicalAnalysisDuration { return true }
        return hasCompleted(meta, since: FileMetadataRecord.rootAnalysisVersion,
                            preservingValueOnFailure: meta.rootNoteSource == .analyzed && meta.rootNote != nil)
    }

    private static func hasCompleted(_ meta: FileMetadataRecord?, since version: Int, preservingValueOnFailure: Bool = false) -> Bool {
        guard let meta, meta.musicalAnalysisVersion >= version else { return false }
        return meta.musicalAnalysisStatus == .done || (preservingValueOnFailure && meta.musicalAnalysisStatus == .failed)
    }

    static func initialMusicalAnalysisStatus(for record: FileMetadataRecord) -> (status: AnalysisStatus, version: Int) {
        if let dur = record.duration, dur < minMusicalAnalysisDuration {
            let needsShortRoot = dur >= minRootNoteDuration
                && record.musicalKey == nil
                && !hasExactAuthoritativeRoot(record)
            return needsShortRoot ? (.pending, 0) : (.notApplicable, FileMetadataRecord.currentMusicalAnalysisVersion)
        }
        if hasAuthoritativeBPM(record) && hasAuthoritativeKey(record) {
            return (.done, FileMetadataRecord.currentMusicalAnalysisVersion)
        }
        return (.pending, 0)
    }

    static func needsMusicalAnalysis(for meta: FileMetadataRecord?, category: MusicFileCategory) -> Bool {
        guard category == .audio, let meta else { return false }
        guard meta.musicalAnalysisStatus != .failed else { return false }
        if let dur = meta.duration, dur < minMusicalAnalysisDuration {
            return dur >= minRootNoteDuration && meta.musicalKey == nil && !hasCompletedRoot(meta)
                && (meta.musicalAnalysisStatus != .notApplicable || meta.musicalAnalysisVersion > 0)
        }
        if meta.musicalAnalysisStatus == .notApplicable && meta.musicalAnalysisVersion > 0 { return false }
        return !hasCompletedBPM(meta) || !hasCompletedKey(meta)
            || (!hasAuthoritativeKey(meta) && !hasCompletedRoot(meta))
    }

    static func needsOnDemandMusicalAnalysis(
        for meta: FileMetadataRecord,
        category: MusicFileCategory,
        featureStatus: AnalysisStatus
    ) -> Bool {
        guard category == .audio else { return false }
        if meta.musicalAnalysisStatus == .failed || needsMusicalAnalysis(for: meta, category: category) {
            return true
        }
        if meta.musicalAnalysisStatus == .notApplicable && meta.musicalAnalysisVersion == 0 {
            if meta.duration == nil { return true }
            return featureStatus != .done
                && (meta.duration ?? 0) >= minRootNoteDuration
                && !hasExactAuthoritativeRoot(meta)
        }
        return false
    }

    /// Computes materialized v7 index flags `(meta_ok, feat_state, mus_state)` from the file row and its derived records.
    static func computeFlags(
        category: MusicFileCategory,
        fileSize: Int64,
        mtime: TimeInterval,
        metadata: FileMetadataRecord?,
        embedding: ExistingEmbeddingMeta?
    ) -> AnalysisFlags {
        let minMetaVer = category == .midi
            ? FileMetadataRecord.currentMIDIMetadataVersion
            : FileMetadataRecord.currentMetadataVersion
        let freshMeta: FileMetadataRecord? = metadata.flatMap { m in
            signaturesMatch(m.fileSize, m.mtime, fileSize, mtime) && m.metadataVersion >= minMetaVer ? m : nil
        }
        let metaOK: Int32 = freshMeta != nil ? 1 : 0

        let freshEmb: ExistingEmbeddingMeta? = embedding.flatMap { e in
            signaturesMatch(e.fileSize, e.mtime, fileSize, mtime)
                && e.modelVersion == FileMetadataRecord.currentEmbeddingModelVersion ? e : nil
        }

        let featState: Int32
        if category == .audio || category == .impulseResponse, let emb = freshEmb {
            switch emb.effectiveStatus {
            case .done: featState = 1
            case .failed: featState = 2
            case .notApplicable: featState = 3
            case .pending: featState = 0
            }
        } else {
            featState = 0
        }

        let musState: Int32
        if category == .audio, let m = freshMeta {
            if m.musicalAnalysisStatus == .failed {
                musState = 2
            } else if needsMusicalAnalysis(for: m, category: category) {
                musState = 0
            } else if m.musicalAnalysisStatus == .done {
                musState = 1
            } else if m.musicalAnalysisStatus == .notApplicable && m.musicalAnalysisVersion > 0 {
                musState = 3
            } else if let dur = m.duration, dur < minRootNoteDuration {
                musState = 3
            } else if let dur = m.duration, dur < minMusicalAnalysisDuration,
                      m.rootNoteSource == .embedded || m.rootNoteSource == .midi
                          || m.rootNote?.octave != nil
                          || (m.musicalAnalysisStatus == .notApplicable && freshEmb?.status == .done) {
                musState = 3
            } else {
                musState = 0
            }
        } else {
            musState = 0
        }

        return AnalysisFlags(metaOK: metaOK, featState: featState, musState: musState)
    }

    /// Merges incoming fast header/filename metadata with any existing DB row, preserving valid
    /// `.analyzed` musical fields when the file signature is unchanged.
    static func mergeMetadata(incoming: FileMetadataRecord, existing: FileMetadataRecord?) -> FileMetadataRecord {
        guard let existing else { return incoming }
        let sameSig = signaturesMatch(existing.fileSize, existing.mtime, incoming.fileSize, incoming.mtime)
        var out = incoming
        if out.bpm == nil {
            if sameSig && existing.bpmSource == .analyzed {
                out.bpm = existing.bpm
                out.bpmSource = existing.bpmSource
                out.bpmConfidence = existing.bpmConfidence
            } else {
                out.bpmSource = .none
                out.bpmConfidence = nil
            }
        }
        if out.bpmConflictNote == nil && sameSig {
            out.bpmConflictNote = existing.bpmConflictNote
        }
        if out.musicalKey == nil {
            if sameSig && existing.keySource == .analyzed {
                out.musicalKey = existing.musicalKey
                out.keySource = existing.keySource
                out.keyConfidence = existing.keyConfidence
            } else {
                out.keySource = .none
                out.keyConfidence = nil
            }
        }
        if out.rootNote == nil {
            if sameSig && existing.rootNoteSource == .analyzed {
                out.rootNote = existing.rootNote
                out.rootNoteSource = existing.rootNoteSource
                out.rootNoteConfidence = existing.rootNoteConfidence
            } else {
                out.rootNoteSource = .none
                out.rootNoteConfidence = nil
            }
        }
        if out.musicalAnalysisStatus == .pending {
            if sameSig {
                out.musicalAnalysisStatus = existing.musicalAnalysisStatus
                out.musicalAnalysisVersion = existing.musicalAnalysisVersion
            } else {
                out.musicalAnalysisVersion = 0
            }
        }
        return out
    }

    /// Applies a DSP musical analysis commit onto an existing metadata row respecting source authority
    /// and signature/timestamp freshness. Returns `nil` when rejected as stale.
    static func mergeMusicalCommit(
        _ commit: MusicalAnalysisCommitRecord,
        into existing: FileMetadataRecord
    ) -> FileMetadataRecord? {
        if let src = commit.source {
            guard signaturesMatch(existing.fileSize, existing.mtime, src.fileSize, src.mtime),
                  existing.updatedAt <= commit.updatedAt else {
                return nil
            }
        }
        var out = existing
        if commit.status == .failed {
            out.musicalAnalysisStatus = .failed
            // A failed decode is not evidence for a new key (including a new abstention).
            // Keep the completed version as well as the old results, for display and retry.
            out.updatedAt = commit.updatedAt
            return out
        }

        if commit.status != .notApplicable {
            if commit.status == .done && commit.rejectsAnalyzedBPM && existing.bpmSource == .analyzed {
                out.bpm = nil
                out.bpmSource = .none
                out.bpmConfidence = nil
                out.bpmConflictNote = nil
            } else if let bpm = commit.bpm, !hasAuthoritativeBPM(existing) {
                out.bpm = bpm
                out.bpmSource = .analyzed
                out.bpmConfidence = commit.bpmConfidence
                out.bpmConflictNote = commit.bpmConflictNote
            }

            let keepKey = existing.keySource == .embedded || existing.keySource == .midi
                || (existing.keySource == .filename && (existing.keyConfidence ?? 0) >= authoritativeFilenameKeyConfidence)
            if !keepKey {
                out.musicalKey = commit.musicalKey
                out.keySource = commit.musicalKey != nil ? .analyzed : .none
                out.keyConfidence = commit.keyConfidence
            }
        }

        // A key-only/legacy BPM refresh must not replace a completed Root Note or its confidence.
        // A BPM refresh of an authoritative key never attempts pitch estimation.
        if !hasCompletedRoot(existing) && (commit.rootNote != nil || !hasAuthoritativeKey(existing)) {
            switch existing.rootNoteSource {
            case .embedded, .midi:
                break
            case .filename:
                if let existingRoot = existing.rootNote, existingRoot.octave == nil,
                   let commitRoot = commit.rootNote, commitRoot.pitchClass == existingRoot.pitchClass {
                    out.rootNote = RootNote(pitchClass: existingRoot.pitchClass, octave: commitRoot.octave, midiNote: commitRoot.midiNote)
                }
            case .analyzed, .none:
                out.rootNote = commit.rootNote
                out.rootNoteSource = commit.rootNote != nil ? .analyzed : .none
                out.rootNoteConfidence = commit.rootNoteConfidence
            }
        }
        out.musicalAnalysisStatus = commit.status
        out.musicalAnalysisVersion = commit.version
        out.updatedAt = commit.updatedAt
        return out
    }

    static func shouldAcceptEmbedding(incoming: EmbeddingWriteRecord, existing: ExistingEmbeddingMeta?) -> Bool {
        guard let existing else { return true }
        guard existing.updatedAt <= incoming.updatedAt else { return false }
        let sameContext = signaturesMatch(existing.fileSize, existing.mtime, incoming.fileSize, incoming.mtime)
            && existing.modelVersion == incoming.modelVersion
        if sameContext && existing.effectiveStatus == .done && incoming.status != .done {
            return false
        }
        return true
    }

    static func formatBPM(_ bpm: Double) -> String {
        abs(bpm - bpm.rounded()) < 0.05 ? "\(Int(bpm.rounded()))" : String(format: "%.1f", bpm)
    }
}

private final class CoWBox<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

/// Complete cached technical, descriptive, and musical metadata record for a music production file.
/// Backed by copy-on-write reference storage via `@dynamicMemberLookup` so `FileMetadataRecord`
/// remains 8 bytes inline with a single ARC retain and zero per-field forwarding thunks.
@dynamicMemberLookup
public struct FileMetadataRecord: Hashable, @unchecked Sendable {
    public static let currentMetadataVersion: Int = 2
    static let currentMIDIMetadataVersion: Int = 3
    // Milestones in a shared version. v5 re-evaluates Root Note and Key; v7 re-evaluates
    // BPM with weak-grid spectral rescue while leaving Key, Root Note and embeddings unchanged.
    static let rootAnalysisVersion = 5
    static let bpmAnalysisVersion = 7
    public static let currentKeyAnalysisVersion = 6
    public static let currentMusicalAnalysisVersion = max(bpmAnalysisVersion, rootAnalysisVersion, currentKeyAnalysisVersion)
    /// v2 = `-1 dBFS` peak-normalized `AudioFeaturePrint` (loudness-invariant across quiet and mastered samples).
    public static let currentEmbeddingModelVersion: Int = 2

    public struct Payload: Hashable, Sendable {
        public var path: String
        public var fileSize: Int64
        public var mtime: TimeInterval
        public var metadataVersion: Int

        public var duration: TimeInterval?
        public var sampleRate: Double?
        public var bitDepth: Int?
        public var channels: Int?
        public var formatLabel: String?
        public var bitRate: Int?
        public var noteCount: Int?
        public var trackCount: Int?
        public var timeSignature: String?

        public var title: String?
        public var artist: String?
        public var album: String?
        public var genre: String?
        public var comment: String?

        public var bpm: Double?
        public var bpmSource: MetadataSource
        public var bpmConfidence: Double?
        public var bpmConflictNote: String?
        /// Exact beat-zero SMF tempo for playback (including implicit 120 BPM), not searchable metadata.
        public var midiPreviewBPM: Double?

        public var musicalKey: MusicalKey?
        public var keySource: MetadataSource
        public var keyConfidence: Double?

        public var rootNote: RootNote?
        public var rootNoteSource: MetadataSource
        public var rootNoteConfidence: Double?

        public var musicalAnalysisStatus: AnalysisStatus
        public var musicalAnalysisVersion: Int
        public var updatedAt: TimeInterval
    }

    private var box: CoWBox<Payload>

    @inline(__always)
    private mutating func ensureUnique() {
        if !isKnownUniquelyReferenced(&box) {
            box = CoWBox(box.value)
        }
    }

    @inline(__always)
    public subscript<T>(dynamicMember keyPath: WritableKeyPath<Payload, T>) -> T {
        get { box.value[keyPath: keyPath] }
        set {
            ensureUnique()
            box.value[keyPath: keyPath] = newValue
        }
    }

    public func matchesFile(_ entry: FileEntry) -> Bool {
        box.value.path == entry.path && AnalysisAuthority.signaturesMatch(box.value.fileSize, box.value.mtime, entry.fileSize, entry.modificationTime)
    }

    public func needsOnDemandMusicalAnalysis(category: MusicFileCategory, featureStatus: AnalysisStatus) -> Bool {
        AnalysisAuthority.needsOnDemandMusicalAnalysis(for: self, category: category, featureStatus: featureStatus)
    }

    internal init(payload: Payload) {
        self.box = CoWBox(payload)
    }

    public init(
        path: String,
        fileSize: Int64 = 0,
        mtime: TimeInterval = 0,
        metadataVersion: Int = FileMetadataRecord.currentMetadataVersion,
        duration: TimeInterval? = nil,
        sampleRate: Double? = nil,
        bitDepth: Int? = nil,
        channels: Int? = nil,
        formatLabel: String? = nil,
        bitRate: Int? = nil,
        noteCount: Int? = nil,
        trackCount: Int? = nil,
        timeSignature: String? = nil,
        title: String? = nil,
        artist: String? = nil,
        album: String? = nil,
        genre: String? = nil,
        comment: String? = nil,
        bpm: Double? = nil,
        bpmSource: MetadataSource = .none,
        bpmConfidence: Double? = nil,
        bpmConflictNote: String? = nil,
        musicalKey: MusicalKey? = nil,
        keySource: MetadataSource = .none,
        keyConfidence: Double? = nil,
        rootNote: RootNote? = nil,
        rootNoteSource: MetadataSource = .none,
        rootNoteConfidence: Double? = nil,
        musicalAnalysisStatus: AnalysisStatus = .pending,
        musicalAnalysisVersion: Int = 0,
        updatedAt: TimeInterval = Date().timeIntervalSince1970,
        midiPreviewBPM: Double? = nil
    ) {
        self.box = CoWBox(Payload(
            path: (path as NSString).standardizingPath,
            fileSize: fileSize, mtime: mtime, metadataVersion: metadataVersion,
            duration: duration, sampleRate: sampleRate, bitDepth: bitDepth, channels: channels,
            formatLabel: formatLabel, bitRate: bitRate, noteCount: noteCount, trackCount: trackCount,
            timeSignature: timeSignature, title: title, artist: artist, album: album, genre: genre,
            comment: comment, bpm: bpm, bpmSource: bpmSource, bpmConfidence: bpmConfidence,
            bpmConflictNote: bpmConflictNote, midiPreviewBPM: midiPreviewBPM,
            musicalKey: musicalKey, keySource: keySource, keyConfidence: keyConfidence,
            rootNote: rootNote, rootNoteSource: rootNoteSource, rootNoteConfidence: rootNoteConfidence,
            musicalAnalysisStatus: musicalAnalysisStatus, musicalAnalysisVersion: musicalAnalysisVersion,
            updatedAt: updatedAt
        ))
    }

    public static func == (lhs: FileMetadataRecord, rhs: FileMetadataRecord) -> Bool {
        lhs.box === rhs.box || lhs.box.value == rhs.box.value
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(box.value)
    }

    public var compactBPMText: String? {
        guard let bpm = box.value.bpm, bpm > 0 else { return nil }
        return "\(Int(bpm.rounded()))"
    }

    public var compactKeyText: String? { box.value.musicalKey?.displayName }

    public var compactRootNoteText: String? {
        guard let rootNote = box.value.rootNote else { return nil }
        return box.value.rootNoteSource == .analyzed ? "~\(rootNote.displayName)" : rootNote.displayName
    }

    public var compactDurationText: String? {
        guard let duration = box.value.duration, duration.isFinite, duration > 0 else { return nil }
        if duration < 10.0 { return String(format: "%.1fs", duration) }
        let total = Int(duration.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    public var channelLabel: String? { box.value.channels.flatMap(AudioMetadata.formatChannels) }
    public var sampleRateLabel: String? { box.value.sampleRate.flatMap(AudioMetadata.formatSampleRate) }
}

/// Usage history metrics recorded strictly on accepted external drag-and-drop completions.
public struct FileUsageStats: Hashable, Sendable {
    public let path: String
    public let useCount: Int
    public let lastUsedAt: TimeInterval
    public let firstUsedAt: TimeInterval

    public init(path: String, useCount: Int, lastUsedAt: TimeInterval, firstUsedAt: TimeInterval) {
        self.init(preStandardizedPath: (path as NSString).standardizingPath, useCount: useCount, lastUsedAt: lastUsedAt, firstUsedAt: firstUsedAt)
    }

    internal init(preStandardizedPath: String, useCount: Int, lastUsedAt: TimeInterval, firstUsedAt: TimeInterval) {
        self.path = preStandardizedPath
        self.useCount = max(0, useCount)
        self.lastUsedAt = lastUsedAt
        self.firstUsedAt = firstUsedAt
    }
}

public struct RecentlyUsedEntry: Hashable, Sendable {
    public let entry: FileEntry
    public let stats: FileUsageStats
    public let isAvailableOnDisk: Bool

    public init(entry: FileEntry, stats: FileUsageStats, isAvailableOnDisk: Bool) {
        self.entry = entry
        self.stats = stats
        self.isAvailableOnDisk = isAvailableOnDisk
    }
}

public struct AcousticSimilarityMatch: Hashable, Sendable {
    public let entry: FileEntry
    public let cosineSimilarity: Float
    public let proximityTier: Int

    public init(entry: FileEntry, cosineSimilarity: Float, proximityTier: Int) {
        self.entry = entry
        self.cosineSimilarity = cosineSimilarity
        self.proximityTier = min(max(proximityTier, 1), 5)
    }

    public static func computeProximityTier(cosine: Float, topScore: Float) -> Int {
        let clamped = max(0, min(1, cosine))
        let rel = clamped / max(0.35, topScore)
        if clamped >= 0.88 && rel >= 0.92 { return 5 }
        if clamped >= 0.78 && rel >= 0.84 { return 4 }
        if clamped >= 0.66 && rel >= 0.72 { return 3 }
        if clamped >= 0.52 { return 2 }
        return 1
    }
}
