import Darwin
import Foundation
import NIOCore
import NIOPosix
import Synchronization
import Testing

@testable import socktainer

@Suite("BuildKitConnection fd ownership")
struct BuildKitConnectionTests {
    private struct ConfigureFailed: Error {}

    private final class Closed: Sendable {
        let fds = Mutex<[CInt]>([])
    }

    private static func pipePair() throws -> (read: CInt, write: CInt) {
        var fds: [CInt] = [0, 0]
        guard Darwin.pipe(&fds) == 0 else { throw POSIXError(.EMFILE) }
        return (fds[0], fds[1])
    }

    /// Opens a connection that must fail; returns the fds it closed itself.
    private static func failingOpen(input: CInt, output: CInt, configure: (@Sendable (Channel) -> EventLoopFuture<BuildKitConnection.Pipeline>)? = nil) async -> [CInt] {
        let closed = Closed()
        let stream = BuildKitStream(input: input, output: output, finish: {})
        do {
            if let configure {
                _ = try await BuildKitConnection.open(
                    stream: stream, eventLoop: MultiThreadedEventLoopGroup.singleton.next(), configure: configure,
                    closeDescriptor: { fd in
                        closed.fds.withLock { $0.append(fd) }
                        Darwin.close(fd)
                    })
            } else {
                _ = try await BuildKitConnection.open(
                    stream: stream, eventLoop: MultiThreadedEventLoopGroup.singleton.next(),
                    closeDescriptor: { fd in
                        closed.fds.withLock { $0.append(fd) }
                        Darwin.close(fd)
                    })
            }
            Issue.record("open should fail")
        } catch {}
        return closed.fds.withLock { $0 }
    }

    /// NIO closes the fds of a channel it made; a second close could hit a reused number (#107).
    @Test("a pipeline that fails after NIO took the fds leaves their close to NIO")
    func failureAfterOwnership() async throws {
        let a = try Self.pipePair()
        let b = try Self.pipePair()
        defer {
            Darwin.close(a.write)
            Darwin.close(b.read)
        }
        let closed = await Self.failingOpen(input: a.read, output: b.write) { $0.eventLoop.makeFailedFuture(ConfigureFailed()) }
        // NIO closed them with the channel; their numbers may be another test's by now.
        #expect(closed.isEmpty)
    }

    @Test("fds NIO refuses stay ours to close")
    func refusedBeforeOwnership() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bk-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: url.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: url) }
        // NIO takes no regular file.
        let file = Darwin.open(url.path, O_RDWR)
        let b = try Self.pipePair()
        defer { Darwin.close(b.read) }
        let closed = await Self.failingOpen(input: file, output: b.write)
        #expect(closed == [file, b.write])
    }
}
