import Darwin
import Foundation

/// Low-overhead POSIX/`getattrlistbulk(2)` filesystem scanner backing directory browsing,
/// library tree indexing, sidebar subdirectory enumeration, and unregistered folder search.
internal enum DirectoryScanner {
    struct RawEntry {
        let name: String
        let isDirectory: Bool
        let category: MusicFileCategory
        let fileSize: Int64
        let modificationTime: TimeInterval
    }

    // MARK: - Single-Directory Listing (`getattrlistbulk(2)` with `FileManager` Fallback)

    static func listDirectory(
        at folderPath: String,
        owningLibrary: LibraryFolder?,
        displayParentPath: String
    ) -> DirectoryListing {
        let standardized = LibraryFolder.canonicalRoot(folderPath)
        var rootStat = stat()
        guard stat(standardized, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            return DirectoryListing(folderPath: standardized, subdirectories: [], files: [],
                                    errorMessage: "Folder not found or disconnected")
        }

        let isIRDir = MusicFileCategory.isImpulseResponseDirectory(standardized)
        let prefix = standardized == "/" ? "/" : standardized + "/"
        var dirs: [FileEntry] = []
        var files: [FileEntry] = []
        dirs.reserveCapacity(32)
        files.reserveCapacity(128)

        do {
            try scanDirectoryEntries(at: standardized, followSymlinks: true, isIRDir: isIRDir) { item in
                if Task.isCancelled { return false }
                let entry = makeEntry(item, path: prefix + item.name, parent: standardized,
                                      displayParent: displayParentPath, library: owningLibrary)
                if item.isDirectory { dirs.append(entry) } else { files.append(entry) }
                return true
            }
        } catch {
            return DirectoryListing(folderPath: standardized, subdirectories: [], files: [],
                                    errorMessage: error.localizedDescription)
        }

        NaturalSortComparator.sortInPlace(&dirs, by: \.name)
        NaturalSortComparator.sortInPlace(&files, by: \.name)
        return DirectoryListing(folderPath: standardized, subdirectories: dirs, files: files)
    }

    // MARK: - Sidebar Subdirectory Enumeration (`opendir`/`readdir` + `UF_HIDDEN` Check)

