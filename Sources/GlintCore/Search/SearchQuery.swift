import Darwin
import Foundation

/// Numeric comparison/range predicate used by metadata search filters (`bpm:`, `dur:`, `sr:`, `bit:`).
public enum NumericConstraint: Equatable, Hashable, Sendable {
    case around(Double, tolerance: Double)
    case range(min: Double, max: Double)
    case lessThan(Double)
    case lessThanOrEqual(Double)
    case greaterThan(Double)
    case greaterThanOrEqual(Double)

    public func matches(_ value: Double) -> Bool {
        switch self {
        case .around(let target, let tol): return value >= (target - tol) && value <= (target + tol)
        case .range(let lo, let hi): return value >= lo && value <= hi
        case .lessThan(let bound): return value < bound
        case .lessThanOrEqual(let bound): return value <= bound
        case .greaterThan(let bound): return value > bound
        case .greaterThanOrEqual(let bound): return value >= bound
        }
    }

    public var targetCenter: Double? {
        switch self {
        case .around(let v, _): return v
        case .range(let lo, let hi): return (lo + hi) * 0.5
        default: return nil
        }
    }
}

public struct NumericFilter: Equatable, Hashable, Sendable {
    public let constraint: NumericConstraint
    public let isNegated: Bool

    public init(constraint: NumericConstraint, isNegated: Bool = false) {
        self.constraint = constraint
        self.isNegated = isNegated
    }

    public func matches(_ value: Double?) -> Bool {
        guard let value else { return isNegated }
        return constraint.matches(value) != isNegated
    }

    /// Emits the SQLite WHERE predicate matching `matches(_:)` semantics exactly.
    internal func sqlPredicate(column: String, bind: (Double) -> Void) -> String {
        let predicate: String
        switch constraint {
        case .around(let target, let tol):
            predicate = "(\(column) >= ? AND \(column) <= ?)"
            bind(target - tol); bind(target + tol)
        case .range(let lo, let hi):
            predicate = "(\(column) >= ? AND \(column) <= ?)"
            bind(lo); bind(hi)
        case .lessThan(let bound):
            predicate = "(\(column) < ?)"; bind(bound)
        case .lessThanOrEqual(let bound):
            predicate = "(\(column) <= ?)"; bind(bound)
        case .greaterThan(let bound):
            predicate = "(\(column) > ?)"; bind(bound)
        case .greaterThanOrEqual(let bound):
            predicate = "(\(column) >= ?)"; bind(bound)
        }
        return isNegated ? "(\(column) IS NULL OR NOT \(predicate))" : "(\(column) IS NOT NULL AND \(predicate))"
    }
}

public struct KeyFilter: Equatable, Hashable, Sendable {
    public let key: MusicalKey
    public let isNegated: Bool

    public init(key: MusicalKey, isNegated: Bool = false) {
        self.key = key
        self.isNegated = isNegated
    }

    public func matches(_ value: MusicalKey?) -> Bool {
        guard let value else { return isNegated }
        return (value.tonic == key.tonic && value.mode == key.mode) != isNegated
    }

    internal var sqlPredicate: String {
        isNegated
            ? "(m.key_tonic IS NULL OR m.key_mode IS NULL OR NOT (m.key_tonic = ? AND m.key_mode = ?))"
            : "(m.key_tonic = ? AND m.key_mode = ?)"
    }
}

public struct RootNoteFilter: Equatable, Hashable, Sendable {
    public let rootNote: RootNote
    public let isNegated: Bool

    public init(rootNote: RootNote, isNegated: Bool = false) {
        self.rootNote = rootNote
        self.isNegated = isNegated
    }

    public func matches(_ value: RootNote?) -> Bool {
        guard let value else { return isNegated }
        let matched = (value.pitchClass == rootNote.pitchClass)
            && (rootNote.octave == nil || value.octave == rootNote.octave)
        return matched != isNegated
    }

    internal var sqlPredicate: String {
        if rootNote.octave != nil {
            return isNegated
                ? "(m.root_note_pc IS NULL OR m.root_note_octave IS NULL OR NOT (m.root_note_pc = ? AND m.root_note_octave = ?))"
                : "(m.root_note_pc = ? AND m.root_note_octave = ?)"
        }
        return isNegated ? "(m.root_note_pc IS NULL OR m.root_note_pc != ?)" : "(m.root_note_pc = ?)"
    }
}

public enum FileTypeTarget: Equatable, Hashable, Sendable {
    case category(MusicFileCategory)
    case fileExtension(String)

