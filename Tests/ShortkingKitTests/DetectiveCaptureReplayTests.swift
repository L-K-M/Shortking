import XCTest
@testable import ShortkingKit

final class DetectiveCaptureReplayTests: XCTestCase {
    /// Replays tap callbacks. The live OS test separately checks event delivery.
    @MainActor
    func testOnlyTheSelectedPressNamesTheUnlistedHelperAndReachesTheLedger() {
        let target = KeyCombo(character: "1", modifiers: .command)
        let unrelated = KeyCombo(character: "2", modifiers: .command)
        let store = AttributionStore(persistent: false)
        let session = DetectiveSession(store: store)
        session.investigate(combo: target, knownClaims: [], probeReport: nil)
        let capture = session.beginCapture()
        let origin = Date(timeIntervalSinceReferenceDate: 100)
        let helper = "test.unlisted." + UUID().uuidString
        func delivery(_ registration: Int, after interval: TimeInterval) -> SystemDefinedSniffer.Delivery {
            .init(pid: 42, ownerName: "Unlisted Helper", bundleID: helper,
                  subtype: SystemDefinedSniffer.hotKeyDownSubtype, hotKeyID: registration,
                  receivedAt: origin.addingTimeInterval(interval))
        }

        session.recordPress(unrelated, at: origin, captureID: capture)
        session.record(delivery: delivery(2, after: 0.01), captureID: capture)
        // A different key also invalidates an outstanding target press.
        session.recordPress(target, at: origin.addingTimeInterval(1), captureID: capture)
        session.recordPress(unrelated, at: origin.addingTimeInterval(1.02), captureID: capture)
        session.record(delivery: delivery(2, after: 1.03), captureID: capture)
        XCTAssertFalse(session.findings.contains { $0.kind == .named })
        XCTAssertTrue(store.observations.isEmpty)

        session.recordPress(target, at: origin.addingTimeInterval(2), captureID: capture)
        session.record(delivery: delivery(1, after: 2.01), captureID: capture)
        let named = session.findings.filter { $0.kind == .named }
        XCTAssertEqual(named.count, 1)
        XCTAssertTrue(named.first?.headline.contains("Unlisted Helper") == true)
        XCTAssertEqual(store.observations.map(\.kind), [.liveCapture])
        XCTAssertEqual(store.observations.map(\.ownerIdentity), [helper])
        XCTAssertEqual(store.observations.map(\.comboKey), [target.groupingKey])

        session.stopCapture()
        session.recordPress(target, at: origin.addingTimeInterval(3), captureID: capture)
        session.record(delivery: delivery(1, after: 3.01), captureID: capture)
        XCTAssertEqual(session.findings.filter { $0.kind == .named }.count, 1)
        XCTAssertEqual(store.observations.count, 1)
    }

    /// Apps are busy while the user gets ready to press. Only what they do after the
    /// press says anything about the shortcut.
    @MainActor
    func testOnlyWhatFollowsThePressCountsAsAReaction() async throws {
        let target = KeyCombo(character: "1", modifiers: .command)
        let busy: Int32 = 9_000_001, owner: Int32 = 9_000_002
        var cpu: [Int32: UInt64] = [busy: 0, owner: 0]
        let store = AttributionStore(persistent: false)
        let session = DetectiveSession(store: store, sideChannel: SideChannelCorrelator {
            .init(cpuByPID: cpu, windowIDs: [], frontmostPID: nil, takenAt: Date())
        })
        session.investigate(combo: target, knownClaims: [], probeReport: nil)
        let capture = session.beginCapture(suspectPIDs: [busy, owner])

        cpu[busy] = 800_000_000
        let press = Date()
        session.recordPress(target, at: press, captureID: capture)
        cpu[owner] = 40_000_000
        session.record(
            delivery: .init(pid: owner, ownerName: "Owner", bundleID: "test.owner",
                            subtype: SystemDefinedSniffer.hotKeyDownSubtype, hotKeyID: 1, receivedAt: press),
            captureID: capture
        )

        var reactions: [AttributionObservation] = []
        for _ in 0..<100 where reactions.isEmpty {
            try await Task.sleep(nanoseconds: 20_000_000)
            reactions = store.observations.filter { $0.kind == .sideChannel }
        }
        XCTAssertEqual(reactions.map(\.ownerName), ["pid \(owner)"])
        XCTAssertEqual(session.findings.filter { $0.kind == .sideChannel }.count, 1)
    }

    /// Shortking is the frontmost app and busy itself: it takes the snapshots and
    /// draws the findings. That must never make it a suspect.
    func testShortkingDoesNotSuspectItself() {
        let ownPID = getpid()
        func snapshot(cpu: UInt64) -> SideChannelCorrelator.Snapshot {
            .init(cpuByPID: [ownPID: cpu], windowIDs: [], frontmostPID: nil, takenAt: Date())
        }

        let signals = SideChannelCorrelator().correlate(
            before: snapshot(cpu: 0), after: snapshot(cpu: 50_000_000), suspectPIDs: [ownPID]
        )
        XCTAssertTrue(signals.isEmpty)
    }

    /// `proc_pid_rusage` counts Mach ticks, which last 41.7 ns on Apple silicon.
    func testCPUTimeIsInNanoseconds() throws {
        let pid = getpid()
        let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let before = try XCTUnwrap(SideChannelCorrelator.cpuTime(forPID: pid))
        while clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start < 100_000_000 {}
        let measured = try XCTUnwrap(SideChannelCorrelator.cpuTime(forPID: pid)) - before
        let real = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start

        XCTAssertEqual(Double(measured), Double(real), accuracy: Double(real) * 0.2)
    }
}
