import Foundation

/// Structured BPM, Musical Key, and single-note Root Pitch candidates extracted purely from a sample filename.
/// Explicitly separates high-confidence explicit tags (`128BPM`, `F#m`, `C2`), contextual values
/// (`FB_Chords_150_F#m`), and candidate single-note root pitches (`808_Kick_01_C`).
public struct FilenameMetadataResult: Equatable, Sendable {
    public let bpm: Double?
    public let bpmConfidence: Double
    public let bpmIsExplicit: Bool

    public let musicalKey: MusicalKey?
    public let keyConfidence: Double

    public let rootNote: RootNote?
    public let rootNoteConfidence: Double
    public let rootNoteIsCandidate: Bool

    public let isLikelyOneShotName: Bool
    public let isLikelyLoopName: Bool

    public static let empty = FilenameMetadataResult()

    public init(
        bpm: Double? = nil,
        bpmConfidence: Double = 0,
        bpmIsExplicit: Bool = false,
        musicalKey: MusicalKey? = nil,
        keyConfidence: Double = 0,
        rootNote: RootNote? = nil,
        rootNoteConfidence: Double = 0,
        rootNoteIsCandidate: Bool = false,
        isLikelyOneShotName: Bool = false,
        isLikelyLoopName: Bool = false
    ) {
        self.bpm = bpm
        self.bpmConfidence = bpmConfidence
        self.bpmIsExplicit = bpmIsExplicit
        self.musicalKey = musicalKey
        self.keyConfidence = keyConfidence
        self.rootNote = rootNote
        self.rootNoteConfidence = rootNoteConfidence
        self.rootNoteIsCandidate = rootNoteIsCandidate
        self.isLikelyOneShotName = isLikelyOneShotName
        self.isLikelyLoopName = isLikelyLoopName
    }
}

/// Fast, deterministic parser for commercial sample pack filenames (Splice, Loopmasters,
/// Cymatics, Vengeance, KSHMR, Ableton/Logic Packs, etc.).
public enum FilenameMetadataParser {
    private struct TokenFlags: OptionSet {
        let rawValue: UInt16
        static let hardwarePrefix     = TokenFlags(rawValue: 1 << 0)
        static let nonBPMPrefix       = TokenFlags(rawValue: 1 << 1)
        static let nonBPMSuffix       = TokenFlags(rawValue: 1 << 2)
        static let explicitLoop       = TokenFlags(rawValue: 1 << 3)
        static let loopContext        = TokenFlags(rawValue: 1 << 4)
        static let oneShot            = TokenFlags(rawValue: 1 << 5)
        static let pitchedRootContext = TokenFlags(rawValue: 1 << 6)
        static let openClosedHat      = TokenFlags(rawValue: 1 << 7)
        static let nonNotePrefix      = TokenFlags(rawValue: 1 << 8)
        static let acronymFollower    = TokenFlags(rawValue: 1 << 9)
        static let sectionFollower    = TokenFlags(rawValue: 1 << 10)
    }

    private struct Token {
        let raw: Substring
        let lower: String
        let flags: TokenFlags
        let prevSeparator: Character?
        let inBrackets: Bool
    }

    private struct IndexMask {
        var bits: UInt64 = 0
        var overflow: Set<Int>? = nil

        mutating func insert(_ i: Int) {
            if i >= 0 && i < 64 { bits |= (1 << UInt64(i)) }
            else { overflow = (overflow ?? []).union([i]) }
        }

        func contains(_ i: Int) -> Bool {
            i >= 0 && i < 64 ? (bits & (1 << UInt64(i))) != 0 : (overflow?.contains(i) ?? false)
        }

        mutating func formUnion(_ other: IndexMask) {
            bits |= other.bits
            if let ov = other.overflow { overflow = (overflow ?? []).union(ov) }
        }
    }