    public var queryTokenValue: String {
        switch self {
        case .category(let cat):
            switch cat {
            case .audio: return "audio"
            case .midi: return "midi"
            case .impulseResponse: return "ir"
            case .sampler: return "sampler"
            case .preset: return "preset"
            case .other: return "other"
            }
        case .fileExtension(let ext):
            return ext.lowercased()
        }
    }

    /// Canonical matching extensions for `.fileExtension` targets (shared by Swift & SQL filter paths).
    internal var matchingExtensions: [String]? {
        guard case .fileExtension(let ext) = self else { return nil }
        switch ext.lowercased() {
        case "aif", "aiff": return ["aif", "aiff", "aifc"]
        case "mid", "midi": return ["mid", "midi", "smf"]
        case let other: return [other]
        }
    }

    public func matches(entry: FileEntry) -> Bool {
        switch self {
        case .category(let cat):
            return entry.category == cat
        case .fileExtension:
            return matchingExtensions?.contains(entry.fileExtension) ?? false
        }
    }
}

public struct TypeFilter: Equatable, Hashable, Sendable {
    public let target: FileTypeTarget
    public let isNegated: Bool

    public init(target: FileTypeTarget, isNegated: Bool = false) {
        self.target = target
        self.isNegated = isNegated
    }

    public func matches(entry: FileEntry) -> Bool {
        target.matches(entry: entry) != isNegated
    }
}

public enum ChannelTarget: String, Equatable, Hashable, Sendable, CaseIterable {
    case mono, stereo, multi

    public func matches(_ channels: Int?) -> Bool {
        guard let channels, channels > 0 else { return false }
        switch self {
        case .mono: return channels == 1
        case .stereo: return channels == 2
        case .multi: return channels > 2
        }
    }

    internal var sqlExpression: String {
        switch self {
        case .mono: return "m.channels = 1"
        case .stereo: return "m.channels = 2"
        case .multi: return "m.channels > 2"
        }
    }
}

public struct ChannelFilter: Equatable, Hashable, Sendable {
    public let target: ChannelTarget
    public let isNegated: Bool

    public init(target: ChannelTarget, isNegated: Bool = false) {
        self.target = target
        self.isNegated = isNegated
    }

    public func matches(_ channels: Int?) -> Bool {
        guard channels != nil else { return isNegated }
        return target.matches(channels) != isNegated
    }

    internal var sqlPredicate: String {
        isNegated ? "(m.channels IS NULL OR NOT (\(target.sqlExpression)))" : "(m.channels IS NOT NULL AND \(target.sqlExpression))"
    }
}

/// Structured filter representation synced bidirectionally with the Trackpad Filter Popover UI
/// so GUI filtering and typed search syntax share a single consistent semantics.
public struct SearchFilterState: Equatable, Sendable {
    public var category: MusicFileCategory?
    public var bpmMin: Double?
    public var bpmMax: Double?
    public var key: MusicalKey?
    public var excludedKeywords: [String]

    public init(
        category: MusicFileCategory? = nil,
        bpmMin: Double? = nil,
        bpmMax: Double? = nil,
        key: MusicalKey? = nil,
        excludedKeywords: [String] = []
    ) {
        self.category = category
        self.bpmMin = bpmMin
        self.bpmMax = bpmMax
        self.key = key
        self.excludedKeywords = excludedKeywords
    }

    public var isEmpty: Bool {
        category == nil && bpmMin == nil && bpmMax == nil && key == nil && excludedKeywords.isEmpty
    }

    fileprivate var bpmQueryToken: String? {
        if let lo = bpmMin, let hi = bpmMax {
            if abs(lo - hi) < 0.01 { return "bpm:\(Self.fmtNumber(lo))" }
            return "bpm:\(Self.fmtNumber(min(lo, hi)))-\(Self.fmtNumber(max(lo, hi)))"
        }
        if let lo = bpmMin { return "bpm:>=\(Self.fmtNumber(lo))" }
        if let hi = bpmMax { return "bpm:<=\(Self.fmtNumber(hi))" }
        return nil
    }

    private static func fmtNumber(_ value: Double) -> String {
        let rounded = value.rounded()
        return abs(value - rounded) < 0.01 ? String(format: "%.0f", rounded) : String(format: "%.1f", value)
    }
}

