package dev.mobileagents.agentkit

enum class DurableAgentState(val wireName: String) {
    CREATED("created"),
    RUNNING("running"),
    AWAITING_APPROVAL("awaiting_approval"),
    SUSPENDED_BY_OS("suspended_by_os"),
    COMPLETED("completed"),
    FAILED("failed")
}

data class JournalCheckpointEntry(
    val runId: String,
    val sequenceNumber: Int,
    val stepId: String,
    val state: DurableAgentState,
    val stepOutput: String?,
    val contextSnapshot: Map<String, String>,
    val checksum: String = computeChecksum(runId, sequenceNumber, stepId, state, stepOutput, contextSnapshot)
) {
    val isIntegrityValid: Boolean
        get() = checksum == computeChecksum(runId, sequenceNumber, stepId, state, stepOutput, contextSnapshot)

    companion object {
        fun computeChecksum(
            runId: String,
            sequenceNumber: Int,
            stepId: String,
            state: DurableAgentState,
            stepOutput: String?,
            contextSnapshot: Map<String, String>
        ): String {
            val sortedCtx = contextSnapshot.entries.sortedBy { it.key }.joinToString("&") { "${it.key}=${it.value}" }
            val payload = "$runId|$sequenceNumber|$stepId|${state.wireName}|${stepOutput ?: "nil"}|$sortedCtx"
            var hash = -3750763034362895579L // 14695981039346656037UL in signed 64-bit
            for (b in payload.encodeToByteArray()) {
                hash = hash xor (b.toLong() and 0xffL)
                hash *= 1099511628211L
            }
            return java.lang.Long.toUnsignedString(hash, 16).padStart(16, '0')
        }
    }
}

class AgentWriteAheadJournal {
    private val entriesByRunId = linkedMapOf<String, MutableList<JournalCheckpointEntry>>()

    @Synchronized
    fun append(
        runId: String,
        stepId: String,
        state: DurableAgentState,
        stepOutput: String? = null,
        contextSnapshot: Map<String, String>
    ): JournalCheckpointEntry {
        val list = entriesByRunId.getOrPut(runId) { mutableListOf() }
        val entry = JournalCheckpointEntry(
            runId = runId,
            sequenceNumber = list.size + 1,
            stepId = stepId,
            state = state,
            stepOutput = stepOutput,
            contextSnapshot = contextSnapshot.toMap()
        )
        list.add(entry)
        return entry
    }

    @Synchronized
    fun history(runId: String): List<JournalCheckpointEntry> =
        entriesByRunId[runId]?.toList() ?: emptyList()

    @Synchronized
    fun latestCheckpoint(runId: String): JournalCheckpointEntry? =
        entriesByRunId[runId]?.lastOrNull()

    @Synchronized
    fun completedOutputsByStep(runId: String): Map<String, String> {
        val result = linkedMapOf<String, String>()
        for (entry in entriesByRunId[runId] ?: emptyList()) {
            val output = entry.stepOutput
            if (output != null && (entry.state == DurableAgentState.RUNNING || entry.state == DurableAgentState.COMPLETED)) {
                result[entry.stepId] = output
            }
        }
        return result
    }
}

data class DurableAgentStep(
    val id: String,
    val title: String,
    val requiresApproval: Boolean = false,
    val maxAttempts: Int = 2,
    val action: (Map<String, String>) -> String
)

data class DurableRunSnapshot(
    val runId: String,
    val state: DurableAgentState,
    val currentStepId: String?,
    val completedStepOutputs: Map<String, String>,
    val context: Map<String, String>,
    val journalCount: Int
)

class DurableAgentRuntime(
    val journal: AgentWriteAheadJournal = AgentWriteAheadJournal()
) {
    private val approvedStepKeys = mutableSetOf<String>()

    @Synchronized
    fun grantApproval(runId: String, stepId: String) {
        approvedStepKeys.add("$runId:$stepId")
    }

    @Synchronized
    fun executeOrResume(
        runId: String,
        steps: List<DurableAgentStep>,
        initialContext: Map<String, String> = emptyMap(),
        stopAfterStepId: String? = null
    ): DurableRunSnapshot {
        val committedOutputs = journal.completedOutputsByStep(runId).toMutableMap()
        val context = initialContext.toMutableMap()
        journal.latestCheckpoint(runId)?.contextSnapshot?.forEach { (k, v) -> context[k] = v }

        for ((index, step) in steps.withIndex()) {
            if (committedOutputs.containsKey(step.id)) {
                continue
            }

            if (step.requiresApproval && !approvedStepKeys.contains("$runId:${step.id}")) {
                journal.append(
                    runId = runId,
                    stepId = step.id,
                    state = DurableAgentState.AWAITING_APPROVAL,
                    contextSnapshot = context
                )
                return DurableRunSnapshot(
                    runId = runId,
                    state = DurableAgentState.AWAITING_APPROVAL,
                    currentStepId = step.id,
                    completedStepOutputs = committedOutputs,
                    context = context,
                    journalCount = journal.history(runId).size
                )
            }

            var attempt = 0
            var lastError: Throwable? = null
            var output: String? = null
            val maxTries = step.maxAttempts.coerceAtLeast(1)

            while (attempt < maxTries) {
                attempt += 1
                try {
                    output = step.action(context)
                    break
                } catch (t: Throwable) {
                    lastError = t
                }
            }

            if (output == null) {
                journal.append(
                    runId = runId,
                    stepId = step.id,
                    state = DurableAgentState.FAILED,
                    stepOutput = lastError?.message ?: "Step failed",
                    contextSnapshot = context
                )
                throw (lastError ?: IllegalStateException("Step ${step.id} failed"))
            }

            committedOutputs[step.id] = output
            context["step.${step.id}"] = output

            val isLastStep = (index == steps.size - 1)
            val targetState = if (isLastStep) DurableAgentState.COMPLETED else DurableAgentState.RUNNING
            journal.append(
                runId = runId,
                stepId = step.id,
                state = targetState,
                stepOutput = output,
                contextSnapshot = context
            )

            if (stopAfterStepId == step.id && !isLastStep) {
                journal.append(
                    runId = runId,
                    stepId = step.id,
                    state = DurableAgentState.SUSPENDED_BY_OS,
                    contextSnapshot = context
                )
                return DurableRunSnapshot(
                    runId = runId,
                    state = DurableAgentState.SUSPENDED_BY_OS,
                    currentStepId = step.id,
                    completedStepOutputs = committedOutputs,
                    context = context,
                    journalCount = journal.history(runId).size
                )
            }
        }

        return DurableRunSnapshot(
            runId = runId,
            state = DurableAgentState.COMPLETED,
            currentStepId = steps.lastOrNull()?.id,
            completedStepOutputs = committedOutputs,
            context = context,
            journalCount = journal.history(runId).size
        )
    }
}
