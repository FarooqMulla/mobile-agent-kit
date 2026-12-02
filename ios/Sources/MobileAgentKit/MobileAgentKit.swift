import Foundation

// MARK: - Durable State Machine & Write-Ahead Checkpoint Journal

public enum DurableAgentState: String, Sendable, Codable, Equatable {
    case created
    case running
    case awaitingApproval = "awaiting_approval"
    case suspendedByOS = "suspended_by_os"
    case completed
    case failed
}

public struct JournalCheckpointEntry: Sendable, Codable, Equatable {
    public let runId: String
    public let sequenceNumber: Int
    public let stepId: String
    public let state: DurableAgentState
    public let stepOutput: String?
    public let contextSnapshot: [String: String]
    public let checksum: String

    public init(
        runId: String,
        sequenceNumber: Int,
        stepId: String,
        state: DurableAgentState,
        stepOutput: String?,
        contextSnapshot: [String: String]
    ) {
        self.runId = runId
        self.sequenceNumber = sequenceNumber
        self.stepId = stepId
        self.state = state
        self.stepOutput = stepOutput
        self.contextSnapshot = contextSnapshot
        self.checksum = Self.computeChecksum(
            runId: runId,
            sequenceNumber: sequenceNumber,
            stepId: stepId,
            state: state,
            stepOutput: stepOutput,
            contextSnapshot: contextSnapshot
        )
    }

    public var isIntegrityValid: Bool {
        checksum == Self.computeChecksum(
            runId: runId,
            sequenceNumber: sequenceNumber,
            stepId: stepId,
            state: state,
            stepOutput: stepOutput,
            contextSnapshot: contextSnapshot
        )
    }

    public static func computeChecksum(
        runId: String,
        sequenceNumber: Int,
        stepId: String,
        state: DurableAgentState,
        stepOutput: String?,
        contextSnapshot: [String: String]
    ) -> String {
        let sortedCtx = contextSnapshot.keys.sorted().map { "\($0)=\(contextSnapshot[$0] ?? "")" }.joined(separator: "&")
        let payload = "\(runId)|\(sequenceNumber)|\(stepId)|\(state.rawValue)|\(stepOutput ?? "nil")|\(sortedCtx)"
        // FNV-1a 64-bit deterministic hash for zero-dependency cross-platform parity
        var hash: UInt64 = 14695981039346656037
        for byte in payload.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return String(format: "%016llx", hash)
    }
}

public actor AgentWriteAheadJournal {
    private var entriesByRunId: [String: [JournalCheckpointEntry]] = [:]

    public init() {}

    @discardableResult
    public func append(
        runId: String,
        stepId: String,
        state: DurableAgentState,
        stepOutput: String? = nil,
        contextSnapshot: [String: String]
    ) -> JournalCheckpointEntry {
        let current = entriesByRunId[runId] ?? []
        let entry = JournalCheckpointEntry(
            runId: runId,
            sequenceNumber: current.count + 1,
            stepId: stepId,
            state: state,
            stepOutput: stepOutput,
            contextSnapshot: contextSnapshot
        )
        entriesByRunId[runId, default: []].append(entry)
        return entry
    }

    public func history(forRunId runId: String) -> [JournalCheckpointEntry] {
        entriesByRunId[runId] ?? []
    }

    public func latestCheckpoint(forRunId runId: String) -> JournalCheckpointEntry? {
        entriesByRunId[runId]?.last
    }

    public func completedOutputsByStep(forRunId runId: String) -> [String: String] {
        var result: [String: String] = [:]
        for entry in entriesByRunId[runId] ?? [] {
            if let output = entry.stepOutput, entry.state == .running || entry.state == .completed {
                result[entry.stepId] = output
            }
        }
        return result
    }
}

// MARK: - Durable Agent Step & Runtime Orchestrator

public struct DurableAgentStep: Sendable {
    public let id: String
    public let title: String
    public let requiresApproval: Bool
    public let maxAttempts: Int
    public let action: @Sendable ([String: String]) async throws -> String