/// Extended multi-keyword AND search query with exclusion and structured metadata filters:
/// - Space-separated order-independent Unicode-folded substring AND keywords (`modern kick`);
///   case, canonical composition, compatibility width, and diacritic variants match equivalently
/// - Exclusion tokens prefixed with `-` (`kick -loop`, `vocal -wet`)
/// - Metadata filters: `bpm:128`, `bpm:120-140`, `bpm:>125`, `key:Am`, `dur:<0.3s`, `dur:1s-4s`,
///   `type:midi`, `ext:wav`, `sr:48k`, `bit:24`, `ch:mono`, plus negated forms (`-type:midi`, `-key:Am`).
public struct SearchQuery: Equatable, Sendable {
    public let rawQuery: String
    public let positiveTokens: [String]
    public let excludedTokens: [String]
    public let bpmFilters: [NumericFilter]
    public let durationFilters: [NumericFilter]
    public let sampleRateFilters: [NumericFilter]
    public let bitDepthFilters: [NumericFilter]
    public let keyFilters: [KeyFilter]
    public let rootNoteFilters: [RootNoteFilter]
    public let typeFilters: [TypeFilter]
    public let channelFilters: [ChannelFilter]

    public var hasMetadataFilters: Bool {
        requiresFileMetadata || !typeFilters.isEmpty
    }

    /// True if any filter requires inspecting `FileMetadataRecord` (BPM, Key, RootNote, Duration, SampleRate, BitDepth, Channels).
    public var requiresFileMetadata: Bool {
        !bpmFilters.isEmpty || !durationFilters.isEmpty || !sampleRateFilters.isEmpty
            || !bitDepthFilters.isEmpty || !keyFilters.isEmpty
            || !rootNoteFilters.isEmpty || !channelFilters.isEmpty
    }

    public var hasAnyCriteria: Bool {
        !positiveTokens.isEmpty || !excludedTokens.isEmpty || hasMetadataFilters
    }

    public var isEmpty: Bool { !hasAnyCriteria }

    public init(_ raw: String) {
        self.rawQuery = raw
        var pos: [String] = []
        var exc: [String] = []
        var bpms: [NumericFilter] = []
        var durs: [NumericFilter] = []
        var srs: [NumericFilter] = []
        var bits: [NumericFilter] = []
        var keys: [KeyFilter] = []
        var roots: [RootNoteFilter] = []
        var types: [TypeFilter] = []
        var chs: [ChannelFilter] = []

        for originalPart in raw.split(whereSeparator: \.isWhitespace) {
            if originalPart == "-" { continue }
            let isNegated = originalPart.hasPrefix("-") && originalPart.count > 1
            let body = isNegated ? originalPart.dropFirst() : originalPart

            if let colonIdx = body.firstIndex(of: ":") {
                let field = body[..<colonIdx].lowercased()
                let value = body[body.index(after: colonIdx)...]
                var handledField = true
                switch field {
                case "bpm", "tempo":
                    if !value.isEmpty, let c = Self.parseNumericConstraint(value, unitParser: Self.parsePlainNumber, exactIntegerTolerance: 0.5) {
                        bpms.append(NumericFilter(constraint: c, isNegated: isNegated))
                    }
                case "dur", "duration", "len", "length":
                    if !value.isEmpty, let c = Self.parseNumericConstraint(value, unitParser: Self.parseDurationSeconds, exactIntegerTolerance: 0.05) {
                        durs.append(NumericFilter(constraint: c, isNegated: isNegated))
                    }
                case "sr", "rate", "samplerate":
                    if !value.isEmpty, let c = Self.parseNumericConstraint(value, unitParser: Self.parseSampleRateHz, exactIntegerTolerance: 100.0) {
                        srs.append(NumericFilter(constraint: c, isNegated: isNegated))
                    }
                case "bit", "bits", "bitdepth":
                    if !value.isEmpty, let c = Self.parseNumericConstraint(value, unitParser: Self.parseBitDepth, exactIntegerTolerance: 0.1) {
                        bits.append(NumericFilter(constraint: c, isNegated: isNegated))
                    }
                case "key":
                    if !value.isEmpty, let k = MusicalKey(parsing: String(value)) {
                        keys.append(KeyFilter(key: k, isNegated: isNegated))
                    }
                case "root", "note", "pitch":
                    if !value.isEmpty, let r = RootNote(parsing: String(value)) {
                        roots.append(RootNoteFilter(rootNote: r, isNegated: isNegated))
                    }
                case "type", "cat", "category", "ext", "format":
                    if !value.isEmpty, let t = Self.parseTypeTarget(value) {
                        types.append(TypeFilter(target: t, isNegated: isNegated))
                    }
                case "ch", "channel", "channels":
                    if !value.isEmpty, let c = Self.parseChannelTarget(value) {
                        chs.append(ChannelFilter(target: c, isNegated: isNegated))
                    }
                default:
                    handledField = false
                }
                if handledField { continue }
            }

            let normalizedBody = Self.normalizeSearchToken(String(body))
            if isNegated { exc.append(normalizedBody) } else { pos.append(normalizedBody) }
        }

        self.positiveTokens = pos
        self.excludedTokens = exc
        self.bpmFilters = bpms
        self.durationFilters = durs
        self.sampleRateFilters = srs
        self.bitDepthFilters = bits
        self.keyFilters = keys
        self.rootNoteFilters = roots
        self.typeFilters = types
        self.channelFilters = chs
    }

