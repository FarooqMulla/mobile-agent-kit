# MobileAgentKit (`mobile-agent-kit`)

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE) ![Swift 6](https://img.shields.io/badge/Swift-6-orange.svg) ![Kotlin 2.0](https://img.shields.io/badge/Kotlin-2.0-purple.svg) ![Platforms](https://img.shields.io/badge/platforms-iOS%20%7C%20Android-lightgrey.svg)

> **Durable, Checkpointed Mobile Agent Runtime for iOS (Swift 6) & Android (Kotlin):**  
> Models multi-step mobile agent execution as an append-only Write-Ahead Journal with 64-bit FNV-1a integrity verification, idempotent step replay across OS suspensions/kills, human-in-the-loop pause points, reverse-order compensating Saga rollbacks, and counterfactual time-travel debugging.

> **Status: reference implementation (v0.1.0).** The core logic is plain Swift (Foundation) and plain Kotlin (JVM) with unit tests. Platform integrations such as durable on-disk storage for the journal and the OS suspension and termination signals are modeled as types and simulated in the tests; your app connects them to the real system APIs.
>
> **Free and open source:** released under the [MIT License](LICENSE), so you can use it in personal and commercial apps.

---

## Why Mobile Needs a Durable State-Machine Agent Runtime

Desktop/server agent frameworks (`LangGraph`, `AutoGen`, `Semantic Kernel`) assume persistent RAM and long-lived sockets. On iOS and Android, an agent run can be interrupted at any millisecond by:
- App switching or screen lock
- OS memory pressure (`jetsam` on iOS / `LowMemoryKiller` on Android)
- Waiting minutes or hours for human approval on a mutating step

If an agent restarts from step 1 after an interruption, it **re-executes side-effecting steps** (re-creating calendar events, sending duplicate messages, burning LLM tokens). `MobileAgentKit` guarantees **exactly-once step progression** via a write-ahead checkpoint journal (`AgentWriteAheadJournal`).

---

## How & Why This Is Useful for Mobile (iOS & Android)

| Mobile Constraint / Challenge | What Happens with Standard Agent Loops | How `mobile-agent-kit` Solves It on iOS & Android |
| :--- | :--- | :--- |
| **Sudden OS Process Termination** (`jetsam` / `LowMemoryKiller` / swipe-away) | Restarting the agent from scratch re-runs side-effecting steps (duplicate calendar invites, duplicate messages, wasted LLM tokens). | `AgentWriteAheadJournal` commits each step output with an FNV-1a integrity checksum; on restart, `executeOrResume()` skips already committed steps (`step1Counter == 1`). |
| **Async Human Approval Delays** (User approves a push notification 20 minutes later) | In-memory agent state is lost while waiting for user input. | Persists `AWAITING_APPROVAL` checkpoint in the WAL and resumes seamlessly from the exact paused step once `grantApproval()` is called. |
| **Partial Failure in Multi-Step Mutations** (Step 3 fails after Steps 1 & 2 mutated local state) | Leaves orphaned calendar holds or half-applied device mutations. | `SagaCompensationCoordinator` runs reverse-order compensating actions (`Step 2 -> Step 1`) to cleanly roll back mobile state. |
| **Hard-to-Reproduce Mobile Agent Bugs** | Developers cannot replay what an agent did on a tester's phone 5 steps ago. | `TimeTravelJournalDebugger` forks a run's WAL history at any `sequenceNumber` and injects counterfactual context to test alternative branches. |

### Real-World Mobile Use Cases
- **Multi-System Meeting & Travel Booking:** Reserves a calendar slot (Step 1), holds a conference room (Step 2), and sends invites (Step 3)—rolling back Steps 2 and 1 automatically via `SagaCompensationCoordinator` if Step 3 fails.
- **Crash-Proof Background Digest Pipeline:** Survives repeated iOS/Android background suspensions without ever re-fetching or re-summarizing completed steps.

---

## 1. End-to-End Flow Diagram

```mermaid
%%{init: {'flowchart': {'curve': 'basis', 'nodeSpacing': 38, 'rankSpacing': 46}, 'theme': 'base', 'themeVariables': {'fontFamily': 'system-ui, -apple-system, sans-serif', 'lineColor': '#64748b'}}}%%
flowchart TD
    classDef entry fill:#0f172a,stroke:#38bdf8,stroke-width:2.5px,color:#f8fafc,rx:20,ry:20;
    classDef process fill:#1e293b,stroke:#818cf8,stroke-width:2px,color:#f8fafc,rx:14,ry:14;
    classDef guard fill:#1e1b4b,stroke:#f59e0b,stroke-width:2px,color:#fef3c7,rx:14,ry:14;
    classDef error fill:#3f1d2e,stroke:#f43f5e,stroke-width:2px,color:#ffe4e6,rx:14,ry:14;
    classDef success fill:#064e3b,stroke:#10b981,stroke-width:2.5px,color:#ecfdf5,rx:20,ry:20;

    Start(["📱 executeOrResume(runId, steps)"]):::entry ==> ReadWAL("📖 Read AgentWriteAheadJournal<br/>Verify 64-Bit FNV-1a Checksums<br/>Restore Committed Outputs & Context"):::process
    ReadWAL ==> NextStep{"Next Step in Pipeline?"}:::guard

    NextStep ==>|"Already Committed in WAL"| Skip("⏭️ Skip Step (Zero Duplicate Side-Effects)"):::process
    Skip ==> NextStep

    NextStep ==>|"requiresApproval && !approved"| PauseApproval(["⏸️ Append AWAITING_APPROVAL to WAL<br/>Return DurableRunSnapshot to UI"]):::guard
    NextStep ==>|"Execute Step (1..maxAttempts)"| RunAction("⚙️ Invoke step.action(context)"):::process

    RunAction -.->|"Transient Error (&lt; maxAttempts)"| RunAction
    RunAction -.->|"Permanent Step Failure"| Saga(["🔄 SagaCompensationCoordinator<br/>Run Reverse-Order Compensations (LIFO)"]):::error
    RunAction ==>|"Step Succeeded"| CommitWAL("💾 Append RUNNING / COMPLETED + FNV-1a Checksum"):::process

    CommitWAL -.->|"OS Expiration Signal"| Suspend(["🌙 Append SUSPENDED_BY_OS to WAL<br/>Return Snapshot Before Watchdog Kill"]):::guard
    CommitWAL ==>|"More Steps Remaining"| NextStep
    CommitWAL ==>|"Final Step Committed"| Done(["✅ Return COMPLETED DurableRunSnapshot"]):::success

    subgraph TimeTravel["🕰️ Counterfactual Debugging (TimeTravelJournalDebugger)"]
        CommitWAL -.->|"forkHistory(upToSequenceNumber)"| Fork("🔀 Inject Counterfactual Context Key/Value<br/>Replay Alternative Agent Branch"):::process
    end
```

---

## 2. Chronological Sequence Diagram

```mermaid
sequenceDiagram
    autonumber
    actor User as Mobile User / OS
    participant Runtime as DurableAgentRuntime
    participant WAL as AgentWriteAheadJournal (FNV-1a)
    participant Saga as SagaCompensationCoordinator
    participant Debug as TimeTravelJournalDebugger

    User->>Runtime: executeOrResume(runId="run-900", steps=[fetch, draft, send], stopAfter="fetch")
    Runtime->>Runtime: Execute Step 1 ("fetch-inbox") -> "inbox_batch_1"
    Runtime->>WAL: append(seq=1, step="fetch-inbox", state=RUNNING, checksum="a81f...")
    OS->>Runtime: OS Background Expiration Signal!
    Runtime->>WAL: append(seq=2, step="fetch-inbox", state=SUSPENDED_BY_OS)
    Runtime-->>User: Snapshot(state=SUSPENDED_BY_OS)

    Note over User,Runtime: App relaunches later -> Resume same runId="run-900"
    User->>Runtime: executeOrResume(runId="run-900", steps=[fetch, draft, send])
    Runtime->>WAL: completedOutputsByStep("run-900") -> ["fetch-inbox": "inbox_batch_1"]
    Note right of Runtime: Step 1 ("fetch-inbox") is SKIPPED (idempotent!)
    Runtime->>Runtime: Execute Step 2 ("draft-summary") -> "digest_from_inbox_batch_1"
    Runtime->>WAL: append(seq=3, step="draft-summary", state=RUNNING)
    Runtime->>WAL: append(seq=4, step="send-reply", state=AWAITING_APPROVAL)
    Runtime-->>User: Snapshot(state=AWAITING_APPROVAL, currentStep="send-reply")

    User->>Runtime: grantApproval(runId="run-900", stepId="send-reply")
    User->>Runtime: executeOrResume(runId="run-900", steps=[fetch, draft, send])
    Runtime->>Runtime: Execute Step 3 ("send-reply")
    Runtime->>WAL: append(seq=5, step="send-reply", state=COMPLETED)
    Runtime-->>User: Snapshot(state=COMPLETED)

    opt Saga Rollback on Multi-Step Mutation Failure
        User->>Saga: execute([reserveSlot, holdRoom, failingSendInvite])
        Saga->>Saga: Step 3 fails -> Compensate holdRoom, then reserveSlot (Reverse Order!)
    end

    opt Time-Travel Counterfactual Replay
        User->>Debug: forkHistory(origHistory, newRunId="fork-1", upToSeq=1, override="k1=alt")
        Debug-->>User: Forked Checkpoints with Recomputed FNV-1a Integrity Hashes
    end
```

---

## 3. Video Walkthrough & Visualization Explanation

![MobileAgentKit Animated Walkthrough](assets/walkthrough.gif)

> 🎬 **Full HD Video Format:** [▶️ Watch / Download `assets/walkthrough.mp4` (1280×720 H.264 Video)](assets/walkthrough.mp4)

### Stage-by-Stage Video Walkthrough
1. **Stage 1 — Write-Ahead Checkpointing (`AgentWriteAheadJournal`):** Executes Step 1 (`fetch-inbox`) and commits its output and merged context dictionary to the WAL with a deterministic 64-bit FNV-1a integrity hash before the OS suspends the process.
2. **Stage 2 — Idempotent Crash/Suspension Recovery (`DurableAgentRuntime`):** When the app relaunches and resumes `run-900`, `executeOrResume()` sees Step 1 is already committed in the WAL, skips re-running it (`step1Counter == 1`), and executes Step 2 (`draft-summary`).
3. **Stage 3 — Durable Approval Pause & Resume (`AWAITING_APPROVAL`):** Pauses cleanly at Step 3 (`send-reply`), persists the waiting state to the WAL, and completes Step 3 once `grantApproval()` is invoked.
4. **Stage 4 — Reverse-Order Compensating Saga Rollback (`SagaCompensationCoordinator`):** When a multi-step device mutation fails at Step 3 (`send-invite`), automatically runs compensating actions in LIFO order (`released-room`, then `unreserved-calendar-slot`).
5. **Stage 5 — Counterfactual Time-Travel Fork (`TimeTravelJournalDebugger`):** Slices any historical run at `upToSequenceNumber`, injects a counterfactual context override, and recomputes FNV-1a integrity hashes to replay alternative branches.

---

## Repository Structure

```text
mobile-agent-kit/
├── README.md
├── Package.swift                                    # Swift Package Manager manifest (sources live in ios/)
├── .gitignore
├── validate.sh                                          # Runs both iOS & Android test suites
├── ios/
│   ├── Package.swift                                    # Swift 6.0 Package (iOS 17+ / macOS 14+)
│   ├── Sources/MobileAgentKit/
│   │   ├── MobileAgentKit.swift                         # Durable Runtime + FNV-1a Write-Ahead Journal
│   │   └── DAGAndSagaTimeTravel.swift                   # Reverse-Order Saga Compensation + Time-Travel Debugger
│   └── Tests/MobileAgentKitTests/
│       └── MobileAgentKitTests.swift                    # Swift Testing (@Test) suite
└── android/
    ├── settings.gradle.kts
    ├── build.gradle.kts                                 # Kotlin 2.0.21 + JUnit 5
    ├── gradlew
    ├── src/main/kotlin/dev/mobileagents/agentkit/
    │   ├── MobileAgentKit.kt                            # Durable Runtime + FNV-1a Write-Ahead Journal
    │   └── DAGAndSagaTimeTravel.kt                      # Reverse-Order Saga Compensation + Time-Travel Debugger
    └── src/test/kotlin/dev/mobileagents/agentkit/
        └── MobileAgentKitTest.kt                        # Kotlin unit test suite
```

---

## Installation

### iOS (Swift Package Manager)

In Xcode, choose **File > Add Package Dependencies** and enter `https://github.com/FarooqMulla/mobile-agent-kit.git`, or add it to `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/FarooqMulla/mobile-agent-kit.git", branch: "main")
],
targets: [
    .target(name: "YourApp", dependencies: [
        .product(name: "MobileAgentKit", package: "mobile-agent-kit")
    ])
]
```

### Android (Gradle)

The Kotlin module is a plain JVM library, so any Android or Kotlin project can use it. Until it is published to a Maven repository, clone this repo next to your project and include it as a composite build:

```kotlin
// settings.gradle.kts
includeBuild("../mobile-agent-kit/android")

// app/build.gradle.kts
dependencies {
    implementation("dev.mobileagents:mobile-agent-kit:0.1.0")
}
```

---

## Quick Start

### iOS (Swift)

```swift
import MobileAgentKit

let runtime = DurableAgentRuntime()
let steps = [
    DurableAgentStep(id: "fetch-inbox", title: "Fetch unread emails") { _ in "inbox_batch_1" },
    DurableAgentStep(id: "draft-summary", title: "Draft executive digest") { ctx in
        "digest_from_\(ctx["step.fetch-inbox"] ?? "")"
    },
    DurableAgentStep(id: "send-reply", title: "Send approved digest", requiresApproval: true) { ctx in
        "sent_\(ctx["step.draft-summary"] ?? "")"
    }
]

// Pauses automatically at "send-reply" without losing prior step outputs
let paused = try await runtime.executeOrResume(runId: "run-900", steps: steps)

// User approves -> resumes from step 3 without re-running steps 1 or 2
await runtime.grantApproval(runId: "run-900", stepId: "send-reply")
let completed = try await runtime.executeOrResume(runId: "run-900", steps: steps)
```

### Android (Kotlin)

```kotlin
import dev.mobileagents.agentkit.*

val runtime = DurableAgentRuntime()
val steps = listOf(
    DurableAgentStep(id = "fetch-inbox", title = "Fetch unread emails") { "inbox_batch_1" },
    DurableAgentStep(id = "draft-summary", title = "Draft executive digest") { ctx ->
        "digest_from_${ctx["step.fetch-inbox"] ?: ""}"
    },
    DurableAgentStep(id = "send-reply", title = "Send approved digest", requiresApproval = true) { ctx ->
        "sent_${ctx["step.draft-summary"] ?: ""}"
    }
)

val paused = runtime.executeOrResume(runId = "run-900", steps = steps)
runtime.grantApproval(runId = "run-900", stepId = "send-reply")
val completed = runtime.executeOrResume(runId = "run-900", steps = steps)
```

---

## Validation

Run the unified validation script from the repository root:

```bash
./validate.sh
```

- **iOS:** `cd ios && xcrun swift test`
- **Android:** `cd android && ./gradlew test`

---

## License

This project is free and open source under the [MIT License](LICENSE). You may use, copy, modify, merge, publish, distribute, sublicense and sell copies of the software, including in commercial apps, as long as the copyright notice and license text are kept. The software is provided "as is", without warranty of any kind.

## Contributing

Issues and pull requests are welcome. Please run `./validate.sh` before opening a pull request so both the Swift and Kotlin test suites pass.