    public init(
        id: String,
        title: String,
        requiresApproval: Bool = false,
        maxAttempts: Int = 2,
        action: @escaping @Sendable ([String: String]) async throws -> String
    ) {
        self.id = id
        self.title = title
        self.requiresApproval = requiresApproval
        self.maxAttempts = max(1, maxAttempts)
        self.action = action
    }
}

public struct DurableRunSnapshot: Sendable, Equatable {
    public let runId: String
    public let state: DurableAgentState
    public let currentStepId: String?
    public let completedStepOutputs: [String: String]
    public let context: [String: String]
    public let journalCount: Int

    public init(
        runId: String,
        state: DurableAgentState,
        currentStepId: String?,
        completedStepOutputs: [String: String],
        context: [String: String],
        journalCount: Int
    ) {
        self.runId = runId
        self.state = state
        self.currentStepId = currentStepId
        self.completedStepOutputs = completedStepOutputs
        self.context = context
        self.journalCount = journalCount
    }
}

public actor DurableAgentRuntime {
    public let journal: AgentWriteAheadJournal
    private var approvedStepKeys: Set<String> = []

    public init(journal: AgentWriteAheadJournal = AgentWriteAheadJournal()) {
        self.journal = journal
    }

    public func grantApproval(runId: String, stepId: String) {
        approvedStepKeys.insert("\(runId):\(stepId)")
    }

    public func executeOrResume(
        runId: String,
        steps: [DurableAgentStep],
        initialContext: [String: String] = [:],
        stopAfterStepId: String? = nil
    ) async throws -> DurableRunSnapshot {
        var committedOutputs = await journal.completedOutputsByStep(forRunId: runId)
        var context = initialContext
        if let latest = await journal.latestCheckpoint(forRunId: runId) {
            for (k, v) in latest.contextSnapshot {
                context[k] = v
            }
        }

        for (index, step) in steps.enumerated() {
            // Skip steps already committed in the write-ahead journal (idempotent crash/kill recovery)
            if committedOutputs[step.id] != nil {
                continue
            }

            if step.requiresApproval && !approvedStepKeys.contains("\(runId):\(step.id)") {
                await journal.append(
                    runId: runId,
                    stepId: step.id,
                    state: .awaitingApproval,
                    contextSnapshot: context
                )
                let count = await journal.history(forRunId: runId).count
                return DurableRunSnapshot(
                    runId: runId,
                    state: .awaitingApproval,
                    currentStepId: step.id,
                    completedStepOutputs: committedOutputs,
                    context: context,
                    journalCount: count
                )
            }

            var attempt = 0
            var lastError: (any Error)?
            var output: String?

            while attempt < step.maxAttempts {
                attempt += 1
                do {
                    output = try await step.action(context)
                    break
                } catch {
                    lastError = error
                }
            }

            guard let resolvedOutput = output else {
                await journal.append(
                    runId: runId,
                    stepId: step.id,
                    state: .failed,
                    stepOutput: String(describing: lastError),
                    contextSnapshot: context
                )
                throw lastError!
            }

            committedOutputs[step.id] = resolvedOutput
            context["step.\(step.id)"] = resolvedOutput

            let isLastStep = (index == steps.count - 1)
            let targetState: DurableAgentState = isLastStep ? .completed : .running
            await journal.append(
                runId: runId,
                stepId: step.id,
                state: targetState,
                stepOutput: resolvedOutput,
                contextSnapshot: context
            )

            // Simulate OS background suspension / process kill right after committing this step
            if stopAfterStepId == step.id && !isLastStep {
                await journal.append(
                    runId: runId,
                    stepId: step.id,
                    state: .suspendedByOS,
                    contextSnapshot: context
                )
                let count = await journal.history(forRunId: runId).count
                return DurableRunSnapshot(
                    runId: runId,
                    state: .suspendedByOS,
                    currentStepId: step.id,
                    completedStepOutputs: committedOutputs,
                    context: context,
                    journalCount: count
                )
            }
        }

        let count = await journal.history(forRunId: runId).count
        return DurableRunSnapshot(
            runId: runId,
            state: .completed,
            currentStepId: steps.last?.id,
            completedStepOutputs: committedOutputs,
            context: context,
            journalCount: count
        )
    }
}
