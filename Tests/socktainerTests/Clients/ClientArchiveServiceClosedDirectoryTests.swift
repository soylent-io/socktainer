import ContainerizationArchive
import Foundation
import Testing

@testable import socktainer

@Suite("ClientArchiveService copies directories their mode closes, into a running container")
struct ClientArchiveServiceClosedDirectoryTests {

    private let service = ClientArchiveService(appSupportPath: FileManager.default.temporaryDirectory)

    /// A new directory for `body`, removed afterwards whatever the modes in it.
    private func withWorkDir(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("closed-dir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            _ = try? run("chmod -R u+rwX '\(dir.path)'")
            try? FileManager.default.removeItem(at: dir)
        }
        try body(dir)
    }

    /// Runs `script` as the guest would, but as this user, whom a directory's mode binds.
    private func run(_ script: String, arguments: [String] = [], stdin: URL? = nil) throws -> (status: Int32, stdout: Data) {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", script, "sh"] + arguments
        shell.standardInput = try stdin.map { try FileHandle(forReadingFrom: $0) } ?? FileHandle.nullDevice
        let stdout = Pipe()
        shell.standardOutput = stdout
        try shell.run()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        shell.waitUntilExit()
        return (shell.terminationStatus, output)
    }

    private func mode(_ url: URL) throws -> UInt16? {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.uint16Value
    }

    private func writeTar(_ tarPath: URL, directories: [String], mode: UInt16, file: String) throws {
        let writer = try ArchiveWriter(format: .paxRestricted, filter: .none, file: tarPath)
        for path in directories {
            let entry = WriteEntry()
            entry.path = path
            entry.fileType = .directory
            entry.permissions = mode_t(mode)
            try writer.writeEntry(entry: entry, data: nil as UnsafeRawBufferPointer?)
        }
        let entry = WriteEntry()
        entry.path = file
        entry.fileType = .regular
        entry.permissions = 0o400
        entry.size = 5
        try writer.writeEntry(entry: entry, data: Data("hello".utf8))
        try writer.finishEncoding()
    }

    @Test("files under a closed directory are read back, and the staging folder can be removed", arguments: [0, 0o555] as [UInt16])
    func extractsUnderClosedDirectory(mode: UInt16) throws {
        try withWorkDir { dir in
            let tarPath = dir.appendingPathComponent("upload.tar")
            try writeTar(tarPath, directories: ["./", "a", "a/b"], mode: mode, file: "a/b/f")
            let staging = dir.appendingPathComponent("staging")

            try ArchiveUtility.extractForReading(tarPath: tarPath, to: staging)

            let file = try ArchiveUtility.extractedFile("a/b/f", in: staging)
            #expect(try String(contentsOf: file, encoding: .utf8) == "hello")
            try FileManager.default.removeItem(at: staging)
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["upload.tar"])
        }
    }

    @Test("a name that is not UTF-8 is read back beside a closed directory")
    func extractsNameNotInUTF8() throws {
        try withWorkDir { dir in
            let tarPath = dir.appendingPathComponent("upload.tar")
            try writeTar(tarPath, directories: ["a"], mode: 0o555, file: "cafX")
            // The writer takes no such name: change the header, whose checksum sums up its bytes.
            var tar = try Data(contentsOf: tarPath)
            let header = try #require(tar.range(of: Data("cafX".utf8))).lowerBound
            tar[header + 3] = 0xe9
            let checksum = header + 148..<header + 156
            tar.replaceSubrange(checksum, with: Data("        ".utf8))
            let sum = tar[header..<header + 512].reduce(0) { $0 + Int($1) }
            tar.replaceSubrange(checksum, with: Data(String(format: "%06o\0 ", sum).utf8))
            try tar.write(to: tarPath)
            let staging = dir.appendingPathComponent("staging")

            try ArchiveUtility.extractForReading(tarPath: tarPath, to: staging)

            let plan = try service.parseArchiveEntries(tarPath: tarPath, destinationPath: "/tmp")
            let file = try ArchiveUtility.extractedFile(try #require(plan.last).relativePath, in: staging)
            #expect(try String(contentsOf: file, encoding: .utf8) == "hello")
        }
    }

    @Test("a closed directory is filled before it gets its mode", arguments: [0, 0o555] as [UInt16])
    func fillsClosedDirectoryFirst(mode: UInt16) throws {
        try withWorkDir { dir in
            let tarPath = dir.appendingPathComponent("upload.tar")
            try writeTar(tarPath, directories: ["a", "a/b"], mode: mode, file: "a/b/f")
            let content = dir.appendingPathComponent("content")
            try Data("hello".utf8).write(to: content)
            let dest = dir.appendingPathComponent("dest")
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            var plan = try service.parseArchiveEntries(tarPath: tarPath, destinationPath: dest.path)
            for index in plan.indices {
                plan[index].uid = nil  // only root may set it
                plan[index].mtime = nil  // macOS has no `touch -d @`
            }

            let prepared = try run(
                service.buildPreparationScript(entries: plan, noOverwriteDirNonDir: false), arguments: [dest.path])
            #expect(prepared.status == 0)
            #expect(try run(service.fileWriteCommand(for: try #require(plan.last)), stdin: content).status == 0)
            let script = try #require(service.buildDirectoryModeScript(entries: plan, created: prepared.stdout))
            #expect(try run(script).status == 0)

            let a = dest.appendingPathComponent("a")
            #expect(try self.mode(a) == mode)
            _ = try run("chmod 700 '\(a.path)'")
            #expect(try self.mode(a.appendingPathComponent("b")) == mode)
            _ = try run("chmod 700 '\(a.path)/b'")
            #expect(try self.mode(a.appendingPathComponent("b/f")) == 0o400)
            #expect(try String(contentsOf: a.appendingPathComponent("b/f"), encoding: .utf8) == "hello")
        }
    }

    @Test("the mode is not given to where a symlink leads that replaced the directory")
    func skipsSymlinkInPlaceOfDirectory() throws {
        try withWorkDir { dir in
            let plan = [ClientArchiveService.ArchiveEntryPlan(relativePath: "a", guestPath: dir.path + "/a", kind: .directory, mode: 0o555)]
            let other = dir.appendingPathComponent("other")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
            let before = try mode(other)
            try FileManager.default.createSymbolicLink(atPath: dir.path + "/a", withDestinationPath: "other")

            let script = try #require(service.buildDirectoryModeScript(entries: plan, created: Data("0\n7\n".utf8)))

            #expect(try run(script).status == 0)
            #expect(try mode(other) == before)
        }
    }

    @Test("a directory that exists keeps its mode")
    func keepsModeOfExistingDirectory() throws {
        try withWorkDir { dir in
            let plan = [ClientArchiveService.ArchiveEntryPlan(relativePath: "a", guestPath: dir.path + "/a", kind: .directory, mode: 0o555)]
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("a"), withIntermediateDirectories: false)

            let prepared = try run(
                service.buildPreparationScript(entries: plan, noOverwriteDirNonDir: false), arguments: [dir.path])

            #expect(prepared.status == 0)
            #expect(service.buildDirectoryModeScript(entries: plan, created: prepared.stdout) == nil)
        }
    }
}
