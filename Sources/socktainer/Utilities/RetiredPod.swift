import ContainerResource
import Foundation

/// A deleted container whose VM still runs containers sharing its network. container doesn't list
/// it, but keeps its bundle, and its networks and volumes in use.
struct RetiredPod: Decodable {
    let id: String
    let networks: [AttachmentConfiguration]
    let mounts: [Filesystem]

    static func all(appSupport: URL = AppleContainerTimestampResolver.appSupportURL) -> [RetiredPod] {
        let directory = appSupport.appendingPathComponent("containers/.retired")
        let bundles = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return bundles.compactMap { bundle in
            (try? Data(contentsOf: bundle.appendingPathComponent("config.json")))
                .flatMap { try? JSONDecoder().decode(RetiredPod.self, from: $0) }
        }
    }
}