    /// Single consolidated lexicon mapping each lowercased studio keyword to its bitmask of roles.
    /// Replaces 11 overlapping `Set<String>` tables with 1 hash lookup per token during tokenization.
    private static let lexicon: [String: TokenFlags] = {
        var map: [String: TokenFlags] = [:]
        map.reserveCapacity(256)
        func add(_ words: [String], _ flag: TokenFlags) {
            for w in words { map[w, default: []].insert(flag) }
        }
        add([
            "tr", "tb", "sh", "cr", "sp", "mpc", "jv", "jp", "jx", "jd", "ms", "dx", "tx",
            "juno", "jupiter", "prophet", "moog", "korg", "roland", "oberheim", "linn", "akai",
            "emu", "boss", "arp", "mks", "ob", "la", "ua", "ssl", "api", "neve", "dbx", "lexicon",
            "eventide", "strymon", "nord", "virus", "moogerfooger", "minimoog", "sub"
        ], .hardwarePrefix)
        add([
            "v", "ver", "version", "rev", "pt", "part", "vol", "no", "num", "nr", "take", "tk",
            "ch", "channel", "track", "trk", "kit", "pack", "bank", "patch", "preset", "op", "osc",
            "bar", "bars", "beat", "beats", "db", "eq", "lp", "hp", "bp", "lpf", "hpf", "hz", "khz",
            "bit", "bits", "oct", "midi", "cc", "seq", "pat", "pattern", "var", "alt", "mix",
            "layer", "stem", "sample", "snd", "sfx", "mic", "room", "bus", "aux", "out", "in",
            "group", "grp", "vel", "rr", "round", "comp", "delay", "reverb", "size"
        ], .nonBPMPrefix)
        add([
            "hz", "khz", "k", "bit", "bits", "db", "ms", "sec", "secs", "s", "min", "mins",
            "bar", "bars", "beat", "beats", "ch", "channels", "mb", "kb", "mm", "cm", "px", "x", "oct"
        ], .nonBPMSuffix)
        add([
            "loop", "loops", "lp", "groove", "break", "breaks", "toploop",
            "drumloop", "bassloop", "percloop", "hatloop", "beat", "beats"
        ], [.explicitLoop, .loopContext])
        add([
            "grooves", "breakbeat", "top", "full", "drumloops", "chord", "chords", "prog",
            "progression", "melody", "melodic", "arp", "arpeggio", "riff", "lick", "phrase",
            "hook", "motif", "sequence", "seq", "ostinato", "fill", "fills", "stem", "stems",
            "music", "song", "track", "backing", "accomp", "piano", "keys", "rhodes", "guitar",
            "gtr", "strings", "brass", "vocal", "vox", "acapella", "chop", "chops", "drum",
            "drums", "perc", "percussion", "shaker", "conga", "bongo", "hat", "hats", "ride",
            "bass", "bassline", "synth", "lead", "pad", "pads", "pluck", "plucks", "organ",
            "flute", "house", "techno", "tech", "dnb", "jungle", "trap", "hiphop", "boom", "bap",
            "lofi", "garage", "ukg", "dubstep", "trance", "disco", "funk", "soul", "jazz", "rock",
            "pop", "afro", "latin", "reggae", "dub", "ambient", "cinematic", "edm", "electro", "synthwave"
        ], .loopContext)
        add([
            "oneshot", "one-shot", "shot", "shots", "hit", "hits", "stab", "stabs",
            "kick", "kicks", "kck", "bd", "snare", "snares", "snr", "sd",
            "clap", "claps", "clp", "rim", "rimshot", "sidestick",
            "hihat", "hi-hat", "hh", "ch", "oh", "cymbal", "crash", "splash", "china",
            "tom", "toms", "cowbell", "clave", "woodblock", "triangle", "snap", "click", "pop", "blip",
            "riser", "sweep", "downlifter", "uplifter", "impact", "subdrop", "drop", "whoosh", "fx", "sfx", "foley", "noise"
        ], .oneShot)
        add([
            "808", "909", "kick", "kck", "bd", "sub", "bass", "reese", "donk", "tom", "toms",
            "synth", "lead", "pluck", "stab", "bell", "bells", "mallet", "marimba", "kalimba",
            "piano", "keys", "rhodes", "ep", "organ", "pad", "string", "strings", "brass", "horn",
            "guitar", "gtr", "harp", "flute", "vocal", "vox", "choir", "note", "tone", "sine", "saw",
            "square", "acid", "303", "fm", "chord", "chords", "oneshot", "shot", "hit", "sample"
        ], .pitchedRootContext)
        add(["hh", "hihat", "hat", "hats"], .openClosedHat)
        add([
            "part", "pt", "sec", "section", "var", "variant", "variation", "alt", "take", "tk",
            "ver", "version", "mix", "kit", "side", "group", "grp", "bank", "bus", "ch", "channel",
            "track", "trk", "mic", "type", "mode", "style", "class", "grade", "rev", "la", "db",
            "eq", "comp", "room", "hall", "plate", "stage", "out", "in", "slot",
            "deck", "layer", "set", "pack", "vol", "series", "mk", "model", "cat", "hh", "oh"
        ], .nonNotePrefix)
        add(["bass", "synth", "lead", "pluck", "bell", "radio", "kit", "drums", "drum", "pack", "loop"], .acronymFollower)
        add(["side", "part", "section", "mix", "take", "version"], .sectionFollower)
        return map
    }()

