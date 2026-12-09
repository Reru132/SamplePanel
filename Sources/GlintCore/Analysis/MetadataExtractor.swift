import AVFAudio
import AudioToolbox
import Darwin
import Foundation

/// Header and embedded metadata only. AudioToolbox owns container layout, codec and timing;
/// supplement its dictionary with bounded format-specific studio tags (and FLAC Vorbis comments).
public enum MetadataExtractor {
    private static let infoTrimChars = CharacterSet.controlCharacters.union(.whitespacesAndNewlines)

    /// Extracts technical and embedded/MIDI metadata for any music production file without running heavy ML models.
    public static func extractFastMetadata(for entry: FileEntry) -> FileMetadataRecord {
        var record = FileMetadataRecord(
            path: entry.path,
            fileSize: entry.fileSize,
            mtime: entry.modificationTime,
            metadataVersion: FileMetadataRecord.currentMetadataVersion,
            formatLabel: entry.fileExtension.isEmpty ? entry.category.displayName : entry.fileExtension.uppercased(),
            musicalAnalysisStatus: .notApplicable,
            musicalAnalysisVersion: 0,
            updatedAt: Date().timeIntervalSince1970
        )

        guard !entry.isDirectory else { return record }
        if entry.isPreviewableMIDI {
            extractMIDI(entry: entry, into: &record)
        } else if entry.isPreviewableAudio {
            extractAudio(entry: entry, into: &record)
        }
        return record
    }

    // MARK: - MIDI Extraction

    private static func extractMIDI(entry: FileEntry, into record: inout FileMetadataRecord) {
        record.formatLabel = "MIDI"
        record.musicalAnalysisStatus = .notApplicable
        record.metadataVersion = FileMetadataRecord.currentMIDIMetadataVersion
        if let meta = try? MIDIFileParser.parseMetadata(url: entry.url) {
            if meta.noteCount > 0 && meta.duration > 0 { record.midiPreviewBPM = meta.bpm }
            record.duration = meta.duration
            record.trackCount = meta.trackCount
            record.noteCount = meta.noteCount
            record.timeSignature = meta.timeSignature
            if meta.hasExplicitTempo && meta.bpm > 0 {
                record.bpm = (meta.bpm * 10.0).rounded() / 10.0
                record.bpmSource = .midi
                record.bpmConfidence = 1.0
            }
            if let key = meta.keySignature {
                record.musicalKey = key
                record.keySource = .midi
                record.keyConfidence = 1.0
            }
        }
        applyFilenameMetadata(fileName: entry.name, into: &record)
    }

    // MARK: - Audio Technical + Embedded Tags Extraction

