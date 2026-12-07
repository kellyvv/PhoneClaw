import XCTest
@testable import PhoneClawCore

// MARK: - GenerationTransaction tests
//
// Plan §3.2 / §7.2 — cancel safety + state machine correctness.
//
// Key invariants under test:
//   - Forward transitions: created → streaming → committed | cancelling → terminated
//   - State illegal-transition rejection (e.g. commit on .created stays in .created)
//   - didBeginStreaming flag correctness (Coordinator depends on this to decide
//     whether to await termination after a cancel)
//   - await termination resumes deterministically when state reaches terminal

final class GenerationTransactionTests: XCTestCase {

    func testInitialStateIsCreated() {
        let txn = GenerationTransaction(modelID: "test-model")
        XCTAssertEqual(txn.state, .created)
        XCTAssertFalse(txn.isTerminal)
        XCTAssertFalse(txn.didBeginStreaming)
    }

    func testBeginTransitionsToStreaming() {
        let txn = GenerationTransaction(modelID: "test")
        txn.begin()
        XCTAssertEqual(txn.state, .streaming)
        XCTAssertTrue(txn.didBeginStreaming)
        XCTAssertFalse(txn.didReceiveFirstToken)
        XCTAssertFalse(txn.isTerminal)
    }

    func testFirstTokenFlagOnlyChangesAfterStreamBegins() {
        let createdTxn = GenerationTransaction(modelID: "test")
        createdTxn.markFirstTokenReceived()
        XCTAssertFalse(createdTxn.didReceiveFirstToken)

        let streamingTxn = GenerationTransaction(modelID: "test")
        streamingTxn.begin()
        XCTAssertFalse(streamingTxn.didReceiveFirstToken)

        streamingTxn.markFirstTokenReceived()
        XCTAssertTrue(streamingTxn.didReceiveFirstToken)

        streamingTxn.cancel()
        streamingTxn.markFirstTokenReceived()
        XCTAssertTrue(streamingTxn.didReceiveFirstToken)
    }

    func testFirstTokenFlagResetsForEachStreamAttempt() {
        let txn = GenerationTransaction(modelID: "test")
        txn.begin()
        txn.markFirstTokenReceived()
        XCTAssertTrue(txn.didReceiveFirstToken)

        txn.beginStreamAttempt()
        XCTAssertEqual(txn.state, .streaming)
        XCTAssertTrue(txn.didBeginStreaming)
        XCTAssertFalse(txn.didReceiveFirstToken)

        txn.markFirstTokenReceived()
        XCTAssertTrue(txn.didReceiveFirstToken)
    }

    func testCommitFromStreamingReachesTerminal() {
        let txn = GenerationTransaction(modelID: "test")
        txn.begin()
        txn.commit()
        XCTAssertEqual(txn.state, .committed)
        XCTAssertTrue(txn.isTerminal)
    }

    func testCommitFromCreatedIsRejected() {
        let txn = GenerationTransaction(modelID: "test")
        txn.commit()
        // Plan rule: commit only valid from streaming; commit-from-created is no-op.
        XCTAssertEqual(txn.state, .created)
        XCTAssertFalse(txn.isTerminal)
    }

    func testCancelFromStreamingMovesToCancelling() {
        let txn = GenerationTransaction(modelID: "test")
        txn.begin()
        txn.cancel()
        XCTAssertEqual(txn.state, .cancelling)
        XCTAssertFalse(txn.isTerminal)  // cancelling is NOT terminal
        XCTAssertTrue(txn.didBeginStreaming)  // preserves pre-cancel state
    }

    func testCancelFromCreatedMovesToCancelling() {
        // Edge case: user cancels before stream produces first token.
        // didBeginStreaming stays false — Coordinator uses this to skip
        // `await txn.termination` (would deadlock otherwise).
        let txn = GenerationTransaction(modelID: "test")
        txn.cancel()
        XCTAssertEqual(txn.state, .cancelling)
        XCTAssertFalse(txn.didBeginStreaming)
    }

    func testMarkTerminatedFromCancellingReachesTerminal() {
        let txn = GenerationTransaction(modelID: "test")
        txn.begin()
        txn.cancel()
        txn.markTerminated(reason: .userCancelled)
        XCTAssertEqual(txn.state, .terminated(reason: .userCancelled))
        XCTAssertTrue(txn.isTerminal)
    }

    func testMarkTerminatedFromCreatedReachesTerminal() {
        // Cancel-before-stream path: coordinator calls markTerminated directly.
        let txn = GenerationTransaction(modelID: "test")
        txn.markTerminated(reason: .userCancelled)
        XCTAssertTrue(txn.isTerminal)
    }

    func testMarkTerminatedFromCommittedIsRejected() {
        let txn = GenerationTransaction(modelID: "test")
        txn.begin()
        txn.commit()
        // Cannot terminate a committed transaction — already terminal.
        txn.markTerminated(reason: .error("boom"))
        XCTAssertEqual(txn.state, .committed)  // unchanged
    }

    func testAwaitTerminationFastPathOnAlreadyTerminal() async {
        let txn = GenerationTransaction(modelID: "test")
        txn.begin()
        txn.commit()
        // Should return immediately — no suspension.
        let clock = ContinuousClock()
        let elapsed = await clock.measure {
            await txn.termination
        }
        XCTAssertLessThan(elapsed, .milliseconds(50), "fast path should be near-instant")
    }

