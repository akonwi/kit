import Darwin
import Foundation
import Testing
@testable import KitTerminal

/// Exercise the real dispatch I/O lifetime using anonymous pipes, not a shell,
/// PTY device, daemon, or application launch.
struct TerminalTransportTests {
    private func makePipe() throws -> (read: Int32, write: Int32) {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw POSIXError(.EIO) }
        guard fcntl(fds[0], F_SETFL, O_NONBLOCK) == 0,
              fcntl(fds[1], F_SETFL, O_NONBLOCK) == 0 else {
            Darwin.close(fds[0])
            Darwin.close(fds[1])
            throw POSIXError(.EIO)
        }
        return (fds[0], fds[1])
    }

    private func waitForClose(_ descriptor: PtyDescriptor) async -> Bool {
        for _ in 0..<200 {
            if descriptor.isClosed { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    @Test func cancellationRetainsDescriptorUntilSourceQueueDrains() async throws {
        let pipe = try makePipe()
        defer { Darwin.close(pipe.write) }
        let descriptor = PtyDescriptor(fd: pipe.read)
        let queue = DispatchQueue(label: "test.terminal.cancel")
        queue.suspend()
        let source = LocalPtyTransport.makeReadSource(
            descriptor: descriptor, queue: queue, writeQueue: queue, onData: { _ in }, onEOF: {}
        )
        source.resume()
        descriptor.cancel()
        source.cancel()
        // A cancellation request does not authorize the caller to close the fd.
        #expect(fcntl(pipe.read, F_GETFD) >= 0)
        #expect(descriptor.withOpenDescriptor { _ in true } == nil)
        queue.resume()
        #expect(await waitForClose(descriptor))
    }

    @Test func cancellationAlsoDrainsTheIndependentWriteQueue() async throws {
        let pipe = try makePipe()
        defer { Darwin.close(pipe.write) }
        let descriptor = PtyDescriptor(fd: pipe.read)
        let readQueue = DispatchQueue(label: "test.terminal.read-drain")
        let writeQueue = DispatchQueue(label: "test.terminal.write-drain")
        writeQueue.suspend()
        let source = LocalPtyTransport.makeReadSource(
            descriptor: descriptor, queue: readQueue, writeQueue: writeQueue,
            onData: { _ in }, onEOF: {}
        )
        source.resume()
        source.cancel()
        for _ in 0..<200 {
            if descriptor.isCancelled { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(descriptor.isCancelled)
        #expect(fcntl(pipe.read, F_GETFD) >= 0)
        writeQueue.resume()
        #expect(await waitForClose(descriptor))
    }

    @Test func queuedWriteStopsOnCancellation() async throws {
        let pipe = try makePipe()
        defer { Darwin.close(pipe.read) }
        let descriptor = PtyDescriptor(fd: pipe.write)
        let queue = DispatchQueue(label: "test.terminal.write")
        queue.suspend()
        queue.async { descriptor.write(Array("discarded".utf8)) }
        descriptor.cancel()
        queue.resume()
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
        var byte: UInt8 = 0
        #expect(Darwin.read(pipe.read, &byte, 1) == -1)
        #expect(errno == EAGAIN)
        descriptor.closeAfterCancellation()
        #expect(descriptor.isClosed)
    }

    @Test func cancellationInterruptsBackpressuredWrites() async throws {
        let pipe = try makePipe()
        defer { Darwin.close(pipe.read) }
        let descriptor = PtyDescriptor(fd: pipe.write)
        let fill = [UInt8](repeating: 0, count: 4096)
        while fill.withUnsafeBytes({ Darwin.write(pipe.write, $0.baseAddress, $0.count) }) > 0 {}
        #expect(errno == EAGAIN)
        let queue = DispatchQueue(label: "test.terminal.backpressure")
        let completion = ReceivedBytes()
        queue.async {
            descriptor.write([1])
            completion.finish()
        }
        descriptor.cancel()
        queue.async { descriptor.closeAfterCancellation() }
        #expect(await waitForClose(descriptor))
        #expect(completion.snapshot.1)
    }

    @Test func readSourceDeliversBytesThenClosesOnEOF() async throws {
        let pipe = try makePipe()
        let descriptor = PtyDescriptor(fd: pipe.read)
        let queue = DispatchQueue(label: "test.terminal.eof")
        let received = ReceivedBytes()
        let source = LocalPtyTransport.makeReadSource(
            descriptor: descriptor, queue: queue, writeQueue: queue,
            onData: { received.append($0) }, onEOF: { received.finish() }
        )
        source.resume()
        let bytes = Array("terminal output".utf8)
        let written = bytes.withUnsafeBytes { Darwin.write(pipe.write, $0.baseAddress, $0.count) }
        #expect(written == bytes.count)
        Darwin.close(pipe.write)
        #expect(await waitForClose(descriptor))
        #expect(received.snapshot == (bytes, true))
        #expect(descriptor.isCancelled)
    }
}

private final class ReceivedBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8] = []
    private var finished = false
    func append(_ chunk: [UInt8]) {
        lock.lock()
        defer { lock.unlock() }
        bytes += chunk
    }
    func finish() {
        lock.lock()
        defer { lock.unlock() }
        finished = true
    }
    var snapshot: ([UInt8], Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (bytes, finished)
    }
}
