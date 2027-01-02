import ContainerizationArchive
import ContainerizationEXT4
import Foundation
import SystemPackage

enum ArchiveUtilityError: Error {
    case invalidPath
    case archiveCreationFailed(String)
    case archiveReadFailed(String)
    case archiveWriteFailed(String)
    case entryReadFailed(String)
    case rejectedArchiveEntries([String])
}

struct ArchiveUtility {

    static func extract(tarPath: URL, to destination: URL) throws {
        let fileManager = FileManager.default

        guard fileManager.fileExists(atPath: tarPath.path) else {
            throw ArchiveUtilityError.invalidPath
        }

        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)

        let archiveReader: ArchiveReader
        do {
            archiveReader = try ArchiveReader(file: tarPath)
        } catch {
            throw ArchiveUtilityError.archiveCreationFailed(error.localizedDescription)
        }

        do {
            let rejectedPaths = try archiveReader.extractContents(to: destination)
            if !rejectedPaths.isEmpty {
                throw ArchiveUtilityError.rejectedArchiveEntries(rejectedPaths)
            }
        } catch {
            if let error = error as? ArchiveUtilityError {
                throw error
            }
            throw ArchiveUtilityError.archiveReadFailed(error.localizedDescription)
        }
    }

    /// Whether a directory with `mode` keeps its owner from listing, filling or entering it.
    static func isClosed(mode: UInt32) -> Bool {
        mode & 0o700 != 0o700
    }

    /// `extract` for files that are only read back, not for their directories' modes: one that
    /// would keep us from filling, reading or removing a directory is opened to us.
    static func extractForReading(tarPath: URL, to destination: URL) throws {
        func isClosedDirectory(_ entry: WriteEntry) -> Bool {
            entry.fileType == .directory && isClosed(mode: UInt32(entry.permissions))
        }
        guard try ArchiveReader(file: tarPath).makeStreamingIterator().contains(where: { isClosedDirectory($0.0) }) else {
            return try extract(tarPath: tarPath, to: destination)
        }

        // `extractContents` sets a directory's mode before it fills it: change the archive instead.
        let opened = destination.appendingPathExtension("tar")
        defer { try? FileManager.default.removeItem(at: opened) }
        let writer = try ArchiveWriter(format: .paxRestricted, filter: .none, file: opened)
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        let reader = try ArchiveReader(file: tarPath)
        for (entry, contents) in reader.makeStreamingIterator() {
            // Only what `extractContents` reads: the writer refuses names that are not UTF-8,
            // which `path` has repaired.
            let header = WriteEntry()
            header.path = entry.path
            header.fileType = entry.fileType
            header.permissions = isClosedDirectory(entry) ? entry.permissions | 0o700 : entry.permissions
            header.size = entry.size
            header.symlinkTarget = entry.symlinkTarget
            try copy(header, contents: contents, to: writer, buffer: &buffer)
        }
        try reader.throwIfStreamFailed()
        try writer.finishEncoding()
        try extract(tarPath: opened, to: destination)
    }

    /// Writes `entry`, read from another archive, and its `contents` to `writer`.
    static func copy(
        _ entry: WriteEntry, contents: ArchiveEntryReader, to writer: ArchiveWriter, buffer: inout [UInt8]
    ) throws {
        let transaction = writer.makeTransactionWriter()
        try transaction.writeHeader(entry: entry)
        while true {
            let read = buffer.withUnsafeMutableBufferPointer { contents.read($0.baseAddress!, maxLength: $0.count) }
            guard read > 0 else {
                if read < 0 { throw ArchiveUtilityError.entryReadFailed(entry.path ?? "") }
                break
            }
            try buffer.withUnsafeBytes { try transaction.writeChunk(data: UnsafeRawBufferPointer(rebasing: $0.prefix(read))) }
        }
        try transaction.finish()
    }

    /// The compression wrapped around an uploaded archive, read from its magic
    /// bytes.
    ///
    /// `PUT /containers/{id}/archive` accepts a tar compressed with gzip, bzip2,
    /// xz or zstd as well as a plain one: moby runs every upload through
    /// `DecompressStream`. A reader pinned to `filter: .none` yields no entries
    /// for a compressed body and reports no error, so the copy would succeed
    /// while writing nothing. testcontainers-go always uploads gzip.
    static func compressionFilter(of tarPath: URL) -> Filter {
        guard let handle = try? FileHandle(forReadingFrom: tarPath) else { return .none }
        defer { try? handle.close() }
        let magic = [UInt8]((try? handle.read(upToCount: 10)) ?? Data())
        // A plain tar starts with its first member's name, so a short prefix is
        // not enough: `BZh-notes.txt` is a valid first member. Match as much of
        // each signature as the format fixes.
        if magic.starts(with: [0x1f, 0x8b, 0x08]) { return .gzip }
        // "BZh", a block size of '1'...'9', then either the block header
        // magic or, for a stream that opens with an empty member, the
        // end-of-stream magic.
        if magic.count >= 10, magic.starts(with: [0x42, 0x5a, 0x68]), (0x31...0x39).contains(magic[3]),
            magic[4...9].elementsEqual([0x31, 0x41, 0x59, 0x26, 0x53, 0x59])
                || magic[4...9].elementsEqual([0x17, 0x72, 0x45, 0x38, 0x50, 0x90])
        {
            return .bzip2
        }
        if magic.starts(with: [0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00]) { return .xz }
        if magic.starts(with: [0x28, 0xb5, 0x2f, 0xfd]) { return .zstd }
        // A zstd stream may open with a skippable frame (pzstd writes one):
        // magic 0x184D2A50...0x184D2A5F, little-endian.
        if magic.count >= 4, magic[0] & 0xf0 == 0x50, magic[1] == 0x2a, magic[2] == 0x4d, magic[3] == 0x18 { return .zstd }
        return .none
    }

    static func create(tarPath: URL, from source: URL) throws {
        let fileManager = FileManager.default

        guard fileManager.fileExists(atPath: source.path) else {
            throw ArchiveUtilityError.invalidPath
        }

        let writer: ArchiveWriter
        do {
            writer = try ArchiveWriter(
                format: .paxRestricted,
                filter: .none,
                file: tarPath
            )
        } catch {
            throw ArchiveUtilityError.archiveCreationFailed(error.localizedDescription)
        }

        do {
            try writer.archiveDirectory(source)
            try writer.finishEncoding()
        } catch {
            throw ArchiveUtilityError.archiveWriteFailed(error.localizedDescription)
        }
    }

    /// The names in `path` once `.` and `..` are resolved, `..` at the root staying there, and
    /// whether one did. By bytes, as the file system sees it: a combining mark after a `/` makes
    /// it another `Character`. Not with `FilePath.lexicallyNormalized`, which traps on an empty path.
    static func resolvedNames(_ path: String) -> (names: [Substring], leavesRoot: Bool) {
        var names: [Substring] = []
        var leavesRoot = false
        for name in path.utf8.split(separator: UInt8(ascii: "/")).map({ Substring($0) }) where name != "." {
            if name != ".." {
                names.append(name)
            } else if names.popLast() == nil {
                leavesRoot = true
            }
        }
        return (names, leavesRoot)
    }

    /// A path in a container as moby cleans it: absolute, without `.` and `..`.
    static func cleaned(_ path: String) -> String {
        "/" + resolvedNames(path).names.joined(separator: "/")
    }

    /// `cleaned`, with a trailing `/` or `/.` kept, which the archive of a path depends on.
    /// Throws for a NUL, where `FilePath` would cut the path.
    static func cleanedForReading(_ path: String) throws -> String {
        guard !path.utf8.contains(0) else { throw ClientArchiveError.invalidPath(path: path) }
        let cleaned = cleaned(path)
        let slash = UInt8(ascii: "/")
        let directory = cleaned == "/" ? cleaned : cleaned + "/"
        // As in moby, `/a/./` names the contents of `/a` too.
        if path.utf8.split(separator: slash).last.map({ Substring($0) }) == "." { return directory + "." }
        return path.utf8.last == slash ? directory : cleaned
    }

    /// Whether `path`, from `cleanedForReading`, ends in `/` or `/.`: it then names a directory, if
    /// need be through a symlink, or nothing.
    static func namesDirectory(_ path: String) -> Bool {
        path.hasSuffix("/") || path.hasSuffix("/.")
    }

    /// Where an archive entry goes under `destinationPath`. Throws for one that leaves it; an
    /// absolute one can't, as in moby.
    static func destinationPath(for entryPath: String?, under destinationPath: String) throws -> String? {
        guard let entryPath else {
            return nil
        }
        let (names, leavesRoot) = resolvedNames(entryPath)
        guard !leavesRoot || entryPath.utf8.first == UInt8(ascii: "/") else {
            throw ClientArchiveError.invalidArchive(reason: "\(entryPath) is outside the destination")
        }
        return cleaned(destinationPath + "/" + names.joined(separator: "/"))
    }

    /// The file `relativePath` was extracted to in `directory`, made readable whatever its mode in
    /// the archive, which the caller applies to the copy. Refuses one that a symlink from
    /// the same archive now leads out of it.
    static func extractedFile(_ relativePath: String, in directory: URL) throws -> URL {
        guard let file = resolvedPath(directory.appendingPathComponent(relativePath).path), let root = resolvedPath(directory.path) else {
            throw ClientArchiveError.operationFailed(message: "archive entry missing after extraction: \(relativePath)")
        }
        guard file.utf8.starts(with: (root + "/").utf8) else {
            throw ClientArchiveError.invalidArchive(reason: "\(relativePath) is outside the archive")
        }
        var status = stat()
        guard lstat(file, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            throw ClientArchiveError.invalidArchive(reason: "\(relativePath) is not a file")
        }
        guard chmod(file, 0o600) == 0 else {
            throw ClientArchiveError.operationFailed(message: "can't read \(relativePath): \(String(cString: strerror(errno)))")
        }
        return URL(fileURLWithPath: file)
    }

    /// Throws if an archive extracted to `directory` left a symlink there that doesn't lead to
    /// something inside it. Not with `FileManager`, which leaves out `._*` names.
    static func refuseSymlinksLeaving(_ directory: URL) throws {
        func failure(_ path: String, _ code: Int32) -> ClientArchiveError {
            .operationFailed(message: "can't read \(path): \(String(cString: strerror(code)))")
        }
        guard let root = resolvedPath(directory.path) else { throw failure(directory.path, errno) }
        var paths = [strdup(root), nil]
        defer { free(paths[0]) }
        guard let tree = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { throw failure(root, errno) }
        defer { fts_close(tree) }
        errno = 0
        while let entry = fts_read(tree) {
            let path = String(cString: entry.pointee.fts_path)
            switch Int32(entry.pointee.fts_info) {
            case FTS_SL, FTS_SLNONE:
                guard let target = resolvedPath(path), target.utf8.starts(with: (root + "/").utf8) else {
                    throw ClientArchiveError.invalidArchive(reason: "\(path.dropFirst(root.count + 1)) is a symlink that doesn't lead to a file in the archive")
                }
            case FTS_DNR, FTS_ERR, FTS_NS:
                throw failure(path, entry.pointee.fts_errno)
            default:
                break
            }
            errno = 0
        }
        guard errno == 0 else { throw failure(root, errno) }
    }

    private static func resolvedPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func unpack(
        tarPath: URL,
        to formatter: EXT4.Formatter,
        destinationPath targetPath: String
    ) throws {
        let archiveReader = try ArchiveReader(
            format: .paxRestricted,
            filter: compressionFilter(of: tarPath),
            file: tarPath
        )

        let bufferSize = 128 * 1024
        let reusableBuffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: bufferSize)
        defer { reusableBuffer.deallocate() }

        for (entry, streamReader) in archiveReader.makeStreamingIterator() {
            guard let fullPath = try destinationPath(for: entry.path, under: targetPath) else {
                continue
            }

            let filePath = FilePath(fullPath)
            let ts = FileTimestamps(
                access: entry.contentAccessDate,
                modification: entry.modificationDate,
                creation: entry.creationDate
            )

            switch entry.fileType {
            case .directory:
                try formatter.create(
                    path: filePath,
                    mode: EXT4.Inode.Mode(.S_IFDIR, entry.permissions),
                    ts: ts,
                    uid: entry.owner,
                    gid: entry.group,
                    xattrs: entry.xattrs
                )
            case .regular:
                try formatter.create(
                    path: filePath,
                    mode: EXT4.Inode.Mode(.S_IFREG, entry.permissions),
                    ts: ts,
                    buf: streamReader,
                    uid: entry.owner,
                    gid: entry.group,
                    xattrs: entry.xattrs,
                    fileBuffer: reusableBuffer
                )
            case .symbolicLink:
                let symlinkTarget = entry.symlinkTarget.map { FilePath($0) }
                try formatter.create(
                    path: filePath,
                    link: symlinkTarget,
                    mode: EXT4.Inode.Mode(.S_IFLNK, entry.permissions),
                    ts: ts,
                    uid: entry.owner,
                    gid: entry.group,
                    xattrs: entry.xattrs
                )
            default:
                continue
            }
        }
        // A corrupt or truncated stream ends the iteration without throwing.
        try archiveReader.throwIfStreamFailed()
    }
}