    /// Extracts a `SearchFilterState` representing the active structured filters & exclusions for GUI sync.
    public var extractedFilterState: SearchFilterState {
        var state = SearchFilterState()
        for filter in typeFilters where !filter.isNegated {
            if case .category(let category) = filter.target {
                state.category = category
                break
            }
        }
        if let firstBPM = bpmFilters.first(where: { !$0.isNegated }) {
            switch firstBPM.constraint {
            case .around(let v, _): state.bpmMin = v; state.bpmMax = v
            case .range(let lo, let hi): state.bpmMin = lo; state.bpmMax = hi
            case .greaterThan(let v), .greaterThanOrEqual(let v): state.bpmMin = v
            case .lessThan(let v), .lessThanOrEqual(let v): state.bpmMax = v
            }
        }
        if let firstKey = keyFilters.first(where: { !$0.isNegated }) {
            state.key = firstKey.key
        }
        state.excludedKeywords = excludedTokens
        return state
    }

    /// Edits only the sections that changed. Text-only filters and the original spelling of untouched
    /// criteria (e.g. `tempo:>120`, `dur:<=300ms` or `-key:Am`) survive popover edits and Reset.
    public func applying(filterState state: SearchFilterState) -> String {
        let previous = extractedFilterState
        let categoryChanged = state.category != previous.category
        let keyChanged = state.key != previous.key
        let exclusions = state.excludedKeywords
            .map { Self.normalizeSearchToken($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.isEmpty }
        let exclusionsChanged = Set(exclusions) != Set(previous.excludedKeywords)
        var bpmChanged = false
        var bpmToken: String?
        if state.bpmMin != previous.bpmMin || state.bpmMax != previous.bpmMax {
            bpmToken = state.bpmQueryToken
            bpmChanged = SearchQuery(bpmToken ?? "").bpmFilters != bpmFilters.filter { !$0.isNegated }
        }
        guard categoryChanged || bpmChanged || keyChanged || exclusionsChanged else { return rawQuery }

        var parts = rawQuery.split(whereSeparator: \.isWhitespace).map(String.init).filter { token in
            let filter = SearchQuery(token).extractedFilterState
            return !(categoryChanged && filter.category != nil
                     || bpmChanged && (filter.bpmMin != nil || filter.bpmMax != nil)
                     || keyChanged && filter.key != nil
                     || exclusionsChanged && !filter.excludedKeywords.isEmpty)
        }
        if categoryChanged, let category = state.category {
            parts.append("type:\(FileTypeTarget.category(category).queryTokenValue)")
        }
        if bpmChanged, let bpmToken { parts.append(bpmToken) }
        if keyChanged, let key = state.key { parts.append("key:\(key.displayName)") }
        if exclusionsChanged { parts.append(contentsOf: exclusions.map { "-\($0)" }) }
        return parts.joined(separator: " ")
    }

    /// Canonical lowercase form that preserves compatibility distinctions while making
    /// canonically equivalent file names use one representation.
    static func canonicalSearchText(_ value: String) -> String {
        let lower = value.lowercased()
        return lower.utf8.allSatisfy { $0 < 128 } ? lower : lower.precomposedStringWithCanonicalMapping
    }

    /// Search matching form. Compatibility composition folds full-width ASCII and half-width
    /// katakana; Unicode case/diacritic folding then makes the same spelling findable across
    /// accented and unaccented representations. The ASCII fast path is byte-for-byte unchanged.
    static func normalizeSearchText(_ value: String) -> String {
        let lower = value.lowercased()
        guard !lower.utf8.allSatisfy({ $0 < 128 }) else { return lower }
        return lower.precomposedStringWithCompatibilityMapping.folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        ).precomposedStringWithCanonicalMapping
    }