    func testAwaitTerminationResumesOnLateMarkTerminated() async {
        let txn = GenerationTransaction(modelID: "test")
        txn.begin()

        // Schedule a delayed markTerminated.
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            txn.markTerminated(reason: .userCancelled)
        }

        // Await should suspend, then resume after markTerminated.
        await txn.termination
        XCTAssertTrue(txn.isTerminal)
    }

    func testWaitForTerminationReturnsTrueWhenTerminatedBeforeTimeout() async {
        let txn = GenerationTransaction(modelID: "test")
        txn.begin()

        Task {
            try? await Task.sleep(for: .milliseconds(20))
            txn.markTerminated(reason: .userCancelled)
        }

        let didTerminate = await txn.waitForTermination(timeout: 1)
        XCTAssertTrue(didTerminate)
        XCTAssertTrue(txn.isTerminal)
    }

    func testWaitForTerminationReturnsFalseAfterTimeout() async {
        let txn = GenerationTransaction(modelID: "test")
        txn.begin()

        let clock = ContinuousClock()
        let start = clock.now
        let didTerminate = await txn.waitForTermination(timeout: 0.02)
        let elapsed = start.duration(to: clock.now)

        XCTAssertFalse(didTerminate)
        XCTAssertFalse(txn.isTerminal)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(10))

        txn.markTerminated(reason: .error("test_cleanup"))
    }

    func testWaitForTerminationResultDistinguishesTaskCancellationFromTimeout() async {
        let txn = GenerationTransaction(modelID: "test")
        txn.begin()

        let waiter = Task {
            await txn.waitForTerminationResult(timeout: 1)
        }
        waiter.cancel()

        let result = await waiter.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertFalse(txn.isTerminal)

        txn.markTerminated(reason: .error("test_cleanup"))
    }

    func testWaitForTerminationTimeoutDoesNotResumeTerminationAwaiters() async {
        let txn = GenerationTransaction(modelID: "test")
        txn.begin()
        let didResume = ResumeFlag()

        let waiter = Task {
            await txn.termination
            await didResume.setTrue()
        }

        let didTerminate = await txn.waitForTermination(timeout: 0.02)
        try? await Task.sleep(for: .milliseconds(20))

        XCTAssertFalse(didTerminate)
        XCTAssertFalse(txn.isTerminal)
        let resumedBeforeTermination = await didResume.value
        XCTAssertFalse(resumedBeforeTermination)

        txn.markTerminated(reason: .error("test_cleanup"))
        await waiter.value
        let resumedAfterTermination = await didResume.value
        XCTAssertTrue(resumedAfterTermination)
    }

    func testMultipleAwaitersAllResume() async {
        let txn = GenerationTransaction(modelID: "test")
        txn.begin()

        // Three concurrent waiters.
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await txn.termination }
            group.addTask { await txn.termination }
            group.addTask { await txn.termination }

            // Trigger termination after waiters are registered.
            try? await Task.sleep(for: .milliseconds(20))
            txn.markTerminated(reason: .userCancelled)

            await group.waitForAll()
        }
        XCTAssertTrue(txn.isTerminal)
    }

    func testTerminationReasonRoundTrip() {
        let cases: [GenerationTransaction.TerminationReason] = [
            .userCancelled,
            .error("inference failed"),
            .memoryPressure
        ]
        for reason in cases {
            let txn = GenerationTransaction(modelID: "test")
            txn.begin()
            txn.markTerminated(reason: reason)
            XCTAssertEqual(txn.state, .terminated(reason: reason))
        }
    }

    /// 对抗回归（P0-4）：传入 .infinity、.nan、负数或超大 TimeInterval 时严禁浮点转 UInt64 溢出崩溃。
    func testWaitForTerminationResultHandlesNonFiniteNegativeAndHugeTimeoutsSafely() async {
        let nonPositiveTxn = GenerationTransaction(modelID: "test")
        nonPositiveTxn.begin()
        let zeroResult = await nonPositiveTxn.waitForTerminationResult(timeout: 0)
        XCTAssertEqual(zeroResult, .timedOut)
        let negativeResult = await nonPositiveTxn.waitForTerminationResult(timeout: -5)
        XCTAssertEqual(negativeResult, .timedOut)
        let nanResult = await nonPositiveTxn.waitForTerminationResult(timeout: .nan)
        XCTAssertEqual(nanResult, .timedOut)

        // .infinity 与超大超时（1e20 秒）在事务终止时应正常返回 .terminated，绝不崩溃
        let infTxn = GenerationTransaction(modelID: "test-inf")
        infTxn.begin()
        Task {
            try? await Task.sleep(for: .milliseconds(15))
            infTxn.markTerminated(reason: .userCancelled)
        }
        let infResult = await infTxn.waitForTerminationResult(timeout: .infinity)
        XCTAssertEqual(infResult, .terminated)

        let hugeTxn = GenerationTransaction(modelID: "test-huge")
        hugeTxn.begin()
        Task {
            try? await Task.sleep(for: .milliseconds(15))
            hugeTxn.markTerminated(reason: .userCancelled)
        }
        let hugeResult = await hugeTxn.waitForTerminationResult(timeout: 1e20)
        XCTAssertEqual(hugeResult, .terminated)
    }
}

private actor ResumeFlag {
    private var didResume = false

    var value: Bool { didResume }

    func setTrue() {
        didResume = true
    }
}
