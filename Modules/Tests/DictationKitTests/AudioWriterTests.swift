import Darwin
import Foundation
import Testing
@testable import DictationKit

struct AudioWriterTests {
    private func pipe(limit: Int = 600_000, timeout: Duration = .milliseconds(80)) throws -> (AudioWriter, FileHandle) {
        var pair: [Int32] = [-1, -1]
        try #require(Darwin.pipe(&pair) == 0)
        let reader = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        return (try AudioWriter(fd: pair[1], limit: limit, stallTimeout: timeout), reader)
    }

    @Test(.timeLimit(.minutes(1)))
    func fullPipeTimesOutAndNeverReportsASuccessfulFlush() async throws {
        let (writer, reader) = try pipe()
        defer { try? reader.close() }
        let started = ContinuousClock.now
        await writer.enqueue(Data(count: 512_000))
        await #expect(throws: AudioWriter.Failure.stalled) { try await writer.flush() }
        #expect(ContinuousClock.now - started < .seconds(2))
        await #expect(throws: AudioWriter.Failure.stalled) { try await writer.flush() }
        await writer.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func closeWakesFlushAndDiscardsUndeliveredSamples() async throws {
        let (writer, reader) = try pipe(timeout: .seconds(15))
        defer { try? reader.close() }
        let started = ContinuousClock.now
        await writer.enqueue(Data(count: 512_000))
        let flushing = Task { try await writer.flush() }
        // Receiving one byte establishes that the large frame is in flight.
        let first = try await Task.detached { try reader.read(upToCount: 1) }.value
        #expect(first?.count == 1)
        await writer.close()
        await #expect(throws: AudioWriter.Failure.closed) { try await flushing.value }
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test func brokenReaderAndOverflowAreReportedWithoutCrashing() async throws {
        let (one, reader) = try pipe()
        try reader.close()
        await one.enqueue(Data([3, 8]))
        await #expect(throws: AudioWriter.Failure.writeFailed) { try await one.flush() }
        await one.close()
        let (two, spare) = try pipe(limit: 1024)
        defer { try? spare.close() }
        await two.enqueue(Data(count: 1025))
        await #expect(throws: AudioWriter.Failure.overflow) { try await two.flush() }
        await two.close()
    }

    @Test func partialWritesPreserveOrderAndEveryByte() async throws {
        let (writer, reader) = try pipe(timeout: .seconds(3))
        let expected = Data(repeating: 7, count: 302_000) + Data(repeating: 33, count: 127_998)
        let read = Task.detached { try reader.readToEnd() }
        await writer.enqueue(expected.prefix(302_000))
        await writer.enqueue(expected.suffix(127_998))
        do { try await writer.flush() }
        catch { await writer.close(); throw error }
        await writer.close()
        let result = try await read.value
        #expect(result == expected)
    }

    @Test func disconnectedBeforeResponseRegistrationDoesNotWaitForTimeout() async {
        let responses = ResponseCorrelator()
        await responses.expect(id: 7)
        await responses.failAll(TranscriptionError.sidecarNotRunning)
        let start = ContinuousClock.now
        await #expect(throws: TranscriptionError.sidecarNotRunning) { try await responses.await(id: 7, timeout: 3) }
        #expect(ContinuousClock.now - start < .seconds(1))
    }

    @Test(.timeLimit(.minutes(1)))
    func stalledChildCannotKeepShutdownWaitingIndefinitely() async throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["8"]
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let start = ContinuousClock.now
        await SpeechProcess.finish(child)
        #expect(!child.isRunning)
        #expect(ContinuousClock.now - start < .seconds(3))
    }
}