    /// Compatibility decomposition can turn a standalone spacing accent (for example `´`)
    /// into plain whitespace. Never let that whitespace-only result act as a keyword that
    /// matches every spaced file name; retain the canonical token so it simply has no hit.
    private static func normalizeSearchToken(_ value: String) -> String {
        let folded = normalizeSearchText(value).trimmingCharacters(in: .whitespacesAndNewlines)
        return folded.isEmpty ? canonicalSearchText(value) : folded
    }

    public static func makeSearchText(displayParentPath: String, name: String) -> String {
        normalizeSearchText(displayParentPath.isEmpty ? name : "\(displayParentPath)/\(name)")
    }

    /// Zero-bridge UTF-8 byte substring search matching SQLite `instr()` semantics.
    @inline(__always)
    internal static func utf8Contains(_ haystack: String, needle: String) -> Bool {
        if needle.isEmpty { return true }
        var hay = haystack
        var ndl = needle
        return hay.withUTF8 { hBuf in
            ndl.withUTF8 { nBuf in
                guard nBuf.count <= hBuf.count, let hBase = hBuf.baseAddress, let nBase = nBuf.baseAddress else {
                    return false
                }
                return memmem(hBase, hBuf.count, nBase, nBuf.count) != nil
            }
        }
    }

    /// Evaluates positive and excluded keyword substring matching against lowercased search text.
    public func matches(searchTextLower: String) -> Bool {
        for token in positiveTokens where !Self.utf8Contains(searchTextLower, needle: token) {
            return false
        }
        for excluded in excludedTokens where Self.utf8Contains(searchTextLower, needle: excluded) {
            return false
        }
        return true
    }

    /// Evaluates all keyword, exclusion, type, and metadata filters against `entry` and optional metadata.
    public func matches(entry: FileEntry, metadata: FileMetadataRecord? = nil) -> Bool {
        let combined = Self.makeSearchText(displayParentPath: entry.displayParentPath, name: entry.name)
        guard matches(searchTextLower: combined) else { return false }

        for filter in typeFilters where !filter.matches(entry: entry) { return false }

        let meta = metadata ?? entry.metadata
        for filter in bpmFilters where !filter.matches(meta?.bpm) { return false }
        for filter in durationFilters where !filter.matches(meta?.duration) { return false }
        for filter in sampleRateFilters where !filter.matches(meta?.sampleRate) { return false }
        for filter in bitDepthFilters where !filter.matches(meta?.bitDepth.map(Double.init)) { return false }
        for filter in keyFilters where !filter.matches(meta?.musicalKey) { return false }
        for filter in rootNoteFilters where !filter.matches(meta?.rootNote) { return false }
        for filter in channelFilters where !filter.matches(meta?.channels) { return false }
        return true
    }

    // MARK: - Relevance + Usage-Frequency Ranking

