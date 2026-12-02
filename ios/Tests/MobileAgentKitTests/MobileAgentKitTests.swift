import Testing
@testable import MobileAgentKit

@Suite("MobileAgentKit Tests")
struct MobileAgentKitTests {

    @Test("Recovers from OS process suspension without re-running already committed steps")
    func recoversFromOSSuspensionIdempotently() async throws {
        let journal = AgentWriteAheadJournal()
        let runtime = DurableAgentRuntime(journal: journal)
        let step1Counter = ExecutionCounter()
        let step2Counter = ExecutionCounter()

        let steps = [
            DurableAgentStep(id: "fetch-inbox", title: "Fetch unread emails") { _ in
                let c = await step1Counter.increment()
                return "inbox_batch_\(c)"
            },
            DurableAgentStep(id: "draft-summary", title: "Draft executive digest") { ctx in
                let c = await step2Counter.increment()
                return "digest_from_\(ctx["step.fetch-inbox"] ?? "none")_\(c)"
            },
            DurableAgentStep(id: "send-reply", title: "Send approved digest", requiresApproval: true) { ctx in
                "sent_\(ctx["step.draft-summary"] ?? "")"
            }
        ]

        // 1. Run until OS suspends right after step 1 ("fetch-inbox")
        let suspended = try await runtime.executeOrResume(
            runId: "run-900",
            steps: steps,
            stopAfterStepId: "fetch-inbox"
        )
        #expect(suspended.state == .suspendedByOS)
        #expect(await step1Counter.value() == 1)
        #expect(await step2Counter.value() == 0)

        // 2. Resume after OS wake -> skips step 1, executes step 2, pauses at step 3 (requiresApproval)
        let awaitingApproval = try await runtime.executeOrResume(runId: "run-900", steps: steps)
        #expect(awaitingApproval.state == .awaitingApproval)
        #expect(awaitingApproval.currentStepId == "send-reply")
        #expect(await step1Counter.value() == 1) // Never re-executed!
        #expect(await step2Counter.value() == 1)

        // 3. Grant user approval and resume to completion
        await runtime.grantApproval(runId: "run-900", stepId: "send-reply")
        let completed = try await runtime.executeOrResume(runId: "run-900", steps: steps)
        #expect(completed.state == .completed)
        #expect(completed.completedStepOutputs["send-reply"] == "sent_digest_from_inbox_batch_1_1")

        // 4. Verify every checkpoint entry's FNV-1a integrity hash
        let history = await journal.history(forRunId: "run-900")
        #expect(history.allSatisfy { $0.isIntegrityValid })
    }

    @Test("Retries transient step failure and succeeds within maxAttempts")
    func retriesTransientStepFailure() async throws {
        struct TransientError: Error {}
        let attempts = ExecutionCounter()
        let runtime = DurableAgentRuntime()

        let flakyStep = DurableAgentStep(id: "flaky-network", title: "Call flaky endpoint", maxAttempts: 3) { _ in
            let n = await attempts.increment()
            if n < 2 { throw TransientError() }
            return "recovered_on_attempt_\(n)"
        }

        let snapshot = try await runtime.executeOrResume(runId: "run-retry", steps: [flakyStep])
        #expect(snapshot.state == .completed)
        #expect(snapshot.completedStepOutputs["flaky-network"] == "recovered_on_attempt_2")
    }

    @Test("Executes reverse-order Saga compensation on failure and forks time-travel journal history")
    func executesSagaCompensationAndTimeTravelFork() async {
        struct DownstreamFailure: Error {}
        let saga = SagaCompensationCoordinator()
        let steps = [
            CompensatingSagaStep(
                id: "reserve-calendar-slot",
                forwardAction: { "reserved" },
                compensateAction: { "unreserved-calendar-slot" }
            ),
            CompensatingSagaStep(
                id: "hold-room",
                forwardAction: { "held" },
                compensateAction: { "released-room" }
            ),
            CompensatingSagaStep(
                id: "send-invite",
                forwardAction: { throw DownstreamFailure() },
                compensateAction: { "noop" }
            )
        ]

        let outcome = await saga.execute(steps)
        #expect(outcome.succeeded == false)
        #expect(outcome.completedStepIds == ["reserve-calendar-slot", "hold-room"])
        #expect(outcome.compensatedStepIds == ["hold-room", "reserve-calendar-slot"])

        let journal = AgentWriteAheadJournal()
        await journal.append(runId: "orig", stepId: "s1", state: .running, stepOutput: "out1", contextSnapshot: ["k1": "v1"])
        await journal.append(runId: "orig", stepId: "s2", state: .completed, stepOutput: "out2", contextSnapshot: ["k1": "v1", "k2": "v2"])

        let origHistory = await journal.history(forRunId: "orig")
        let forked = TimeTravelJournalDebugger().forkHistory(
            from: origHistory,
            newRunId: "forked-run",
            upToSequenceNumber: 1,
            counterfactualOverrideKey: "k1",
            counterfactualOverrideValue: "counterfactual-v1"
        )
        #expect(forked.count == 1)
        #expect(forked[0].runId == "forked-run")
        #expect(forked[0].contextSnapshot["k1"] == "counterfactual-v1")
        #expect(forked[0].isIntegrityValid == true)
    }
}

actor ExecutionCounter {
    private var count = 0
    func increment() -> Int {
        count += 1
        return count
    }
    func value() -> Int { count }
}