    private static let hardwareModelNumbers: Set<Int> = [
        101, 106, 202, 303, 404, 505, 606, 626, 707, 727, 808, 909, 1000, 1080, 1176, 1200, 2000, 3000, 8000
    ]

    // MARK: - Pure Swift Path/Stem Slicing

    @inline(__always)
    private static func extractStem(_ fileName: String) -> String {
        var base = fileName[...]
        while base.count > 1 && base.last == "/" { base = base.dropLast() }
        if let slash = base.lastIndex(of: "/") {
            base = base[base.index(after: slash)...]
        }
        let stemSlice = base.lastIndex(of: ".").flatMap { $0 != base.startIndex ? base[..<$0] : nil } ?? base
        return String(stemSlice)
    }

    @inline(__always)
    private static func fastLowercase(_ slice: Substring) -> String {
        let utf8 = slice.utf8
        var needsChange = false
        for b in utf8 {
            if b >= 0x80 { return slice.lowercased() }
            if b >= 65 && b <= 90 { needsChange = true }
        }
        if !needsChange { return String(slice) }
        return String(unsafeUninitializedCapacity: utf8.count) { out in
            var i = 0
            for b in utf8 {
                out[i] = (b >= 65 && b <= 90) ? (b | 32) : b
                i += 1
            }
            return i
        }
    }

    // MARK: - Public Entry Point

    public static func parse(fileName: String, duration: TimeInterval? = nil) -> FilenameMetadataResult {
        let stem = extractStem(fileName)
        guard !stem.isEmpty else { return .empty }

        let tokens = tokenize(stem)
        guard !tokens.isEmpty else { return .empty }

        var allFlags: TokenFlags = []
        var hasExplicitLoopSuffix = false
        var hasOne = false
        var hasShot = false
        for t in tokens {
            allFlags.formUnion(t.flags)
            if !hasExplicitLoopSuffix && !t.flags.contains(.explicitLoop)
                && (t.lower.hasSuffix("loop") || t.lower.hasSuffix("loops")) {
                hasExplicitLoopSuffix = true
            }
            if t.lower == "one" { hasOne = true }
            else if t.lower == "shot" { hasShot = true }
        }
        let hasExplicitLoopWord = allFlags.contains(.explicitLoop) || hasExplicitLoopSuffix
        let hasOneShotWord = allFlags.contains(.oneShot) || (hasOne && hasShot)
        let isLikelyLoop = hasExplicitLoopWord || (!hasOneShotWord && allFlags.contains(.loopContext))
        let isLikelyOneShot = hasOneShotWord && !hasExplicitLoopWord

        let (musicalKey, keyConf, keyMask) = extractMusicalKey(tokens: tokens)
        let (rootNote, rootConf, rootIsCand, rootMask) = extractRootNote(
            tokens: tokens,
            allFlags: allFlags,
            usedMask: keyMask,
            hasMusicalKey: musicalKey != nil,
            isLikelyOneShot: isLikelyOneShot,
            duration: duration
        )

        var usedForPitch = keyMask
        usedForPitch.formUnion(rootMask)

        let (bpm, bpmConf, bpmExplicit) = extractBPM(
            tokens: tokens,
            usedMask: usedForPitch,
            hasMusicalKey: musicalKey != nil,
            isLikelyLoop: isLikelyLoop,
            isLikelyOneShot: isLikelyOneShot,
            duration: duration
        )

        return FilenameMetadataResult(
            bpm: bpm, bpmConfidence: bpmConf, bpmIsExplicit: bpmExplicit,
            musicalKey: musicalKey, keyConfidence: keyConf,
            rootNote: rootNote, rootNoteConfidence: rootConf, rootNoteIsCandidate: rootIsCand,
            isLikelyOneShotName: isLikelyOneShot, isLikelyLoopName: isLikelyLoop
        )
    }

