import ContainerAPIClient
import ContainerResource
import Foundation
import Vapor

/// A byte stream to buildkitd's control socket: read from `input`, write to `output`.
/// The caller hands both fds to NIO; `finish` reaps whatever carries the stream.
struct BuildKitStream: Sendable {
    let input: CInt
    let output: CInt
    let finish: @Sendable () async -> Void
}

protocol BuildKitDialer: Sendable {
    func dial(logger: Logger) async throws -> BuildKitStream
    /// What `host-gateway` means for `RUN` steps; nil leaves it unset.
    func hostGatewayIP(logger: Logger) async -> String?
}

extension BuildKitDialer {
    func hostGatewayIP(logger: Logger) async -> String? { nil }
}

/// The failure buildx shows when the builder VM's BuildKit cannot be reached: the
/// docker driver no longer falls back to a buildkitd container of its own.
struct BuildKitUnavailable: Error, CustomStringConvertible {
    let underlying: String
    var description: String {
        "socktainer: cannot reach BuildKit in the builder VM (\(underlying)); "
            + "use DOCKER_BUILDKIT=0 for socktainer's classic builder"
    }
}

/// Runs `buildctl dial-stdio` in container's builder VM.
struct BuilderVMBuildKitDialer: BuildKitDialer {
    let builder: ClientBuilderService

    /// The builder VM's network gateway, as `host-gateway` is for `docker run` (ExtraHostsFile).
    func hostGatewayIP(logger: Logger) async -> String? {
        guard let snapshot = try? await builder.runningBuilder(logger: logger),
            let gateway = snapshot.networks.first?.ipv4Gateway
        else { return nil }
        return String(describing: gateway)
    }

    func dial(logger: Logger) async throws -> BuildKitStream {
        let container: ContainerSnapshot
        do {
            container = try await builder.runningBuilder(logger: logger)
        } catch {
            throw BuildKitUnavailable(underlying: "\(error)")
        }
        var config = container.configuration.initProcess
        config.executable = BuildctlUtility.executable
        config.arguments = BuildctlUtility.addressArguments + ["dial-stdio"]
        config.terminal = false
        let configToSend = config

        guard let pipes = StdioPipes.make(.all) else {
            throw BuildKitUnavailable(underlying: "failed to create I/O pipes")
        }
        let process: ClientProcess
        do {
            process = try await pipes.launch { stdio in
                try await ContainerClient().createProcess(
                    containerId: container.id,
                    processId: "buildkit-dial-\(UUID().uuidString.lowercased())",
                    configuration: configToSend,
                    stdio: stdio
                )
            }
        } catch {
            throw BuildKitUnavailable(underlying: "\(error)")
        }

        // These three are ours now (handOff): the drain closes stderr.read, NIO stdin.write and stdout.read.
        let stderrTask = GuestCommand.drainCapped(pipes.stderr!.read, limit: 65_536)
        return BuildKitStream(
            input: pipes.stdout!.read.fileDescriptor,
            output: pipes.stdin!.write.fileDescriptor,
            finish: {
                // dial-stdio exits on stdin EOF, which NIO's close gives it; kill it if it lingers.
                let waiter = Task { _ = try? await process.wait() }
                let killer = Task {
                    try await Task.sleep(for: .seconds(10))
                    try await process.kill(SIGKILL)
                }
                await waiter.value
                killer.cancel()
                let stderr = String(decoding: await stderrTask.value, as: UTF8.self)
                if !stderr.isEmpty {
                    logger.debug("buildctl dial-stdio: \(stderr)")
                }
            }
        )
    }
}