    private static func extractAudio(entry: FileEntry, into record: inout FileMetadataRecord) {
        let ext = entry.fileExtension
        // Preserve filename inference for other (including temporarily offline) formats.
        switch ext {
        case "wav", "rf64", "aif", "aiff", "flac":
            if access(entry.path, F_OK) != 0 { return }
        default: break
        }

        if ext != "flac" || !parseFLACDirect(path: entry.path, into: &record) {
            let url = entry.url
            var audioFileID: AudioFileID?
            if AudioFileOpenURL(url as CFURL, .readPermission, 0, &audioFileID) == noErr, let fileID = audioFileID {
                defer { AudioFileClose(fileID) }
                var asbd = AudioStreamBasicDescription()
                var propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                if AudioFileGetProperty(fileID, kAudioFilePropertyDataFormat, &propSize, &asbd) == noErr {
                    if record.sampleRate == nil && asbd.mSampleRate > 0 { record.sampleRate = asbd.mSampleRate }
                    if record.channels == nil && asbd.mChannelsPerFrame > 0 { record.channels = Int(asbd.mChannelsPerFrame) }
                    if record.bitDepth == nil && asbd.mBitsPerChannel > 0 { record.bitDepth = Int(asbd.mBitsPerChannel) }
                }
                var estDur: Double = 0
                var durSize = UInt32(MemoryLayout<Double>.size)
                if record.duration == nil,
                   AudioFileGetProperty(fileID, kAudioFilePropertyEstimatedDuration, &durSize, &estDur) == noErr,
                   estDur.isFinite && estDur > 0 {
                    record.duration = estDur
                }
                var bitRate: UInt32 = 0
                var brSize = UInt32(MemoryLayout<UInt32>.size)
                if record.bitRate == nil,
                   AudioFileGetProperty(fileID, kAudioFilePropertyBitRate, &brSize, &bitRate) == noErr, bitRate > 0 {
                    record.bitRate = Int(bitRate)
                }
                switch ext {
                case "wav", "rf64": readWAVStudioTags(fileID, into: &record)
                case "aif", "aiff", "aifc": readAIFFStudioTags(fileID, into: &record)
                default: break
                }
                var dictPtr: Unmanaged<CFDictionary>?
                var dictSize = UInt32(MemoryLayout<Unmanaged<CFDictionary>?>.size)
                if AudioFileGetProperty(fileID, kAudioFilePropertyInfoDictionary, &dictSize, &dictPtr) == noErr,
                   let cfDict = dictPtr?.takeRetainedValue() as? [String: Any] {
                    applyInfoDictionary(cfDict, into: &record)
                }
            }

            if record.duration == nil || record.sampleRate == nil || record.channels == nil {
                if let avFile = try? AVAudioFile(forReading: url) {
                    let fmt = avFile.fileFormat
                    if record.sampleRate == nil && fmt.sampleRate > 0 { record.sampleRate = fmt.sampleRate }
                    if record.channels == nil && fmt.channelCount > 0 { record.channels = Int(fmt.channelCount) }
                    if record.bitDepth == nil, let bd = fmt.settings[AVLinearPCMBitDepthKey] as? Int, bd > 0 { record.bitDepth = bd }
                    if record.duration == nil && avFile.processingFormat.sampleRate > 0 && avFile.length > 0 {
                        record.duration = Double(avFile.length) / avFile.processingFormat.sampleRate
                    }
                }
            }

            if ext == "mp3" && (record.bpm == nil || record.musicalKey == nil) {
                parseLeadingID3v2(path: entry.path, into: &record)
            }
        }

        if record.bpmSource == .embedded && record.bpmConfidence == nil { record.bpmConfidence = 1.0 }
        if record.keySource == .embedded && record.keyConfidence == nil { record.keyConfidence = 1.0 }
        if record.rootNoteSource == .embedded && record.rootNoteConfidence == nil { record.rootNoteConfidence = 1.0 }
        applyFilenameMetadata(fileName: entry.name, into: &record)

        if entry.category == .impulseResponse {
            record.musicalAnalysisStatus = .notApplicable
        } else if record.duration == nil {
            record.musicalAnalysisStatus = .pending
        } else {
            let initial = AnalysisAuthority.initialMusicalAnalysisStatus(for: record)
            record.musicalAnalysisStatus = initial.status
            record.musicalAnalysisVersion = initial.version
        }
    }

    private static func applyFilenameMetadata(fileName: String, into record: inout FileMetadataRecord) {
        let fn = FilenameMetadataParser.parse(fileName: fileName, duration: record.duration)
        if let fnBPM = fn.bpm {
            if let existingBPM = record.bpm, record.bpmSource == .embedded || record.bpmSource == .midi {
                if abs(existingBPM - fnBPM) > 1.5 {
                    record.bpmConflictNote = "Filename indicates \(AnalysisAuthority.formatBPM(fnBPM)) BPM"
                }
            } else if record.bpm == nil {
                record.bpm = fnBPM; record.bpmSource = .filename; record.bpmConfidence = fn.bpmConfidence
            }
        }
        if let fnKey = fn.musicalKey, record.musicalKey == nil {
            record.musicalKey = fnKey; record.keySource = .filename; record.keyConfidence = fn.keyConfidence
        }
        if let fnRoot = fn.rootNote, record.rootNote == nil {
            record.rootNote = fnRoot; record.rootNoteSource = .filename; record.rootNoteConfidence = fn.rootNoteConfidence
        }
    }

    @inline(__always)
    private static func applyEmbeddedBPM(_ text: String, into record: inout FileMetadataRecord) {
        if record.bpm == nil, let bpm = parseValidBPM(text) {
            record.bpm = bpm; record.bpmSource = .embedded
        }
    }

    @inline(__always)
    private static func applyEmbeddedKey(_ text: String, into record: inout FileMetadataRecord) {
        if record.musicalKey == nil, let key = MusicalKey(parsing: text) {
            record.musicalKey = key; record.keySource = .embedded
        }
    }