    public func combinedRankScore(
        entry: FileEntry,
        usage: FileUsageStats? = nil,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> Double {
        let metadata = entry.metadata
        let usage = usage ?? entry.usageStats
        return rankScore(name: entry.name, category: entry.category, bpm: metadata?.bpm,
                         bpmSource: metadata?.bpmSource, keySource: metadata?.keySource,
                         useCount: usage?.useCount ?? 0, lastUsedAt: usage?.lastUsedAt ?? 0, now: now)
    }

    private static let log2Of17: Double = log2(17.0)

    /// Bounded usage boost in `[0.0, 28.0]` (frequency saturation + 21-day half-life recency decay).
    public static func usageBoost(for usage: FileUsageStats?, now: TimeInterval = Date().timeIntervalSince1970) -> Double {
        usageBoost(count: usage?.useCount ?? 0, lastUsedAt: usage?.lastUsedAt ?? 0, now: now)
    }

    internal static func usageBoost(count: Int, lastUsedAt: TimeInterval, now: TimeInterval) -> Double {
        guard count > 0 else { return 0 }
        let freqNorm = min(1.0, log2(1.0 + Double(count)) / log2Of17)
        let ageDays = max(0.0, (now - lastUsedAt) / 86_400.0)
        let recency = pow(0.5, ageDays / 21.0)
        return 28.0 * freqNorm * (0.35 + 0.65 * recency)
    }

    /// Precomputed token bytes & filter centers for zero-allocation hot-path scoring in `SQLiteSearchIndex`.
    internal struct CompiledScorer {
        let tokenUTF8: [[UInt8]]
        let allTokensASCII: Bool
        let bpmCenters: [Double]
        let hasBPMFilters: Bool
        let hasKeyFilters: Bool

        init(query: SearchQuery) {
            self.tokenUTF8 = query.positiveTokens.map { Array($0.utf8) }
            self.allTokensASCII = query.positiveTokens.allSatisfy { tok in
                tok.utf8.allSatisfy { $0 >= 0x20 && $0 < 0x80 }
            }
            self.bpmCenters = query.bpmFilters.compactMap { $0.isNegated ? nil : $0.constraint.targetCenter }
            self.hasBPMFilters = !query.bpmFilters.isEmpty
            self.hasKeyFilters = !query.keyFilters.isEmpty
        }

        @inline(__always)
        static func categoryBonus(firstByte: UInt8) -> Double {
            switch firstByte {
            case UInt8(ascii: "a"), UInt8(ascii: "m"), UInt8(ascii: "i"): return 12
            case UInt8(ascii: "s"), UInt8(ascii: "p"): return 6
            default: return 0
            }
        }

        @inline(__always)
        static func bpmSourceBonus(firstByte: UInt8) -> Double {
            switch firstByte {
            case UInt8(ascii: "f"): return 2.0
            case UInt8(ascii: "e"), UInt8(ascii: "m"): return 3.0
            default: return 0.0
            }
        }

        @inline(__always)
        static func keySourceBonus(firstByte: UInt8) -> Double {
            switch firstByte {
            case UInt8(ascii: "f"): return 2.5
            case UInt8(ascii: "e"), UInt8(ascii: "m"): return 4.0
            default: return 0.0
            }
        }

        /// Scores an ASCII filename directly from its raw C UTF-8 buffer without allocating any `String`.
        /// Returns `nil` if the filename contains non-ASCII/control bytes or exceeds 256 bytes (caller falls back to Swift).
        @inline(__always)
        func scoreRawName(
            ptr: UnsafePointer<UInt8>,
            length: Int,
            categoryBonus: Double,
            bpm: Double?,
            bpmSourceBonus: Double,
            keySourceBonus: Double,
            usageBoost: Double
        ) -> (score: Double, nameCount: Int)? {
            guard length <= 256 else { return nil }
            var score = categoryBonus + usageBoost
            if !tokenUTF8.isEmpty {
                guard allTokensASCII else { return nil }
                return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(1, length)) { buf in
                    guard let base = buf.baseAddress else { return nil }
                    var lastDot = -1
                    for i in 0..<length {
                        let b = ptr[i]
                        if b < 0x20 || b >= 0x80 { return nil }
                        let lb = (b >= 65 && b <= 90) ? (b | 32) : b
                        base[i] = lb
                        if lb == UInt8(ascii: ".") { lastDot = i }
                    }
                    let stemLen = lastDot > 0 ? lastDot : length
                    var allInName = true
                    for (index, tok) in tokenUTF8.enumerated() {
                        let tLen = tok.count
                        guard tLen <= length else {
                            allInName = false
                            score += 10
                            continue
                        }
                        let found: Bool = tok.withUnsafeBufferPointer { tBuf in
                            guard let tPtr = tBuf.baseAddress else { return false }
                            if memcmp(base, tPtr, tLen) == 0 {
                                score += 40 + (index == 0 ? 50 : 20)
                                if stemLen == tLen { score += 45 }
                                return true
                            }
                            if memmem(base, length, tPtr, tLen) != nil {
                                score += 40
                                return true
                            }
                            return false
                        }
                        if !found {
                            allInName = false
                            score += 10
                        }
                    }
                    if allInName { score += 60 }
                    return (score + metadataBonus(bpm: bpm, bpmSourceBonus: bpmSourceBonus, keySourceBonus: keySourceBonus), length)
                }
            } else {
                // No positive tokens: verify ASCII to get exact grapheme count without String allocation.
                for i in 0..<length {
                    let b = ptr[i]
                    if b < 0x20 || b >= 0x80 { return nil }
                }
                return (score + metadataBonus(bpm: bpm, bpmSourceBonus: bpmSourceBonus, keySourceBonus: keySourceBonus), length)
            }
        }

        @inline(__always)
        private func metadataBonus(bpm: Double?, bpmSourceBonus: Double, keySourceBonus: Double) -> Double {
            var bonus = 0.0
            if let bpm {
                for center in bpmCenters { bonus += max(0, 8.0 - abs(bpm - center) * 0.5) }
                if hasBPMFilters { bonus += bpmSourceBonus }
            }
            if hasKeyFilters { bonus += keySourceBonus }
            return bonus
        }
    }

