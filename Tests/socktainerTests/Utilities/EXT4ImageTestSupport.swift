import Foundation
import Testing

/// Writes `bytes`, by default one that is not UTF-8, over the end of the only file name `name` in the image.
func breakFileName(_ name: String, with bytes: [UInt8] = [0xe9], in image: URL) throws {
    var data = try Data(contentsOf: image)
    let found = try #require(data.range(of: Data(name.utf8)))
    data.replaceSubrange(found.upperBound - bytes.count..<found.upperBound, with: bytes)
    try data.write(to: image)
}

/// Makes the only file name `name` in the image one of the root directory.
func pointFileNameToRoot(_ name: String, in image: URL) throws {
    var data = try Data(contentsOf: image)
    let found = try #require(data.range(of: Data(name.utf8)))
    data.replaceSubrange(found.lowerBound - 8..<found.lowerBound - 4, with: [2, 0, 0, 0])  // ext4_dir_entry_2, inode
    try data.write(to: image)
}