    // MARK: - Tokenization

    private static func tokenize(_ stem: String) -> [Token] {
        var tokens: [Token] = []
        tokens.reserveCapacity(8)
        var idx = stem.startIndex
        var bracketDepth = 0
        var lastSep: Character? = nil

        @inline(__always)
        func isSep(_ c: Character, at pos: String.Index) -> Bool {
            guard let a = c.asciiValue else { return false }
            switch a {
            case UInt8(ascii: "_"), UInt8(ascii: "-"), UInt8(ascii: " "),
                 UInt8(ascii: "("), UInt8(ascii: ")"), UInt8(ascii: "["), UInt8(ascii: "]"),
                 UInt8(ascii: "{"), UInt8(ascii: "}"), UInt8(ascii: ","), UInt8(ascii: "+"),
                 UInt8(ascii: "/"), UInt8(ascii: "|"), UInt8(ascii: "~"):
                return true
            case UInt8(ascii: "."):
                let prevDigit = pos > stem.startIndex && (stem[stem.index(before: pos)].asciiValue.map { $0 >= 48 && $0 <= 57 } ?? false)
                let nextIdx = stem.index(after: pos)
                let nextDigit = nextIdx < stem.endIndex && (stem[nextIdx].asciiValue.map { $0 >= 48 && $0 <= 57 } ?? false)
                return !(prevDigit && nextDigit)
            default:
                return false
            }
        }

        while idx < stem.endIndex {
            let c = stem[idx]
            if isSep(c, at: idx) {
                if c == "(" || c == "[" || c == "{" { bracketDepth += 1 }
                else if c == ")" || c == "]" || c == "}" { bracketDepth = max(0, bracketDepth - 1) }
                lastSep = c
                idx = stem.index(after: idx)
                continue
            }
            let start = idx
            let inBr = bracketDepth > 0
            while idx < stem.endIndex && !isSep(stem[idx], at: idx) {
                idx = stem.index(after: idx)
            }
            let slice = stem[start..<idx]
            let lower = fastLowercase(slice)
            tokens.append(Token(
                raw: slice,
                lower: lower,
                flags: lexicon[lower] ?? [],
                prevSeparator: lastSep,
                inBrackets: inBr
            ))
        }
        return tokens
    }

    // MARK: - Musical Key Extraction

    private static func extractMusicalKey(tokens: [Token]) -> (MusicalKey?, Double, IndexMask) {
        for i in 0..<tokens.count {
            let t = tokens[i]
            if t.lower == "key", i + 1 < tokens.count {
                if i + 2 < tokens.count, let mode = parseExplicitModeWord(tokens[i + 2].lower),
                   let pc = parsePitchClass(tokens[i + 1].raw) {
                    var m = IndexMask(); m.insert(i); m.insert(i + 1); m.insert(i + 2)
                    return (MusicalKey(tonic: pc, mode: mode), 0.96, m)
                }
                if let k = parseSingleTokenExplicitKey(tokens[i + 1], index: i + 1, tokens: tokens, forcedKeyContext: true) {
                    var m = IndexMask(); m.insert(i); m.insert(i + 1)
                    return (k, 0.96, m)
                }
                if let pc = parsePitchClass(tokens[i + 1].raw) {
                    var m = IndexMask(); m.insert(i); m.insert(i + 1)
                    return (MusicalKey(tonic: pc, mode: .major), 0.90, m)
                }
            }
            if i + 1 < tokens.count, let mode = parseExplicitModeWord(tokens[i + 1].lower),
               let pc = parsePitchClass(t.raw) {
                if t.raw.count == 1 && i > 0 && tokens[i - 1].flags.contains(.nonNotePrefix) { continue }
                var m = IndexMask(); m.insert(i); m.insert(i + 1)
                return (MusicalKey(tonic: pc, mode: mode), 0.96, m)
            }
        }

        for i in stride(from: tokens.count - 1, through: 0, by: -1) {
            if let key = parseSingleTokenExplicitKey(tokens[i], index: i, tokens: tokens, forcedKeyContext: false) {
                var m = IndexMask(); m.insert(i)
                return (key, 0.95, m)
            }
        }
        return (nil, 0, IndexMask())
    }

