package dev.mobileagents.agentkit

import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

class MobileAgentKitTest {

    @Test
    fun recoversFromOSSuspensionIdempotently() {
        val journal = AgentWriteAheadJournal()
        val runtime = DurableAgentRuntime(journal)
        val step1Counter = AtomicInteger(0)
        val step2Counter = AtomicInteger(0)

        val steps = listOf(
            DurableAgentStep(id = "fetch-inbox", title = "Fetch unread emails") {
                val c = step1Counter.incrementAndGet()
                "inbox_batch_$c"
            },
            DurableAgentStep(id = "draft-summary", title = "Draft executive digest") { ctx ->
                val c = step2Counter.incrementAndGet()
                "digest_from_${ctx["step.fetch-inbox"] ?: "none"}_$c"
            },
            DurableAgentStep(id = "send-reply", title = "Send approved digest", requiresApproval = true) { ctx ->
                "sent_${ctx["step.draft-summary"] ?: ""}"
            }
        )

        val suspended = runtime.executeOrResume(
            runId = "run-900",
            steps = steps,
            stopAfterStepId = "fetch-inbox"
        )
        assertEquals(DurableAgentState.SUSPENDED_BY_OS, suspended.state)
        assertEquals(1, step1Counter.get())
        assertEquals(0, step2Counter.get())

        val awaitingApproval = runtime.executeOrResume(runId = "run-900", steps = steps)
        assertEquals(DurableAgentState.AWAITING_APPROVAL, awaitingApproval.state)
        assertEquals("send-reply", awaitingApproval.currentStepId)
        assertEquals(1, step1Counter.get())
        assertEquals(1, step2Counter.get())

        runtime.grantApproval(runId = "run-900", stepId = "send-reply")
        val completed = runtime.executeOrResume(runId = "run-900", steps = steps)
        assertEquals(DurableAgentState.COMPLETED, completed.state)
        assertEquals("sent_digest_from_inbox_batch_1_1", completed.completedStepOutputs["send-reply"])

        val history = journal.history("run-900")
        assertTrue(history.all { it.isIntegrityValid })
    }

    @Test
    fun retriesTransientStepFailure() {
        val attempts = AtomicInteger(0)
        val runtime = DurableAgentRuntime()

        val flakyStep = DurableAgentStep(
            id = "flaky-network",
            title = "Call flaky endpoint",
            maxAttempts = 3
        ) {
            val n = attempts.incrementAndGet()
            if (n < 2) throw IllegalStateException("Transient network reset")
            "recovered_on_attempt_$n"
        }

        val snapshot = runtime.executeOrResume(runId = "run-retry", steps = listOf(flakyStep))
        assertEquals(DurableAgentState.COMPLETED, snapshot.state)
        assertEquals("recovered_on_attempt_2", snapshot.completedStepOutputs["flaky-network"])
    }

    @Test
    fun executesSagaCompensationAndTimeTravelFork() {
        val saga = SagaCompensationCoordinator()
        val steps = listOf(
            CompensatingSagaStep(
                id = "reserve-calendar-slot",
                forwardAction = { "reserved" },
                compensateAction = { "unreserved-calendar-slot" }
            ),
            CompensatingSagaStep(
                id = "hold-room",
                forwardAction = { "held" },
                compensateAction = { "released-room" }
            ),
            CompensatingSagaStep(
                id = "send-invite",
                forwardAction = { throw IllegalStateException("SMTP failure") },
                compensateAction = { "noop" }
            )
        )

        val outcome = saga.execute(steps)
        assertEquals(false, outcome.succeeded)
        assertEquals(listOf("reserve-calendar-slot", "hold-room"), outcome.completedStepIds)
        assertEquals(listOf("hold-room", "reserve-calendar-slot"), outcome.compensatedStepIds)

        val journal = AgentWriteAheadJournal()
        journal.append("orig", "s1", DurableAgentState.RUNNING, "out1", mapOf("k1" to "v1"))
        journal.append("orig", "s2", DurableAgentState.COMPLETED, "out2", mapOf("k1" to "v1", "k2" to "v2"))

        val forked = TimeTravelJournalDebugger().forkHistory(
            history = journal.history("orig"),
            newRunId = "forked-run",
            upToSequenceNumber = 1,
            counterfactualOverrideKey = "k1",
            counterfactualOverrideValue = "counterfactual-v1"
        )
        assertEquals(1, forked.size)
        assertEquals("forked-run", forked[0].runId)
        assertEquals("counterfactual-v1", forked[0].contextSnapshot["k1"])
        assertTrue(forked[0].isIntegrityValid)
    }
}
