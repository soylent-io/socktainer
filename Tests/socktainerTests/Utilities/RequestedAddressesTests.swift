import ContainerResource
import ContainerizationExtras
import Testing
import Vapor

@testable import socktainer

@Suite("Requested endpoint addresses")
struct RequestedAddressesTests {
    private func ipam(_ v4: String?, _ v6: String? = nil) -> ContainerIPAMConfig {
        ContainerIPAMConfig(IPv4Address: v4, IPv6Address: v6, LinkLocalIPs: nil)
    }

    @Test("no IPAMConfig, or empty addresses, requests nothing")
    func empty() throws {
        #expect(try RequestedAddresses(nil).isEmpty)
        #expect(try RequestedAddresses(ipam("", "")).isEmpty)
    }

    @Test("both families parse")
    func parses() throws {
        let requested = try RequestedAddresses(ipam("10.231.0.50", "fd00:1::50"))
        #expect(requested.ipv4 == (try IPv4Address("10.231.0.50")))
        #expect(requested.ipv6 == (try IPv6Address("fd00:1::50")))
    }

    @Test(
        "a malformed address is a 400 with moby's message",
        arguments: [
            ("10.231.0.300", nil, "invalid IPv4 address: 10.231.0.300"),
            ("fd00::1", nil, "invalid IPv4 address: fd00::1"),
            (nil, "10.231.0.5", "invalid IPv6 address: 10.231.0.5"),
            (nil, "::ffff:10.231.0.5", "invalid IPv6 address: ::ffff:10.231.0.5"),
            (nil, "fd00::zz", "invalid IPv6 address: fd00::zz"),
        ] as [(String?, String?, String)])
    func malformed(v4: String?, v6: String?, message: String) {
        do {
            _ = try RequestedAddresses(ipam(v4, v6))
            Issue.record("expected an error")
        } catch let abort as Abort {
            #expect(abort.status == .badRequest)
            #expect(abort.reason == "invalid endpoint settings:\n\(message)")
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test("an address outside the subnet is rejected; one inside is kept")
    func subnet() throws {
        let subnet = try CIDRv4("10.231.0.0/24")
        try RequestedAddresses(ipam("10.231.0.50")).validate(ipv4Subnet: subnet, ipv6Subnet: nil)
        do {
            try RequestedAddresses(ipam("10.232.0.50")).validate(ipv4Subnet: subnet, ipv6Subnet: nil)
            Issue.record("expected an error")
        } catch let abort as Abort {
            #expect(abort.status == .badRequest)
            #expect(abort.reason.hasSuffix("no configured subnet or ip-range contain the IP address 10.232.0.50"))
        }
        let v6 = try CIDRv6("fd00:1::/64")
        #expect(throws: Abort.self) {
            try RequestedAddresses(ipam(nil, "fd00:2::5")).validate(ipv4Subnet: subnet, ipv6Subnet: v6)
        }
        try RequestedAddresses(ipam(nil, "fd00:1::5")).validate(ipv4Subnet: subnet, ipv6Subnet: v6)
        let abort = #expect(throws: Abort.self, "a network without an IPv6 subnet takes no IPv6 address") {
            try RequestedAddresses(ipam(nil, "fd00:1::5")).validate(ipv4Subnet: subnet, ipv6Subnet: nil)
        }
        #expect(abort?.status == .badRequest)
        #expect(abort?.reason == RequestedAddresses.noSubnets.reason)
    }

    @Test("an IPv6 address with an embedded IPv4 part (NAT64) is accepted")
    func embeddedIPv4() throws {
        #expect(try RequestedAddresses(ipam(nil, "64:ff9b::192.0.2.1")).ipv6 != nil)
        #expect(try RequestedAddresses(ipam(nil, "2001:db8:ffff::1.2.3.4")).ipv6 != nil)
    }

    @Test("a requested address on a default network is moby's 400", arguments: ["default", "bridge", "Bridge"])
    func reservedNetwork(name: String) throws {
        do {
            try RequestedAddresses(ipam("10.231.0.50")).validate(networkName: name)
            Issue.record("expected an error")
        } catch let abort as Abort {
            #expect(abort.status == .badRequest)
            #expect(abort.reason.hasSuffix("user specified IP address is supported on user defined networks only"))
        }
        try RequestedAddresses(ipam("10.231.0.50")).validate(networkName: "mynet")
    }

    @Test("attachment options carry the requested addresses in every DNS mode")
    func attachmentOptions() throws {
        let requested = RequestedAddresses(ipv4: try IPv4Address("10.231.0.50"), ipv6: try IPv6Address("fd00:1::50"))
        for mode in [DNSMode.appleDNS, DNSMode.socktainerDNS] {
            let options = ContainerCreateRoute.attachmentOptions(
                requested: requested, dnsMode: mode, dnsDomain: "test", id: "web", hostname: "web",
                requestedHostname: nil, network: "ipnet", aliases: [])
            #expect(options.ipv4Address == requested.ipv4)
            #expect(options.ipv6Address == requested.ipv6)
        }
    }

    @Test("network connect accepts only the address the container already has there")
    func connectAddress() throws {
        let base = try makeContainerSnapshot(nativeId: "nc", ip: "10.231.0.7", network: "mynet", labels: [:], status: .stopped)
        var config = base.configuration
        config.networks = [
            AttachmentConfiguration(network: "mynet", options: AttachmentOptions(hostname: "nc", ipv4Address: try IPv4Address("10.231.0.50")))
        ]
        let container = ContainerSnapshot(configuration: config, status: .stopped, networks: [], startedDate: nil)
        try NetworkConnectRoute.checkRequestedAddress(.none, container: container, network: "other")
        try NetworkConnectRoute.checkRequestedAddress(try RequestedAddresses(ipam("10.231.0.50")), container: container, network: "mynet")
        #expect(throws: Abort.self) {
            try NetworkConnectRoute.checkRequestedAddress(try RequestedAddresses(ipam("10.231.0.51")), container: container, network: "mynet")
        }
        #expect(throws: Abort.self) {
            try NetworkConnectRoute.checkRequestedAddress(try RequestedAddresses(ipam("10.231.0.50")), container: container, network: "other")
        }
    }

}
