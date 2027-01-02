import ContainerResource
import Foundation
import Testing

@testable import socktainer

@Suite("GeneratedFileMount")
struct GeneratedFileMountTests {

    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("generated-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root.appendingPathComponent("outside/app.conf"))
        try body(root)
    }

    private func write(_ file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: file)
    }

    private func check(_ source: URL) throws {
        try GeneratedFileMount.refuseReplaced([.virtiofs(source: source.path, destination: "/x", options: [])])
    }

    @Test("a staged file a container replaced, or whose directory it replaced, is refused")
    func refusesReplacedStagedFile() throws {
        try withDirectory { root in
            let outside = root.appendingPathComponent("outside")
            let files = root.appendingPathComponent("socktainer-prestart/web/files")
            try write(files.appendingPathComponent("etc/app.conf"))
            try write(outside.appendingPathComponent("\u{301}dir/app.conf"))
            try FileManager.default.createSymbolicLink(at: files.appendingPathComponent("link.conf"), withDestinationURL: outside.appendingPathComponent("app.conf"))
            try FileManager.default.createSymbolicLink(at: files.appendingPathComponent("opt"), withDestinationURL: outside)

            try check(files.appendingPathComponent("etc/app.conf"))
            try check(files.appendingPathComponent("etc/missing"))
            for replaced in ["link.conf", "opt/app.conf", "opt/\u{301}dir/app.conf"] {
                #expect(throws: GeneratedFileMount.ReplacedError.self, "\(replaced)") { try check(files.appendingPathComponent(replaced)) }
            }
        }
    }

    @Test("a hosts file a container replaced is refused")
    func refusesReplacedHostsFile() throws {
        try withDirectory { root in
            let hosts = root.appendingPathComponent("socktainer-hosts/id/hosts")
            try write(hosts)
            try check(hosts)
            try FileManager.default.removeItem(at: hosts)
            try FileManager.default.createSymbolicLink(at: hosts, withDestinationURL: root.appendingPathComponent("outside/app.conf"))
            #expect(throws: GeneratedFileMount.ReplacedError.self) { try check(hosts) }
        }
    }

    @Test("the user's own mounts may be directories and symlinks, whatever their name")
    func leavesOtherMounts() throws {
        try withDirectory { root in
            let mine = root.appendingPathComponent("socktainer-hosts")
            try write(mine.appendingPathComponent("conf/a"))
            try check(mine.appendingPathComponent("conf"))
            try FileManager.default.createSymbolicLink(at: mine.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("outside"))
            try check(mine.appendingPathComponent("link/app.conf"))

            let likeOurs = root.appendingPathComponent("socktainer-prestart/web/files/etc")
            try write(likeOurs.appendingPathComponent("a"))
            try check(likeOurs)
        }
    }
}