    private static func applyInfoDictionary(_ dict: [String: Any], into record: inout FileMetadataRecord) {
        func stringVal(_ key: String) -> String? {
            if let s = dict[key] as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return (dict[key] as? NSNumber)?.stringValue
        }
        if record.title == nil, let v = stringVal(kAFInfoDictionary_Title) { record.title = v }
        if record.artist == nil, let v = stringVal(kAFInfoDictionary_Artist) { record.artist = v }
        if record.album == nil, let v = stringVal(kAFInfoDictionary_Album) { record.album = v }
        if record.genre == nil, let v = stringVal(kAFInfoDictionary_Genre) { record.genre = v }
        if record.comment == nil, let v = stringVal(kAFInfoDictionary_Comments) { record.comment = v }
        if record.timeSignature == nil, let v = stringVal(kAFInfoDictionary_TimeSignature) { record.timeSignature = v }
        if record.bitDepth == nil, let bdStr = stringVal(kAFInfoDictionary_SourceBitDepth), let bd = Int(bdStr), bd > 0 {
            record.bitDepth = bd
        }
        if let tempoStr = stringVal(kAFInfoDictionary_Tempo) { applyEmbeddedBPM(tempoStr, into: &record) }
        if let keyStr = stringVal(kAFInfoDictionary_KeySignature) { applyEmbeddedKey(keyStr, into: &record) }
    }

    // MARK: - Format-Specific AudioToolbox Studio Chunk Queries

