import Foundation

/// Reversible step in a Saga transaction that knows how to compensate on downstream failure.
public struct CompensatingSagaStep: Sendable {
    public let id: String
    public let forwardAction: @Sendable () async throws -> String
    public let compensateAction: @Sendable () async -> String

    public init(
        id: String,
        forwardAction: @escaping @Sendable () async throws -> String,
        compensateAction: @escaping @Sendable () async -> String
    ) {
        self.id = id
        self.forwardAction = forwardAction
        self.compensateAction = compensateAction
    }
}

public struct SagaExecutionOutcome: Sendable, Equatable {
    public let succeeded: Bool
    public let completedStepIds: [String]
    public let compensatedStepIds: [String]
    public let compensationLogs: [String]
}

/// Runs multi-step mobile mutations with automatic reverse-order Saga compensation on failure.
public struct SagaCompensationCoordinator: Sendable {
    public init() {}

    public func execute(_ steps: [CompensatingSagaStep]) async -> SagaExecutionOutcome {
        var executed: [CompensatingSagaStep] = []
        for step in steps {
            do {
                _ = try await step.forwardAction()
                executed.append(step)
            } catch {
                var compensatedIds: [String] = []
                var logs: [String] = []
                for done in executed.reversed() {
                    let log = await done.compensateAction()
                    compensatedIds.append(done.id)
                    logs.append(log)
                }
                return SagaExecutionOutcome(
                    succeeded: false,
                    completedStepIds: executed.map(\.id),
                    compensatedStepIds: compensatedIds,
                    compensationLogs: logs
                )
            }
        }
        return SagaExecutionOutcome(
            succeeded: true,
            completedStepIds: executed.map(\.id),
            compensatedStepIds: [],
            compensationLogs: []
        )
    }
}

/// Time-travel state debugger that forks a run's `JournalCheckpointEntry` history at an arbitrary
/// historical sequence number and injects counterfactual context so developers can replay and inspect alternative branches.
public struct TimeTravelJournalDebugger: Sendable {
    public init() {}

    public func forkHistory(
        from history: [JournalCheckpointEntry],
        newRunId: String,
        upToSequenceNumber: Int,
        counterfactualOverrideKey: String,
        counterfactualOverrideValue: String
    ) -> [JournalCheckpointEntry] {
        let sliced = history.filter { $0.sequenceNumber <= upToSequenceNumber }
        return sliced.map { entry in
            var updatedCtx = entry.contextSnapshot
            if entry.sequenceNumber == upToSequenceNumber {
                updatedCtx[counterfactualOverrideKey] = counterfactualOverrideValue
            }
            return JournalCheckpointEntry(
                runId: newRunId,
                sequenceNumber: entry.sequenceNumber,
                stepId: entry.stepId,
                state: entry.state,
                stepOutput: entry.stepOutput,
                contextSnapshot: updatedCtx
            )
        }
    }
}