    private static func parseExplicitModeWord(_ lower: String) -> MusicalMode? {
        switch lower {
        case "min", "minor", "moll": return .minor
        case "maj", "major", "dur": return .major
        default: return nil
        }
    }

    private static func parseSingleTokenExplicitKey(
        _ token: Token,
        index: Int,
        tokens: [Token],
        forcedKeyContext: Bool
    ) -> MusicalKey? {
        guard let firstByte = token.raw.utf8.first,
              NoteSpelling.basePitchClass(ascii: firstByte) != nil else { return nil }
        let rawCount = token.raw.count
        guard rawCount >= 2 && rawCount <= 12 else { return nil }

        if !forcedKeyContext && rawCount == 2 && token.raw.utf8.allSatisfy({ $0 < 65 || $0 > 90 }) {
            if index == 0 && tokens.count > 1 { return nil }
            if index + 1 < tokens.count && tokens[index + 1].flags.contains(.acronymFollower) { return nil }
        }

        let isAllCaps = rawCount > 2 && token.raw.utf8.allSatisfy { $0 < 97 || $0 > 122 }
        guard let (pc, accidental, rest) = NoteSpelling.parsePrefix(
            token.raw,
            allowWordAccidental: true,
            allowSeparatorBeforeAccidental: false,
            allowUppercaseFlat: isAllCaps
        ), !rest.isEmpty else { return nil }

        switch fastLowercase(rest) {
        case "min", "minor":
            return MusicalKey(tonic: pc, mode: .minor)
        case "maj", "major":
            return MusicalKey(tonic: pc, mode: .major)
        case "m":
            // Rejects 2-char uppercase studio acronyms ("FM", "AM", "GM", etc.) unless accidental or forced key context.
            if rest == "m" || accidental != 0 || forcedKeyContext {
                return MusicalKey(tonic: pc, mode: .minor)
            }
            return nil
        default:
            return nil
        }
    }

    // MARK: - Root Note Extraction (Strictly Distinct from MusicalKey!)