    @inline(__always)
    private static func fourCC(_ s: StaticString) -> UInt32 {
        s.withUTF8Buffer { b in
            (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])
        }
    }

    private static func readUserDataChunks(_ file: AudioFileID, _ id: UInt32, limit: UInt32, _ visit: (ArraySlice<UInt8>) -> Void) {
        var count: UInt32 = 0
        guard AudioFileCountUserData(file, id, &count) == noErr, count > 0 else { return }
        for index in 0..<min(count, 64) {
            var size: UInt64 = 0
            guard AudioFileGetUserDataSize64(file, id, index, &size) == noErr, size > 0 else { continue }
            var n = UInt32(min(size, UInt64(limit)))
            var bytes = [UInt8](repeating: 0, count: Int(n))
            let err = bytes.withUnsafeMutableBytes { AudioFileGetUserDataAtOffset(file, id, index, 0, &n, $0.baseAddress!) }
            if err == noErr { visit(bytes.prefix(Int(n))) }
        }
    }

    private static func readWAVStudioTags(_ file: AudioFileID, into record: inout FileMetadataRecord) {
        readUserDataChunks(file, fourCC("acid"), limit: 24) { p in
            guard p.count >= 24 else { return }
            let flags = readUInt32LE(p, at: 0)
            if flags & 1 == 0, record.bpm == nil,
               let bpm = validateBPM(Double(Float(bitPattern: readUInt32LE(p, at: 20)))) {
                record.bpm = bpm; record.bpmSource = .embedded
            }
            if flags & 2 != 0, record.rootNote == nil, let root = RootNote(midiNote: Int(readUInt16LE(p, at: 4))) {
                record.rootNote = root; record.rootNoteSource = .embedded
            }
        }
        readUserDataChunks(file, fourCC("smpl"), limit: 20) { p in
            if p.count >= 20, record.rootNote == nil, let root = RootNote(midiNote: Int(readUInt32LE(p, at: 12))) {
                record.rootNote = root; record.rootNoteSource = .embedded
            }
        }
        readUserDataChunks(file, fourCC("LIST"), limit: 65_536) { p in
            if p.starts(with: "INFO".utf8) { parseRIFFInfoSubchunks(p.dropFirst(4), into: &record) }
        }
        readUserDataChunks(file, fourCC("id3 "), limit: 262_144) { parseID3v2Bytes($0, into: &record) }
        readUserDataChunks(file, fourCC("ID3 "), limit: 262_144) { parseID3v2Bytes($0, into: &record) }
    }

    private static func readAIFFStudioTags(_ file: AudioFileID, into record: inout FileMetadataRecord) {
        readUserDataChunks(file, fourCC("INST"), limit: 6) { p in
            if p.count >= 6, record.rootNote == nil, (p[0] != 60 || p[2] > 0 || p[3] < 127),
               let root = RootNote(midiNote: Int(p[0])) {
                record.rootNote = root; record.rootNoteSource = .embedded
            }
        }
        func readTextChunk(_ id: UInt32, _ assign: (String) -> Void) {
            readUserDataChunks(file, id, limit: 4096) { p in
                let text = String(decoding: p, as: UTF8.self).trimmingCharacters(in: infoTrimChars)
                if !text.isEmpty { assign(text) }
            }
        }
        if record.title == nil { readTextChunk(fourCC("NAME")) { if record.title == nil { record.title = $0 } } }
        if record.artist == nil { readTextChunk(fourCC("AUTH")) { if record.artist == nil { record.artist = $0 } } }
        if record.comment == nil { readTextChunk(fourCC("ANNO")) { if record.comment == nil { record.comment = $0 } } }
        readUserDataChunks(file, fourCC("ID3 "), limit: 262_144) { parseID3v2Bytes($0, into: &record) }
        readUserDataChunks(file, fourCC("id3 "), limit: 262_144) { parseID3v2Bytes($0, into: &record) }
    }

    private static func parseRIFFInfoSubchunks(_ bytes: ArraySlice<UInt8>, into record: inout FileMetadataRecord) {
        var pos = 0
        while pos + 8 <= bytes.count {
            let subID = readUInt32BE(bytes, at: pos)
            let subSize = Int(readUInt32LE(bytes, at: pos + 4))
            pos += 8
            guard subSize >= 0, pos + subSize <= bytes.count else { break }
            let start = bytes.startIndex + pos
            let text = String(decoding: bytes[start..<(start + subSize)], as: UTF8.self).trimmingCharacters(in: infoTrimChars)
            pos += subSize + (subSize & 1)
            guard !text.isEmpty else { continue }

            switch subID {
            case fourCC("INAM"): if record.title == nil { record.title = text }
            case fourCC("IART"): if record.artist == nil { record.artist = text }
            case fourCC("IPRD"): if record.album == nil { record.album = text }
            case fourCC("IGNR"): if record.genre == nil { record.genre = text }
            case fourCC("ICMT"): if record.comment == nil { record.comment = text }
            case fourCC("IBPM"), fourCC("TBPM"): applyEmbeddedBPM(text, into: &record)
            case fourCC("IKEY"), fourCC("TKEY"): applyEmbeddedKey(text, into: &record)
            default: break
            }
        }
    }

    // MARK: - Bounded Sequential Reader for FLAC & Leading MP3 ID3v2

    private struct BoundedPrefixReader {
        let fd: Int32
        let fileSize: UInt64
        let head: [UInt8]

        init?(path: String, initialRead: Int = 8192) {
            let fd = open(path, O_RDONLY)
            guard fd >= 0 else { return nil }
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_size > 0 else { close(fd); return nil }
            let size = UInt64(st.st_size)
            let want = min(initialRead, Int(min(UInt64(Int.max), size)))
            var buf = [UInt8](repeating: 0, count: want)
            let got = buf.withUnsafeMutableBytes { pread(fd, $0.baseAddress, want, 0) }
            guard got > 0 else { close(fd); return nil }
            if got < want { buf.removeLast(want - got) }
            self.fd = fd
            self.fileSize = size
            self.head = buf
        }

        func closeFile() { close(fd) }

        func read(at offset: UInt64, count: Int) -> ArraySlice<UInt8>? {
            guard count > 0, offset < fileSize else { return nil }
            let avail = Int(min(UInt64(count), fileSize - offset))
            if offset + UInt64(avail) <= UInt64(head.count) {
                let start = Int(offset)
                return head[start..<(start + avail)]
            }
            var buf = [UInt8](repeating: 0, count: avail)
            let got = buf.withUnsafeMutableBytes { pread(fd, $0.baseAddress, avail, off_t(offset)) }
            return got > 0 ? buf[0..<got] : nil
        }
    }

    private static func parseFLACDirect(path: String, into record: inout FileMetadataRecord) -> Bool {
        guard let reader = BoundedPrefixReader(path: path) else { return false }
        defer { reader.closeFile() }

        guard let magic = reader.read(at: 0, count: 4), magic.count == 4,
              readUInt32BE(magic, at: 0) == fourCC("fLaC") else { return false }

        var offset: UInt64 = 4
        var isLast = false
        var blockCount = 0
        while !isLast && blockCount < 32 && offset + 4 <= reader.fileSize {
            blockCount += 1
            guard let bh = reader.read(at: offset, count: 4), bh.count == 4 else { break }
            let s = bh.startIndex
            isLast = (bh[s] & 0x80) != 0
            let blockType = bh[s] & 0x7F
            let blockLen = (Int(bh[s + 1]) << 16) | (Int(bh[s + 2]) << 8) | Int(bh[s + 3])
            offset += 4
            guard blockLen >= 0 && blockLen <= 1_048_576 && offset + UInt64(blockLen) <= reader.fileSize else { break }

            if blockType == 0 && blockLen >= 34, let p = reader.read(at: offset, count: 18), p.count >= 18 {
                let b = p.startIndex
                let sr = (Int(p[b + 10]) << 12) | (Int(p[b + 11]) << 4) | (Int(p[b + 12]) >> 4)
                let channels = ((Int(p[b + 12]) >> 1) & 0x07) + 1
                let bps = (((Int(p[b + 12]) & 0x01) << 4) | (Int(p[b + 13]) >> 4)) + 1
                let totalSamples = (UInt64(p[b + 13] & 0x0F) << 32)
                    | (UInt64(p[b + 14]) << 24) | (UInt64(p[b + 15]) << 16)
                    | (UInt64(p[b + 16]) << 8) | UInt64(p[b + 17])
                if sr > 0 {
                    record.sampleRate = Double(sr)
                    record.channels = channels
                    record.bitDepth = bps
                    if totalSamples > 0 {
                        let dur = Double(totalSamples) / Double(sr)
                        record.duration = dur
                        record.bitRate = Int(exactly: (Double(reader.fileSize) * 8 / dur).rounded())
                    }
                }
            } else if blockType == 4 && blockLen >= 8, let p = reader.read(at: offset, count: blockLen) {
                parseVorbisComments(p, into: &record)
            }
            offset += UInt64(blockLen)
        }
        return isLast && record.sampleRate != nil && record.channels != nil && record.duration != nil
    }

    private static func parseVorbisComments(_ bytes: ArraySlice<UInt8>, into record: inout FileMetadataRecord) {
        var pos = 0
        guard pos + 4 <= bytes.count else { return }
        pos += 4 + Int(readUInt32LE(bytes, at: pos))
        guard pos + 4 <= bytes.count else { return }
        let count = Int(readUInt32LE(bytes, at: pos))
        pos += 4

        for _ in 0..<min(count, 256) {
            guard pos + 4 <= bytes.count else { break }
            let len = Int(readUInt32LE(bytes, at: pos))
            pos += 4
            guard len >= 0, pos + len <= bytes.count else { break }
            let s = bytes.startIndex + pos
            let entry = String(decoding: bytes[s..<(s + len)], as: UTF8.self)
            pos += len
            guard let eq = entry.firstIndex(of: "=") else { continue }
            let key = entry[..<eq].uppercased()
            let val = entry[entry.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !val.isEmpty else { continue }

            switch key {
            case "BPM", "TEMPO", "TBPM": applyEmbeddedBPM(val, into: &record)
            case "INITIALKEY", "KEY", "TKEY", "KEY_SIGNATURE": applyEmbeddedKey(val, into: &record)
            case "TITLE": if record.title == nil { record.title = val }
            case "ARTIST": if record.artist == nil { record.artist = val }
            case "ALBUM": if record.album == nil { record.album = val }
            case "GENRE": if record.genre == nil { record.genre = val }
            case "COMMENT", "DESCRIPTION": if record.comment == nil { record.comment = val }
            default: break
            }
        }
    }

    // MARK: - Lightweight ID3v2.3 / ID3v2.4 Reader

    private static func parseLeadingID3v2(path: String, into record: inout FileMetadataRecord) {
        guard let reader = BoundedPrefixReader(path: path, initialRead: 4096) else { return }
        defer { reader.closeFile() }
        guard let header = reader.read(at: 0, count: 10), header.count == 10 else { return }
        let s = header.startIndex
        guard header[s] == 0x49 && header[s + 1] == 0x44 && header[s + 2] == 0x33 else { return }
        let tagSize = readSyncSafe32(header, at: 6)
        guard tagSize > 0 && tagSize <= 524_288, let full = reader.read(at: 0, count: 10 + tagSize) else { return }
        parseID3v2Bytes(full, into: &record)
    }

    private static func parseID3v2Bytes(_ bytes: ArraySlice<UInt8>, into record: inout FileMetadataRecord) {
        guard bytes.count >= 10 else { return }
        let base = bytes.startIndex
        guard bytes[base] == 0x49 && bytes[base + 1] == 0x44 && bytes[base + 2] == 0x33 else { return }
        let majorVersion = bytes[base + 3]
        guard majorVersion == 3 || majorVersion == 4 else { return }
        let flags = bytes[base + 5]
        let limit = min(bytes.count, 10 + readSyncSafe32(bytes, at: 6))
        var pos = 10
        if (flags & 0x40) != 0, pos + 4 <= limit {
            let extSize = majorVersion == 4 ? readSyncSafe32(bytes, at: pos) : Int(readUInt32BE(bytes, at: pos))
            pos += (majorVersion == 4 ? extSize : extSize + 4)
        }

        while pos + 10 <= limit {
            let fID = readUInt32BE(bytes, at: pos)
            if fID == 0 { break }
            let frameSize = majorVersion == 4 ? readSyncSafe32(bytes, at: pos + 4) : Int(readUInt32BE(bytes, at: pos + 4))
            pos += 10
            guard frameSize > 0, pos + frameSize <= limit else { break }
            let payload = bytes[(base + pos)..<(base + pos + frameSize)]
            pos += frameSize

            guard (fID >> 24) == UInt32(UInt8(ascii: "T")), let text = decodeID3TextFrame(payload) else { continue }
            switch fID {
            case fourCC("TBPM"): applyEmbeddedBPM(text, into: &record)
            case fourCC("TKEY"): applyEmbeddedKey(text, into: &record)
            case fourCC("TIT2"): if record.title == nil { record.title = text }
            case fourCC("TPE1"): if record.artist == nil { record.artist = text }
            case fourCC("TALB"): if record.album == nil { record.album = text }
            case fourCC("TCON"): if record.genre == nil { record.genre = text }
            default: break
            }
        }
    }

    private static func decodeID3TextFrame(_ payload: ArraySlice<UInt8>) -> String? {
        guard payload.count >= 2 else { return nil }
        let encoding = payload[payload.startIndex]
        let content = payload.dropFirst()
        let enc: String.Encoding = switch encoding {
        case 0: .isoLatin1
        case 1: .utf16
        case 2: .utf16BigEndian
        default: .utf8
        }
        let cleaned = String(bytes: content, encoding: enc)?
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (cleaned?.isEmpty == false) ? cleaned : nil
    }

    // MARK: - Numeric Helpers

    private static func parseValidBPM(_ raw: String) -> Double? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "bpm", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Double(cleaned).flatMap(validateBPM)
    }

    private static func validateBPM(_ bpm: Double) -> Double? {
        guard bpm.isFinite, bpm >= 30.0 && bpm <= 300.0 else { return nil }
        return (bpm * 10.0).rounded() / 10.0
    }

    @inline(__always)
    private static func readUInt16LE(_ b: ArraySlice<UInt8>, at offset: Int) -> UInt16 {
        let i = b.startIndex + offset
        return UInt16(b[i]) | (UInt16(b[i + 1]) << 8)
    }

    @inline(__always)
    private static func readUInt32LE(_ b: ArraySlice<UInt8>, at offset: Int) -> UInt32 {
        let i = b.startIndex + offset
        return UInt32(b[i]) | (UInt32(b[i + 1]) << 8) | (UInt32(b[i + 2]) << 16) | (UInt32(b[i + 3]) << 24)
    }

    @inline(__always)
    private static func readUInt32BE(_ b: ArraySlice<UInt8>, at offset: Int) -> UInt32 {
        let i = b.startIndex + offset
        return (UInt32(b[i]) << 24) | (UInt32(b[i + 1]) << 16) | (UInt32(b[i + 2]) << 8) | UInt32(b[i + 3])
    }

    @inline(__always)
    private static func readSyncSafe32(_ b: ArraySlice<UInt8>, at offset: Int) -> Int {
        let i = b.startIndex + offset
        return (Int(b[i] & 0x7F) << 21) | (Int(b[i + 1] & 0x7F) << 14) | (Int(b[i + 2] & 0x7F) << 7) | Int(b[i + 3] & 0x7F)
    }
}