    /// Fast `opendir`/`readdir` subdirectory enumeration skipping regular files without allocating Strings
    /// (verified faster than `getattrlistbulk` on leaf directories with thousands of WAV files).
    static func enumerateSubdirectories(
        at folderPath: String,
        stopAfterFirst: Bool,
        owningLibrary: LibraryFolder?,
        displayParentPath: String
    ) -> [FileEntry] {
        let standardized = LibraryFolder.canonicalRoot(folderPath)
        guard let dir = opendir(standardized) else { return [] }
        defer { closedir(dir) }

        let dirFD = dirfd(dir)
        let prefix = standardized == "/" ? "/" : standardized + "/"
        var dirs: [FileEntry] = []

        while let entry = readdir(dir) {
            let nameLen = Int(entry.pointee.d_namlen)
            guard nameLen > 0 else { continue }
            let dType = Int32(entry.pointee.d_type)
            if dType != DT_DIR && dType != DT_UNKNOWN && dType != DT_LNK { continue }

            var hasDot = false
            let isDotHidden: Bool = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                if raw[0] == 0x2E { return true }
                for i in 1..<nameLen where raw[i] == 0x2E { hasDot = true; break }
                return false
            }
            if isDotHidden { continue }

            var st = stat()
            let statOK = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: nameLen + 1) { fstatat(dirFD, $0, &st, 0) == 0 }
            }
            guard statOK, (st.st_mode & S_IFMT) == S_IFDIR, (st.st_flags & UInt32(UF_HIDDEN)) == 0 else { continue }

            let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: nameLen + 1) { String(cString: $0) }
            }
            let candidatePath = prefix + name
            if hasDot && isPackageDirectory(path: candidatePath) { continue }

            let mtime = stopAfterFirst ? 0 : (Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) * 1e-9)
            dirs.append(FileEntry(
                preStandardizedPath: candidatePath, name: name, parentPath: standardized,
                displayParentPath: displayParentPath, libraryID: owningLibrary?.id,
                libraryName: owningLibrary?.displayName, category: .other,
                fileSize: 0, modificationTime: mtime, isDirectory: true
            ))
            if stopAfterFirst { return dirs }
        }

        NaturalSortComparator.sortInPlace(&dirs, by: \.name)
        return dirs
    }

    // MARK: - Complete Recursive Tree Walk & Unregistered Folder Search

    static func scanCompleteTree(
        rootPath: String,
        library: LibraryFolder,
        excluding: [String],
        progress: ((Int) -> Void)?
    ) throws -> [FileEntry] {
        let standardizedRoot = LibraryFolder.normalizePath(rootPath)
        let rootIdentity = try directoryIdentity(library.path)
        if excluding.contains(where: { LibraryFolder.contains(standardizedRoot, under: $0) }) { return [] }
        let scopeIdentity = try directoryIdentity(standardizedRoot)

        var ancestor = standardizedRoot
        while ancestor != library.path {
            if try !isVisibleIndexableDirectory(ancestor) { return [] }
            guard LibraryFolder.contains(ancestor, under: library.path) else { throw CocoaError(.fileReadInvalidFileName) }
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }

        var entries: [FileEntry] = []
        entries.reserveCapacity(512)
        var stack = [standardizedRoot]

        while let currentDir = stack.popLast() {
            try Task.checkCancellation()
            if excluding.contains(where: { LibraryFolder.contains(currentDir, under: $0) }) { continue }
            let displayParent = LibraryManager.displayParentPath(forParent: currentDir, library: library)
            let isIRDir = MusicFileCategory.isImpulseResponseDirectory(currentDir)
            let prefix = currentDir == "/" ? "/" : currentDir + "/"
            var subdirs: [String] = []

            try scanDirectoryEntries(at: currentDir, followSymlinks: false, isIRDir: isIRDir) { item in
                try Task.checkCancellation()
                let path = prefix + item.name
                if item.isDirectory {
                    if !excluding.contains(where: { LibraryFolder.contains(path, under: $0) }) { subdirs.append(path) }
                } else {
                    entries.append(makeEntry(item, path: path, parent: currentDir, displayParent: displayParent, library: library))
                    progress?(entries.count)
                }
                return true
            }
            for sub in subdirs.reversed() { stack.append(sub) }
        }

        try Task.checkCancellation()
        guard try directoryIdentity(standardizedRoot) == scopeIdentity,
              try directoryIdentity(library.path) == rootIdentity else {
            throw CocoaError(.fileReadUnknown)
        }
        return entries
    }

    static func searchUnregisteredFolder(
        rootPath: String,
        query: SearchQuery,
        maxScannedFiles: Int = 100_000,
        onMatch: (FileEntry) -> Void
    ) {
        let standardizedRoot = LibraryFolder.normalizePath(rootPath)
        let rootName = (standardizedRoot as NSString).lastPathComponent
        var stack = [standardizedRoot]
        var scannedCount = 0

        while let currentDir = stack.popLast() {
            if Task.isCancelled || scannedCount >= maxScannedFiles { break }
            let displayParent: String
            if currentDir == standardizedRoot {
                displayParent = rootName
            } else if currentDir.hasPrefix(standardizedRoot + "/") {
                displayParent = "\(rootName)/\(String(currentDir.dropFirst(standardizedRoot.count + 1)))"
            } else {
                displayParent = (currentDir as NSString).abbreviatingWithTildeInPath
            }
            let isIRDir = MusicFileCategory.isImpulseResponseDirectory(currentDir)
            let prefix = currentDir == "/" ? "/" : currentDir + "/"
            var subdirs: [String] = []

            _ = try? scanDirectoryEntries(at: currentDir, followSymlinks: false, isIRDir: isIRDir) { item in
                if Task.isCancelled || scannedCount >= maxScannedFiles { return false }
                scannedCount += 1
                let path = prefix + item.name
                if item.isDirectory {
                    subdirs.append(path)
                } else {
                    let searchText = SearchQuery.makeSearchText(displayParentPath: displayParent, name: item.name)
                    if query.matches(searchTextLower: searchText) {
                        let candidate = makeEntry(item, path: path, parent: currentDir, displayParent: displayParent, library: nil)
                        if query.typeFilters.allSatisfy({ $0.matches(entry: candidate) }) { onMatch(candidate) }
                    }
                }
                return true
            }
            for sub in subdirs.reversed() { stack.append(sub) }
        }
    }

    // MARK: - Low-Level Helpers & Bulk Reader

    @inline(__always)
    private static func makeEntry(
        _ item: RawEntry, path: String, parent: String, displayParent: String, library: LibraryFolder?
    ) -> FileEntry {
        FileEntry(
            preStandardizedPath: path, name: item.name, parentPath: parent,
            displayParentPath: displayParent, libraryID: library?.id, libraryName: library?.displayName,
            category: item.isDirectory ? .other : item.category,
            fileSize: item.isDirectory ? 0 : item.fileSize,
            modificationTime: item.modificationTime, isDirectory: item.isDirectory
        )
    }

    static func directoryIdentity(_ path: String) throws -> (dev_t, ino_t) {
        let fd = open(path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return (info.st_dev, info.st_ino)
    }

    static func isVisibleIndexableDirectory(_ path: String) throws -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard (st.st_mode & S_IFMT) == S_IFDIR, (st.st_flags & UInt32(UF_HIDDEN)) == 0 else { return false }
        let name = (path as NSString).lastPathComponent
        return !name.hasPrefix(".") && !(name.contains(".") && isPackageDirectory(path: path))
    }

    @inline(__always)
    private static func isPackageDirectory(path: String) -> Bool {
        (try? URL(fileURLWithPath: path, isDirectory: true).resourceValues(forKeys: [.isPackageKey]).isPackage) == true
    }

    /// Classifies a UTF-8 filename's extension directly from raw bytes (zero `String` allocation for non-music files).
    @inline(__always)
    private static func classifyRawFilename(_ ptr: UnsafePointer<UInt8>, length: Int, isIRDir: Bool) -> MusicFileCategory? {
        var lastDot = -1
        for i in stride(from: length - 1, through: 1, by: -1) where ptr[i] == 0x2E { lastDot = i; break }
        guard lastDot > 0, lastDot + 1 < length else { return nil }
        let extLen = length - (lastDot + 1)
        guard extLen <= 12 else { return nil }
        let category: MusicFileCategory = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: extLen) { buf in
            for i in 0..<extLen {
                let b = ptr[lastDot + 1 + i]
                buf[i] = (b >= 65 && b <= 90) ? (b | 32) : b
            }
            return MusicFileCategory.classify(lowercasedExtension: String(decoding: buf, as: UTF8.self), isIRDirectory: isIRDir)
        }
        return category.isMusicProductionFile ? category : nil
    }

    /// Core `getattrlistbulk(2)` single-directory reader classifying music files once and falling back to
    /// `FileManager` on filesystems that return `ENOTSUP`/`EINVAL`/`ENOTTY`.
    private static func scanDirectoryEntries(
        at dirPath: String,
        followSymlinks: Bool,
        isIRDir: Bool,
        visit: (RawEntry) throws -> Bool
    ) throws {
        let fd = open(dirPath, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(fd) }

        var attrs = attrlist()
        attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrs.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_FLAGS)
        attrs.fileattr = attrgroup_t(ATTR_FILE_DATALENGTH)

        let bufSize = 64 * 1024
        let rawBuf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 8)
        defer { rawBuf.deallocate() }

        let prefix = dirPath == "/" ? "/" : dirPath + "/"
        var firstCall = true

        while true {
            let count = getattrlistbulk(fd, &attrs, rawBuf, bufSize, 0)
            if count == 0 { return }
            if count < 0 {
                let err = errno
                if firstCall && (err == ENOTSUP || err == EINVAL || err == ENOTTY) {
                    try scanDirectoryFallback(at: dirPath, followSymlinks: followSymlinks, isIRDir: isIRDir, visit: visit)
                    return
                }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
            }
            firstCall = false

            var cursor = rawBuf
            for _ in 0..<count {
                let recLen = Int(cursor.loadUnaligned(as: UInt32.self))
                let next = cursor.advanced(by: recLen)
                var p = cursor.advanced(by: 4)
                let returned = p.loadUnaligned(as: attribute_set_t.self)
                p = p.advanced(by: MemoryLayout<attribute_set_t>.size)

                var namePtr: UnsafePointer<UInt8>?
                var nameLen = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_NAME)) != 0 {
                    let ref = p.loadUnaligned(as: attrreference_t.self)
                    namePtr = UnsafePointer(p.advanced(by: Int(ref.attr_dataoffset)).assumingMemoryBound(to: UInt8.self))
                    nameLen = max(0, Int(ref.attr_length) - 1)
                    p = p.advanced(by: MemoryLayout<attrreference_t>.size)
                }
                var objType: fsobj_type_t = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0 {
                    objType = p.loadUnaligned(as: fsobj_type_t.self)
                    p = p.advanced(by: MemoryLayout<fsobj_type_t>.size)
                }
                var modTime: TimeInterval = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME)) != 0 {
                    let ts = p.loadUnaligned(as: timespec.self)
                    modTime = Double(ts.tv_sec) + Double(ts.tv_nsec) * 1e-9
                    p = p.advanced(by: MemoryLayout<timespec>.size)
                }
                var flags: UInt32 = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS)) != 0 {
                    flags = p.loadUnaligned(as: UInt32.self)
                    p = p.advanced(by: MemoryLayout<UInt32>.size)
                }
                var fileSize: Int64 = 0
                if (returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH)) != 0 {
                    fileSize = p.loadUnaligned(as: off_t.self)
                }
                cursor = next

                guard (flags & UInt32(UF_HIDDEN)) == 0, let np = namePtr, nameLen > 0, np[0] != 0x2E else { continue }

                if objType == VREG.rawValue {
                    guard let cat = classifyRawFilename(np, length: nameLen, isIRDir: isIRDir) else { continue }
                    let name = String(decoding: UnsafeBufferPointer(start: np, count: nameLen), as: UTF8.self)
                    if try !visit(RawEntry(name: name, isDirectory: false, category: cat, fileSize: fileSize, modificationTime: modTime)) { return }
                } else if objType == VDIR.rawValue {
                    var hasDot = false
                    for i in 1..<nameLen where np[i] == 0x2E { hasDot = true; break }
                    let name = String(decoding: UnsafeBufferPointer(start: np, count: nameLen), as: UTF8.self)
                    if hasDot && isPackageDirectory(path: prefix + name) { continue }
                    if try !visit(RawEntry(name: name, isDirectory: true, category: .other, fileSize: 0, modificationTime: modTime)) { return }
                } else if objType == VLNK.rawValue && followSymlinks {
                    let name = String(decoding: UnsafeBufferPointer(start: np, count: nameLen), as: UTF8.self)
                    var st = stat()
                    guard fstatat(fd, name, &st, 0) == 0, (st.st_flags & UInt32(UF_HIDDEN)) == 0 else { continue }
                    let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) * 1e-9
                    let mode = st.st_mode & S_IFMT
                    if mode == S_IFDIR {
                        if name.contains(".") && isPackageDirectory(path: prefix + name) { continue }
                        if try !visit(RawEntry(name: name, isDirectory: true, category: .other, fileSize: 0, modificationTime: mtime)) { return }
                    } else if mode == S_IFREG {
                        let cat = MusicFileCategory.classify(lowercasedExtension: FileEntry.extractLowercasedExtension(from: name), isIRDirectory: isIRDir)
                        guard cat.isMusicProductionFile else { continue }
                        if try !visit(RawEntry(name: name, isDirectory: false, category: cat, fileSize: st.st_size, modificationTime: mtime)) { return }
                    }
                }
            }
        }
    }

    private static func scanDirectoryFallback(
        at dirPath: String, followSymlinks: Bool, isIRDir: Bool, visit: (RawEntry) throws -> Bool
    ) throws {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let urls = try FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: dirPath, isDirectory: true), includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        )
        for url in urls {
            guard let vals = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if !followSymlinks && vals.isSymbolicLink == true { continue }
            let name = url.lastPathComponent
            let mtime = vals.contentModificationDate?.timeIntervalSince1970 ?? 0
            if vals.isDirectory == true {
                if vals.isPackage == true { continue }
                if try !visit(RawEntry(name: name, isDirectory: true, category: .other, fileSize: 0, modificationTime: mtime)) { return }
            } else if vals.isRegularFile == true {
                let cat = MusicFileCategory.classify(lowercasedExtension: FileEntry.extractLowercasedExtension(from: name), isIRDirectory: isIRDir)
                guard cat.isMusicProductionFile else { continue }
                if try !visit(RawEntry(name: name, isDirectory: false, category: cat, fileSize: Int64(vals.fileSize ?? 0), modificationTime: mtime)) { return }
            }
        }
    }
}