    private static func extractRootNote(
        tokens: [Token],
        allFlags: TokenFlags,
        usedMask: IndexMask,
        hasMusicalKey: Bool,
        isLikelyOneShot: Bool,
        duration: TimeInterval?
    ) -> (RootNote?, Double, Bool, IndexMask) {
        for i in stride(from: tokens.count - 1, through: 0, by: -1) {
            if usedMask.contains(i) { continue }
            if i > 0 && tokens[i - 1].flags.contains(.nonNotePrefix) { continue }
            if let rn = parseOctaveRootNote(tokens[i].raw) {
                if i + 1 < tokens.count && tokens[i + 1].flags.contains(.nonBPMSuffix) { continue }
                var m = IndexMask(); m.insert(i)
                return (rn, 0.92, false, m)
            }
        }

        guard !hasMusicalKey else { return (nil, 0, false, IndexMask()) }

        let hasPitchedContext = allFlags.contains(.pitchedRootContext)
        let hasOpenClosedHat = allFlags.contains(.openClosedHat)
        let isShortAudio = duration.map { $0 < 2.0 } ?? false

        for i in stride(from: tokens.count - 1, through: 0, by: -1) {
            if usedMask.contains(i) { continue }
            let t = tokens[i]
            guard let firstByte = t.raw.utf8.first, let basePC = NoteSpelling.basePitchClass(ascii: firstByte) else { continue }
            let len = t.raw.count
            guard len == 1 || len == 2 else { continue }

            if i == 0 && len == 1 { continue }
            if i > 0 && tokens[i - 1].flags.contains(.nonNotePrefix) { continue }
            if hasOpenClosedHat && len == 1 && (t.lower == "c" || t.lower == "o") { continue }
            if i + 1 < tokens.count && tokens[i + 1].flags.contains(.sectionFollower) { continue }

            if len == 2 {
                guard let (pc, acc, rest) = NoteSpelling.parsePrefix(t.raw, allowSeparatorBeforeAccidental: false),
                      acc != 0, rest.isEmpty else { continue }
                if (firstByte == UInt8(ascii: "d") || firstByte == UInt8(ascii: "D")) && acc == -1 {
                    if t.raw == "db" || t.raw == "dB" { continue }
                }
                if acc == -1 && firstByte >= 97 && firstByte <= 122 && !hasPitchedContext { continue }
                let conf = (isLikelyOneShot || hasPitchedContext || isShortAudio) ? 0.80 : 0.72
                var m = IndexMask(); m.insert(i)
                return (RootNote(pitchClass: pc, octave: nil, midiNote: nil), conf, true, m)
            }

            if firstByte >= 65 && firstByte <= 90 && hasPitchedContext {
                let isTrailing = (i == tokens.count - 1)
                let isBeforeIndex = (i == tokens.count - 2) && isNumericIndexToken(tokens[i + 1].raw)
                let prevIsNumeric = i > 0 && tokens[i - 1].raw.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
                if isTrailing || t.inBrackets || isBeforeIndex || prevIsNumeric {
                    let conf = (isTrailing || t.inBrackets) ? 0.74 : 0.66
                    var m = IndexMask(); m.insert(i)
                    return (RootNote(pitchClass: basePC, octave: nil, midiNote: nil), conf, true, m)
                }
            }
        }
        return (nil, 0, false, IndexMask())
    }

    private static func parseOctaveRootNote(_ raw: Substring) -> RootNote? {
        guard let firstByte = raw.utf8.first else { return nil }
        let len = raw.count
        guard len == 2 || len == 3 else { return nil }
        guard let (pc, acc, rest) = NoteSpelling.parsePrefix(raw, allowSeparatorBeforeAccidental: false) else { return nil }
        if acc == 0 {
            guard len == 2, firstByte >= 65 && firstByte <= 90 else { return nil }
        } else {
            guard len == 3 else { return nil }
        }
        guard rest.count == 1, let octByte = rest.utf8.first, octByte >= UInt8(ascii: "0"), octByte <= UInt8(ascii: "7") else {
            return nil
        }
        let oct = Int(octByte - UInt8(ascii: "0"))
        let midi = (oct + 1) * 12 + pc
        guard (12...108).contains(midi) else { return nil }
        return RootNote(pitchClass: pc, octave: oct, midiNote: midi)
    }

    private static func parsePitchClass(_ raw: Substring) -> Int? {
        guard let (pc, _, rest) = NoteSpelling.parsePrefix(raw, allowWordAccidental: true, allowUppercaseFlat: false),
              rest.isEmpty else { return nil }
        return pc
    }

