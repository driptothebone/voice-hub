import Foundation
import XCTest
@testable import VoiceCore

final class JobQueueSnapshotTests: XCTestCase {
    func testReturnedSnapshotsDoNotExposeMutableJobState() {
        let gate = DispatchSemaphore(value: 0)
        let completed = expectation(description: "completed")
        let manager = JobManager(caps: [.whisper: 1])
        let submitted = try! XCTUnwrap(manager.submit(kind: .stt, engine: .whisper, work: {
            gate.wait()
            return JobOutcome(text: "done")
        }, onComplete: { snapshot in
            XCTAssertEqual(snapshot.state, .done)
            XCTAssertEqual(snapshot.text, "done")
            completed.fulfill()
        }))

        XCTAssertEqual(submitted.state, .queued)
        gate.signal()
        wait(for: [completed], timeout: 2)
        let current = manager.snapshot(id: submitted.id)
        XCTAssertEqual(current?.state, .done)
        XCTAssertEqual(current?.text, "done")
        XCTAssertEqual(submitted.state, .queued)
    }

    func testSnapshotAndQueuePositionAreReadAtomically() {
        let gate = DispatchSemaphore(value: 0)
        let manager = JobManager(caps: [.whisper: 1])
        let first = try! XCTUnwrap(manager.submit(kind: .stt, engine: .whisper, work: {
            gate.wait()
            return JobOutcome(text: "first")
        }))
        let second = try! XCTUnwrap(manager.submit(kind: .stt, engine: .whisper) {
            JobOutcome(text: "second")
        })

        let queued = manager.snapshotWithQueuePosition(id: second.id)
        XCTAssertEqual(queued?.snapshot.state, .queued)
        XCTAssertEqual(queued?.queuePosition, 0)
        gate.signal()

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, manager.snapshot(id: first.id)?.state != .done {
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertEqual(manager.snapshot(id: first.id)?.state, .done)
    }

    func testPendingAdmissionLimitsCountAndQueuedBytes() throws {
        let gate = DispatchSemaphore(value: 0)
        let started = expectation(description: "first started")
        let manager = JobManager(
            caps: [.whisper: 1], maximumPendingJobs: 4,
            maximumPendingPerEngine: 2, maximumQueuedBytes: 10)
        let first = try XCTUnwrap(manager.submit(
            kind: .stt, engine: .whisper, estimatedBytes: 0) {
                started.fulfill()
                gate.wait()
                return JobOutcome(text: "first")
            })
        wait(for: [started], timeout: 2)
        XCTAssertEqual(manager.snapshot(id: first.id)?.state, .running)

        XCTAssertNotNil(manager.submit(
            kind: .stt, engine: .whisper, estimatedBytes: 8) {
                JobOutcome(text: "second")
            })
        XCTAssertNil(manager.submit(
            kind: .stt, engine: .whisper, estimatedBytes: 3) {
                JobOutcome(text: "rejected")
            })
        gate.signal()
    }

    func testOversizedResultFailsWithoutRetainingPayload() throws {
        let completed = expectation(description: "completed")
        let manager = JobManager(caps: [.kokoro: 1], maximumRetainedResultBytes: 4)
        _ = try XCTUnwrap(manager.submit(
            kind: .tts, engine: .kokoro,
            work: { JobOutcome(text: "12345") },
            onComplete: { snapshot in
                XCTAssertEqual(snapshot.state, .failed)
                XCTAssertEqual(snapshot.error, "job result too large")
                XCTAssertNil(snapshot.text)
                completed.fulfill()
            }))
        wait(for: [completed], timeout: 2)
    }
}

extension JobQueueSnapshotTests {
    func testRunningUploadsCountAndReleaseTheirCaptures() throws {
        final class Capture {}
        var capture: Capture? = Capture()
        weak var weakCapture = capture
        let gate = DispatchSemaphore(value: 0)
        let completed = expectation(description: "completed")
        let manager = JobManager(caps: [.whisper: 1], maximumQueuedBytes: 10)
        _ = try XCTUnwrap(manager.submit(kind: .stt, engine: .whisper, estimatedBytes: 8,
            work: { [owned = capture!] in
                gate.wait()
                withExtendedLifetime(owned) {}
                return JobOutcome(text: "ok")
            }, onComplete: { _ in completed.fulfill() }))
        capture = nil
        XCTAssertNotNil(weakCapture)
        XCTAssertNil(manager.submit(kind: .stt, engine: .whisper, estimatedBytes: 3) { JobOutcome() })
        gate.signal()
        wait(for: [completed], timeout: 2)
        XCTAssertNil(weakCapture)
        XCTAssertNotNil(manager.submit(kind: .stt, engine: .whisper, estimatedBytes: 10) { JobOutcome() })
    }

    func testResultsExpireOnReadAndDuringIdleCleanup() throws {
        let done = expectation(description: "done")
        let manager = JobManager(caps: [.whisper: 1], resultTTL: 0.03, cleanupInterval: 0.01)
        let job = try XCTUnwrap(manager.submit(kind: .stt, engine: .whisper,
            work: { JobOutcome(text: "private result") }, onComplete: { _ in done.fulfill() }))
        wait(for: [done], timeout: 2)
        Thread.sleep(forTimeInterval: 0.08)
        XCTAssertNil(manager.snapshot(id: job.id))
        XCTAssertNil(manager.snapshotWithQueuePosition(id: job.id))
        XCTAssertEqual(manager.summary()["tracked"] as? Int, 0)
    }
}

extension JobQueueSnapshotTests {
    func testIdleTimerReleasesResultWithoutAnyPolling() throws {
        let released = expectation(description: "result storage released while idle")
        let manager = JobManager(caps: [.kokoro: 1], resultTTL: 0.02, cleanupInterval: 0.01)
        _ = try XCTUnwrap(manager.submit(kind: .tts, engine: .kokoro) {
            let memory = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 8)
            let data = Data(bytesNoCopy: memory, count: 4096, deallocator: .custom { pointer, _ in
                pointer.deallocate()
                released.fulfill()
            })
            return JobOutcome(data: data)
        })
        withExtendedLifetime(manager) { wait(for: [released], timeout: 2) }
    }
}