    func rankScore(name: String, category: MusicFileCategory, bpm: Double?, bpmSource: MetadataSource?, keySource: MetadataSource?,
                   useCount: Int, lastUsedAt: TimeInterval, now: TimeInterval) -> Double {
        rankScore(name: name, category: category, bpm: bpm, bpmSource: bpmSource, keySource: keySource,
                  usageBoost: Self.usageBoost(count: useCount, lastUsedAt: lastUsedAt, now: now))
    }

    func rankScore(name: String, category: MusicFileCategory, bpm: Double?, bpmSource: MetadataSource?, keySource: MetadataSource?,
                   usageBoost: Double) -> Double {
        var score: Double = 0
        if !positiveTokens.isEmpty {
            let lowerName = Self.normalizeSearchText(name)
            let lowerStem: Substring
            if let dot = lowerName.lastIndex(of: "."), dot != lowerName.startIndex {
                lowerStem = lowerName[..<dot]
            } else {
                lowerStem = lowerName[...]
            }
            var allInName = true
            for (index, token) in positiveTokens.enumerated() {
                if let range = lowerName.range(of: token) {
                    score += 40
                    if range.lowerBound == lowerName.startIndex {
                        score += (index == 0 ? 50 : 20)
                    }
                    if lowerStem == token {
                        score += 45
                    }
                } else {
                    allInName = false
                    score += 10
                }
            }
            if allInName { score += 60 }
        }

        if let bpm {
            for filter in bpmFilters where !filter.isNegated {
                if let center = filter.constraint.targetCenter { score += max(0, 8.0 - abs(bpm - center) * 0.5) }
            }
            if !bpmFilters.isEmpty && (bpmSource == .embedded || bpmSource == .midi || bpmSource == .filename) {
                score += bpmSource == .filename ? 2.0 : 3.0
            }
        }
        if !keyFilters.isEmpty && (keySource == .embedded || keySource == .midi || keySource == .filename) {
            score += keySource == .filename ? 2.5 : 4.0
        }

        switch category {
        case .audio, .midi, .impulseResponse: score += 12
        case .sampler, .preset: score += 6
        case .other: break
        }
        return score + usageBoost
    }