    @inline(__always)
    private static func isNumericIndexToken(_ raw: Substring) -> Bool {
        let n = raw.utf8.count
        return n > 0 && n <= 3 && raw.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    // MARK: - BPM Extraction

    private static func extractBPM(
        tokens: [Token],
        usedMask: IndexMask,
        hasMusicalKey: Bool,
        isLikelyLoop: Bool,
        isLikelyOneShot: Bool,
        duration: TimeInterval?
    ) -> (Double?, Double, Bool) {
        for i in 0..<tokens.count {
            if usedMask.contains(i) { continue }
            let t = tokens[i]
            let lower = t.lower
            if lower.hasSuffix("bpm") && lower.count > 3,
               let val = parseStrictBPMNumber(lower.dropLast(3), minBPM: 40, maxBPM: 260) {
                return (val, 0.96, true)
            }
            if lower.hasPrefix("bpm") && lower.count > 3,
               let val = parseStrictBPMNumber(lower.dropFirst(3), minBPM: 40, maxBPM: 260) {
                return (val, 0.96, true)
            }
            if lower == "bpm" {
                if i > 0, !usedMask.contains(i - 1),
                   let val = parseStrictBPMNumber(tokens[i - 1].raw, minBPM: 40, maxBPM: 260) {
                    return (val, 0.96, true)
                }
                if i + 1 < tokens.count, !usedMask.contains(i + 1),
                   let val = parseStrictBPMNumber(tokens[i + 1].raw, minBPM: 40, maxBPM: 260) {
                    return (val, 0.96, true)
                }
            }
        }

        if let dur = duration, dur < 0.85 { return (nil, 0, false) }
        let hasLongNonOneShotDuration = (duration ?? 0) >= 1.5 && !isLikelyOneShot
        guard isLikelyLoop || hasMusicalKey || hasLongNonOneShotDuration else { return (nil, 0, false) }

        var bestCandidate: (bpm: Double, score: Double)? = nil

        for i in 0..<tokens.count {
            if usedMask.contains(i) { continue }
            let t = tokens[i]
            guard let val = parseStrictBPMNumber(t.raw, minBPM: 60, maxBPM: 205) else { continue }

            if i > 0 {
                let prevFlags = tokens[i - 1].flags
                if !prevFlags.isDisjoint(with: [.hardwarePrefix, .nonBPMPrefix]) { continue }
                if prevFlags.contains(.oneShot) && !isLikelyLoop && !hasMusicalKey { continue }
            }

            let intVal = Int(val.rounded())
            if abs(val - Double(intVal)) < 0.001 && hardwareModelNumbers.contains(intVal),
               t.prevSeparator == "-", i > 0, tokens[i - 1].raw.count <= 5 {
                continue
            }

            if i + 1 < tokens.count && tokens[i + 1].flags.contains(.nonBPMSuffix) { continue }
            if i == tokens.count - 1 && !isLikelyLoop && !hasMusicalKey && (duration ?? 0) < 1.8 { continue }

            var score = 0.72
            if isLikelyLoop { score += 0.10 }
            if hasMusicalKey { score += 0.08 }
            if i + 1 < tokens.count && usedMask.contains(i + 1) { score += 0.08 }
            if i == 0 && (isLikelyLoop || hasMusicalKey) { score += 0.06 }
            if (70.0...180.0).contains(val) { score += 0.03 }
            if abs(val * 2.0 - (val * 2.0).rounded()) < 0.001 { score += 0.02 }
            if let dur = duration, hasStandardPhraseLength(duration: dur, bpm: val) { score += 0.08 }

            let clampedConf = min(0.92, score)
            if bestCandidate == nil || clampedConf > bestCandidate!.score {
                bestCandidate = (val, clampedConf)
            }
        }

        return bestCandidate.map { ($0.bpm, $0.score, false) } ?? (nil, 0, false)
    }

    static func hasStandardPhraseLength(duration: TimeInterval, bpm: Double) -> Bool {
        guard (1...30).contains(duration) else { return false }
        let beats = duration * bpm / 60
        return abs(beats - 4) / 4 < 0.015
            || abs(beats - 8) / 8 < 0.015
            || abs(beats - 16) / 16 < 0.015
            || abs(beats - 32) / 32 < 0.015
    }

    private static func parseStrictBPMNumber(_ raw: Substring, minBPM: Double, maxBPM: Double) -> Double? {
        let utf8 = raw.utf8
        let len = utf8.count
        guard len > 0 && len <= 6, let first = utf8.first, first >= UInt8(ascii: "1"), first <= UInt8(ascii: "9") else {
            return nil
        }
        var dotCount = 0
        var lastByte: UInt8 = first
        for b in utf8 {
            lastByte = b
            if b == UInt8(ascii: ".") {
                dotCount += 1
                if dotCount > 1 { return nil }
            } else if b < UInt8(ascii: "0") || b > UInt8(ascii: "9") {
                return nil
            }
        }
        guard lastByte != UInt8(ascii: "."), let v = Double(raw), v.isFinite, v >= minBPM && v <= maxBPM else {
            return nil
        }
        return (v * 10.0).rounded() / 10.0
    }
}
