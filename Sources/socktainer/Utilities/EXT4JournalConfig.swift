import ContainerizationEXT4
import Foundation
import SystemPackage

extension EXT4.EXT4Reader {
    /// True from a journaled mount until its clean unmount: after a crash, the newest changes
    /// may exist only in the journal, which this reader doesn't replay.
    var needsJournalRecovery: Bool {
        superBlock.featureIncompat & 0x4 != 0  // needs_recovery
    }

    /// The journal this image was formatted with, or nil when it has none. Rebuilding an
    /// image without passing this on would leave it unjournaled.
    var journalConfig: EXT4.JournalConfig? {
        guard superBlock.featureCompat & 0x4 != 0 else { return nil }  // has_journal

        let mode: EXT4.JournalConfig.JournalMode? =
            switch superBlock.defaultMountOpts & 0x60 {
            case 0x20: .journal
            case 0x40: .ordered
            case 0x60: .writeback
            default: nil
            }
        // s_jnl_blocks ends with the high and low words of the journal inode's size.
        let size = UInt64(superBlock.journalBlocks.15) << 32 | UInt64(superBlock.journalBlocks.16)
        return EXT4.JournalConfig(size: size == 0 ? nil : size, defaultMode: mode)
    }

    /// The formatter's `minDiskSize` for a rebuild that keeps the file size: the formatter adds
    /// the journal on top of it.
    func rebuildMinDiskSize(fileSize: UInt64, atLeast minimum: UInt64) -> UInt64 {
        max(fileSize - min(journalConfig?.size ?? 0, fileSize), minimum)
    }
}

/// A name in an ext4 directory that can't be a file's, or that `EXT4Reader` can't tell.
struct InvalidFileNameError: Error, LocalizedError {
    let directory: String
    var errorDescription: String? { "a file in \(directory) has an invalid name" }
}

extension EXT4.EXT4Reader {
    /// `listDirectory`, which gives a name that is not UTF-8 as "". Joined to `path` that is the
    /// directory itself, as is `a/..`, which a guest can write to its disk: walking it would never end.
    func listFileNames(_ path: FilePath) throws -> [String] {
        let names = try listDirectory(path)
        guard names.allSatisfy({ !$0.isEmpty && !$0.utf8.contains(0) && !$0.utf8.contains(UInt8(ascii: "/")) }) else { throw InvalidFileNameError(directory: path.string) }
        return names
    }
}

extension EXT4.Inode {
    /// Where a symlink leads, or nil if that is not text or not written as Linux does. A target below
    /// 60 bytes is in the inode, a longer one in one run of blocks of `image`, which `EXT4Reader` won't read.
    func symlinkTarget(in image: FileHandle, blockSize: UInt32) -> String? {
        let bytes = withUnsafeBytes(of: block) { Data($0) }
        guard size > 0, size < 4096 else { return nil }
        if size < 60 { return String(data: bytes.prefix(Int(size)), encoding: .utf8) }

        func number(_ offset: Int, _ count: Int) -> UInt64 {
            bytes[offset..<offset + count].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        // ext4_extent_header: magic, entries, max, depth. ext4_extent: logical block, length, start (high, low).
        // The guest may have written anything here.
        guard number(0, 2) == 0xF30A, number(2, 2) == 1, number(6, 2) == 0,
            number(12, 4) == 0, number(16, 2) * UInt64(blockSize) >= UInt64(size), number(18, 2) == 0,
            (try? image.seek(toOffset: number(20, 4) * UInt64(blockSize))) != nil,
            let target = try? image.read(upToCount: Int(size)), target.count == Int(size)
        else { return nil }
        return String(data: target, encoding: .utf8)
    }
}
