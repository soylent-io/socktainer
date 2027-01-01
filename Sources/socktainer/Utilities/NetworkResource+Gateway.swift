import ContainerResource
import ContainerizationExtras

extension NetworkResource {
    /// The gateway; nil for a network that isn't running (`startError`) unless its subnet is configured,
    /// when it is the one it will have. The status is a placeholder otherwise.
    var knownGateway: IPv4Address? {
        startError == nil || configuration.ipv4Subnet != nil ? status.ipv4Gateway : nil
    }

    /// The configured subnet, or the one a running network was given.
    var knownIPv4Subnet: CIDRv4? {
        configuration.ipv4Subnet ?? (startError == nil ? status.ipv4Subnet : nil)
    }
}
