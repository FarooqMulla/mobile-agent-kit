package dev.mobileagents.agentkit

class CompensatingSagaStep(
    val id: String,
    val forwardAction: () -> String,
    val compensateAction: () -> String
)

data class SagaExecutionOutcome(
    val succeeded: Boolean,
    val completedStepIds: List<String>,
    val compensatedStepIds: List<String>,
    val compensationLogs: List<String>
)

/**
 * Runs multi-step mobile mutations with automatic reverse-order Saga compensation on failure.
 */
class SagaCompensationCoordinator {
    fun execute(steps: List<CompensatingSagaStep>): SagaExecutionOutcome {
        val executed = mutableListOf<CompensatingSagaStep>()
        for (step in steps) {
            try {
                step.forwardAction()
                executed.add(step)
            } catch (_: Throwable) {
                val compensatedIds = mutableListOf<String>()
                val logs = mutableListOf<String>()
                for (done in executed.asReversed()) {
                    logs.add(done.compensateAction())
                    compensatedIds.add(done.id)
                }
                return SagaExecutionOutcome(
                    succeeded = false,
                    completedStepIds = executed.map { it.id },
                    compensatedStepIds = compensatedIds,
                    compensationLogs = logs
                )
            }
        }
        return SagaExecutionOutcome(
            succeeded = true,
            completedStepIds = executed.map { it.id },
            compensatedStepIds = emptyList(),
            compensationLogs = emptyList()
        )
    }
}

/**
 * Time-travel state debugger that forks a run's [JournalCheckpointEntry] history at an arbitrary
 * historical sequence number and injects counterfactual context so developers can replay alternative branches.
 */
class TimeTravelJournalDebugger {
    fun forkHistory(
        history: List<JournalCheckpointEntry>,
        newRunId: String,
        upToSequenceNumber: Int,
        counterfactualOverrideKey: String,
        counterfactualOverrideValue: String
    ): List<JournalCheckpointEntry> {
        val sliced = history.filter { it.sequenceNumber <= upToSequenceNumber }
        return sliced.map { entry ->
            val updatedCtx = entry.contextSnapshot.toMutableMap()
            if (entry.sequenceNumber == upToSequenceNumber) {
                updatedCtx[counterfactualOverrideKey] = counterfactualOverrideValue
            }
            JournalCheckpointEntry(
                runId = newRunId,
                sequenceNumber = entry.sequenceNumber,
                stepId = entry.stepId,
                state = entry.state,
                stepOutput = entry.stepOutput,
                contextSnapshot = updatedCtx
            )
        }
    }
}
