import ContainerResource
import ContainerizationExtras
import Vapor

/// The addresses an endpoint's `IPAMConfig` asks for (`docker run --ip`, Compose `ipv4_address`).
/// container's network allocates them at start; socktainer rejects a malformed address or one
/// outside the network's subnet at create, with moby's messages.
struct RequestedAddresses: Equatable {
    var ipv4: IPv4Address?
    var ipv6: IPv6Address?

    static let none = RequestedAddresses()

    var isEmpty: Bool { ipv4 == nil && ipv6 == nil }

    /// moby allows a requested address only on a user-defined network.
    func validate(networkName: String) throws {
        if NetworkAliasDNS.isReservedNetwork(networkName) {
            throw Self.invalid("user specified IP address is supported on user defined networks only")
        }
    }

    func validate(in network: NetworkResource) throws {
        // Checked at start instead if the network isn't running and has no configured subnet.
        guard let ipv4Subnet = network.knownIPv4Subnet else { return }
        try validate(ipv4Subnet: ipv4Subnet, ipv6Subnet: network.status.ipv6Subnet)
    }

    func validate(ipv4Subnet: CIDRv4, ipv6Subnet: CIDRv6?) throws {
        if let ipv4, !ipv4Subnet.contains(ipv4) {
            throw Self.invalid("no configured subnet or ip-range contain the IP address \(ipv4)")
        }
        if let ipv6 {
            guard let ipv6Subnet else { throw Self.noSubnets }
            guard ipv6Subnet.contains(ipv6) else {
                throw Self.invalid("no configured subnet or ip-range contain the IP address \(ipv6)")
            }
        }
    }

    /// moby's answer for an address on a network without subnets of its family, such as
    /// `--ip6` on a network without IPv6.
    static let noSubnets = invalid("user specified IP address is supported only when connecting to networks with user configured subnets")

    static func invalid(_ reason: String) -> Abort {
        Abort(.badRequest, reason: "invalid endpoint settings:\n\(reason)")
    }
}

extension RequestedAddresses {
    init(_ ipam: ContainerIPAMConfig?) throws {
        self.init()
        if let text = ipam?.IPv4Address, !text.isEmpty {
            guard let address = try? IPv4Address(text) else { throw Self.invalid("invalid IPv4 address: \(text)") }
            ipv4 = address
        }
        if let text = ipam?.IPv6Address, !text.isEmpty {
            // moby refuses an IPv4-mapped address (`::ffff:0:0/96`), not every dotted form.
            guard let address = try? IPv6Address(text), address.value >> 32 != 0xffff else {
                throw Self.invalid("invalid IPv6 address: \(text)")
            }
            ipv6 = address
        }
    }
}
