import Foundation
import Testing

@testable import socktainer

@Suite("ExtraHostsFile")
struct ExtraHostsFileTests {

    @Test("Parses legacy host:ip, host=ip, and IPv6 forms")
    func parsesEntries() {
        #expect(ExtraHostsFile.parse("foo:1.2.3.4")! == ("foo", "1.2.3.4"))
        #expect(ExtraHostsFile.parse("foo=1.2.3.4")! == ("foo", "1.2.3.4"))
        #expect(ExtraHostsFile.parse("foo:::1")! == ("foo", "::1"))
        #expect(ExtraHostsFile.parse("foo=[::1]")! == ("foo", "::1"))
        #expect(ExtraHostsFile.parse("badentry") == nil)
        #expect(ExtraHostsFile.parse("foo:") == nil)
        #expect(ExtraHostsFile.parse("gw:host-gateway")! == ("gw", "host-gateway"))
    }

    @Test("Rejects addresses that are not IPs and hosts that would inject lines")
    func rejectsInvalidEntries() {
        #expect(ExtraHostsFile.parse("foo:not-an-ip") == nil)
        #expect(ExtraHostsFile.parse("foo:10.1.2.3\n6.6.6.6 evil") == nil)
        #expect(ExtraHostsFile.parse("foo\nevil:10.1.2.3") == nil)
        #expect(ExtraHostsFile.parse("foo bar:10.1.2.3") == nil)
        #expect(ExtraHostsFile.parse("foo:bar=1.2.3.4") == nil)
        #expect(
            ExtraHostsFile.invalidEntries(["ok:10.1.2.3", "foo:", "bad:nope", "gw:host-gateway"]) == ["foo:", "bad:nope"])
    }

    @Test("Renders only the first label of a suffixed attachment hostname")
    func rendersGuestHostname() {
        let content = ExtraHostsFile.render(
            extraHosts: ["foo:10.1.2.3"], ip: "192.168.64.5", hostname: "web.0123456789ab", gateway: nil)
        #expect(content.hasSuffix("192.168.64.5\tweb\n"))
    }

    @Test("Renders extra hosts and the container's own address")
    func rendersExtraHostsAndOwnAddress() {
        let content = ExtraHostsFile.render(
            extraHosts: ["foo.example:10.1.2.3", "gw:host-gateway"], ip: "192.168.64.5", hostname: "web",
            gateway: "192.168.64.1")
        let lines = content.split(separator: "\n").map(String.init)
        #expect(lines.first == "127.0.0.1\tlocalhost")
        #expect(lines.contains("10.1.2.3\tfoo.example"))
        #expect(lines.contains("192.168.64.1\tgw"))
        #expect(lines.last == "192.168.64.5\tweb")
    }

    @Test("Before bootstrap: no own-address line and host-gateway is skipped")
    func rendersWithoutNetwork() {
        let content = ExtraHostsFile.render(
            extraHosts: ["foo:10.1.2.3", "gw:host-gateway"], ip: nil, hostname: "web", gateway: nil)
        #expect(content.contains("10.1.2.3\tfoo\n"))
        #expect(!content.contains("\tgw"))
        #expect(!content.contains("\tweb"))
    }

    @Test("Overwrites the file in place, never what a symlink or a pipe put there leads to")
    func overwritesOnlyItsOwnFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("extra-hosts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let hosts = directory.appendingPathComponent("hosts")
        try Data("a longer first version".utf8).write(to: hosts)
        func inode() throws -> UInt64? { try FileManager.default.attributesOfItem(atPath: hosts.path)[.systemFileNumber] as? UInt64 }
        let before = try inode()

        try ExtraHostsFile.overwrite(hosts, with: "second")
        #expect(try String(contentsOf: hosts, encoding: .utf8) == "second")
        #expect(try inode() == before)

        let victim = directory.appendingPathComponent("victim")
        try Data("precious".utf8).write(to: victim)
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: victim)
        #expect(throws: POSIXError.self) { try ExtraHostsFile.overwrite(link, with: "second") }
        #expect(try String(contentsOf: victim, encoding: .utf8) == "precious")

        let pipe = directory.appendingPathComponent("pipe")
        try #require(mkfifo(pipe.path, 0o600) == 0)
        #expect(throws: POSIXError.self) { try ExtraHostsFile.overwrite(pipe, with: "second") }
    }
}