    public func sortEntries(
        _ entries: [FileEntry],
        usageByPath: [String: FileUsageStats] = [:],
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> [FileEntry] {
        guard entries.count > 1 else { return entries }
        guard hasAnyCriteria else {
            var copy = entries
            NaturalSortComparator.sortInPlace(&copy, by: \.name)
            return copy
        }
        let cmp = NaturalSortComparator()
        let keys = entries.map { entry in
            (
                rank: Rank(score: combinedRankScore(entry: entry, usage: usageByPath[entry.path], now: now), name: entry.name, path: entry.path),
                cfName: entry.name as CFString
            )
        }
        return keys.indices.sorted { a, b in
            keys[a].rank.precedes(keys[b].rank, cfNameA: keys[a].cfName, cfNameB: keys[b].cfName, comparator: cmp)
        }.map { entries[$0] }
    }

    struct Rank: Sendable {
        let bucket: Double
        let nameCount: Int
        let name: String
        let path: String

        init(score: Double, name: String, path: String) {
            self.bucket = Self.bucket(for: score)
            self.nameCount = name.count
            self.name = name
            self.path = path
        }

        init(bucket: Double, nameCount: Int, name: String, path: String) {
            self.bucket = bucket
            self.nameCount = nameCount
            self.name = name
            self.path = path
        }

        // A transitive tie rule; pairwise epsilon cannot define a stable top K.
        static func bucket(for score: Double) -> Double { score.isFinite ? (score * 1000).rounded() : 0 }

        func precedes(_ other: Rank) -> Bool {
            precedes(other, cfNameA: name as CFString, cfNameB: other.name as CFString, comparator: NaturalSortComparator())
        }

        @inline(__always)
        func precedes(_ other: Rank, cfNameA: CFString, cfNameB: CFString, comparator: NaturalSortComparator) -> Bool {
            if bucket != other.bucket { return bucket > other.bucket }
            if nameCount != other.nameCount { return nameCount < other.nameCount }
            if name != other.name {
                let order = comparator.compare(cfNameA, cfNameB)
                if order != .compareEqualTo { return order == .compareLessThan }
            }
            return path.utf8.lexicographicallyPrecedes(other.path.utf8)
        }
    }

    // MARK: - Parsing Helpers

    private static func parseNonNegDouble(_ s: Substring) -> Double? {
        guard let v = Double(s), v.isFinite, v >= 0 else { return nil }
        return v
    }

    private static func parseNumericConstraint(
        _ raw: Substring,
        unitParser: (Substring) -> Double?,
        exactIntegerTolerance: Double
    ) -> NumericConstraint? {
        let s = raw.lowercased()[...]
        guard !s.isEmpty else { return nil }

        if s.hasPrefix("<=") { return unitParser(s.dropFirst(2)).map(NumericConstraint.lessThanOrEqual) }
        if s.hasPrefix(">=") { return unitParser(s.dropFirst(2)).map(NumericConstraint.greaterThanOrEqual) }
        if s.hasPrefix("<") { return unitParser(s.dropFirst(1)).map(NumericConstraint.lessThan) }
        if s.hasPrefix(">") { return unitParser(s.dropFirst(1)).map(NumericConstraint.greaterThan) }

        if let dots = s.range(of: "..") {
            if let lo = unitParser(s[..<dots.lowerBound]), let hi = unitParser(s[dots.upperBound...]) {
                return .range(min: min(lo, hi), max: max(lo, hi))
            }
            return nil
        }
        if let dash = s.firstIndex(of: "-"), dash != s.startIndex, dash != s.index(before: s.endIndex),
           let lo = unitParser(s[..<dash]), let hi = unitParser(s[s.index(after: dash)...]) {
            return .range(min: min(lo, hi), max: max(lo, hi))
        }

        guard let single = unitParser(s) else { return nil }
        let tol = s.contains(".") ? min(exactIntegerTolerance, 0.15) : exactIntegerTolerance
        return .around(single, tolerance: tol)
    }

    private static func parsePlainNumber(_ raw: Substring) -> Double? {
        let clean = raw.hasSuffix("bpm") ? raw.dropLast(3) : raw
        return parseNonNegDouble(clean)
    }

    private static func parseDurationSeconds(_ raw: Substring) -> Double? {
        if raw.hasSuffix("ms") { return parseNonNegDouble(raw.dropLast(2)).map { $0 / 1000.0 } }
        if raw.hasSuffix("sec") { return parseNonNegDouble(raw.dropLast(3)) }
        if raw.hasSuffix("s") { return parseNonNegDouble(raw.dropLast(1)) }
        if raw.hasSuffix("min") { return parseNonNegDouble(raw.dropLast(3)).map { $0 * 60.0 } }
        if raw.hasSuffix("m") { return parseNonNegDouble(raw.dropLast(1)).map { $0 * 60.0 } }
        if let colon = raw.firstIndex(of: ":") {
            guard let mins = parseNonNegDouble(raw[..<colon]),
                  let secs = parseNonNegDouble(raw[raw.index(after: colon)...]) else { return nil }
            return mins * 60.0 + secs
        }
        return parseNonNegDouble(raw)
    }

    private static func parseSampleRateHz(_ raw: Substring) -> Double? {
        let s = raw.hasSuffix("hz") ? raw.dropLast(2) : raw
        if s.hasSuffix("k") {
            guard let v = parseNonNegDouble(s.dropLast()), v > 0 else { return nil }
            return v * 1000.0
        }
        guard let v = parseNonNegDouble(s), v > 0 else { return nil }
        return v < 500 ? v * 1000.0 : v
    }

    private static func parseBitDepth(_ raw: Substring) -> Double? {
        let s: Substring
        if raw.hasSuffix("-bit") { s = raw.dropLast(4) }
        else if raw.hasSuffix("bit") { s = raw.dropLast(3) }
        else { s = raw }
        guard let v = parseNonNegDouble(s), v > 0 else { return nil }
        return v
    }

    private static func parseTypeTarget(_ raw: Substring) -> FileTypeTarget? {
        var s = raw.lowercased()[...]
        while s.first == "." { s = s.dropFirst() }
        while s.last == "." { s = s.dropLast() }
        guard !s.isEmpty else { return nil }
        switch s {
        case "audio", "sample", "samples": return .category(.audio)
        case "midi", "mid", "smf": return .category(.midi)
        case "ir", "impulse", "impulseresponse": return .category(.impulseResponse)
        case "sampler", "instrument": return .category(.sampler)
        case "preset", "presets", "patch": return .category(.preset)
        default: return .fileExtension(String(s))
        }
    }

    private static func parseChannelTarget(_ raw: Substring) -> ChannelTarget? {
        switch raw.lowercased() {
        case "mono", "1", "1ch", "m": return .mono
        case "stereo", "2", "2ch", "st", "s": return .stereo
        case "multi", "surround", "multichannel": return .multi
        default: return nil
        }
    }
}
