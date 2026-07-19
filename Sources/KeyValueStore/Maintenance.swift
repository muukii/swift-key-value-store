import Foundation
import os

/// Limits one compaction attempt without making partial output authoritative.
///
/// When a limit is reached, KeyValueStore deletes the temporary output and keeps the
/// current table version unchanged. A later ``Database/compact(budget:)`` call
/// starts again from the immutable input tables. This restart model avoids a
/// persisted partial-compaction state that foreground reads would need to merge.
public struct CompactionBudget: Sendable, Equatable {
  /// Approximate input bytes that one attempt may inspect.
  ///
  /// The accounting includes user keys, values, and per-entry overhead. `nil`
  /// permits an unlimited amount. A value of zero interrupts before the first
  /// entry.
  public var maximumInputByteCount: UInt64?

  /// Wall-clock time available to one attempt.
  ///
  /// KeyValueStore checks this limit between input entries and before publishing the
  /// output. A single file-system read cannot be interrupted midway. `nil`
  /// permits unlimited time; zero or a negative duration interrupts promptly.
  public var maximumDuration: Duration?

  /// A budget with no byte or time limit.
  public static let unbounded = CompactionBudget()

  /// Creates a cooperative work budget for one compaction attempt.
  public init(
    maximumInputByteCount: UInt64? = nil,
    maximumDuration: Duration? = nil
  ) {
    self.maximumInputByteCount = maximumInputByteCount
    self.maximumDuration = maximumDuration
  }
}

/// Describes the outcome of one compaction attempt.
public enum CompactionResult: Sendable, Equatable {
  /// The database did not contain enough immutable tables to compact.
  case noWork

  /// A replacement table version was durably published.
  case completed

  /// The temporary output was discarded before the manifest commit began.
  case interrupted
}

/// Describes the cooperative state of the current compaction attempt.
public enum CompactionStatus: Sendable, Equatable {
  /// No compaction is currently executing.
  case idle

  /// A compaction is merging immutable input tables.
  case running

  /// An interruption has been requested and will be observed at a checkpoint.
  case interruptionRequested
}

@usableFromInline
struct CompactionTicket: Sendable, Equatable {
  @usableFromInline let identifier: UInt64
}

@usableFromInline
enum CompactionInterruptionSignal: Error {
  case requested
}

/// Coordinates interruption without sharing the database's foreground lock.
@usableFromInline
final class CompactionControl: @unchecked Sendable {
  @usableFromInline
  struct State: Sendable {
    @usableFromInline var nextIdentifier: UInt64 = 1
    @usableFromInline var activeIdentifier: UInt64?
    @usableFromInline var interruptedIdentifier: UInt64?
  }

  @usableFromInline
  let state = OSAllocatedUnfairLock(initialState: State())

  @usableFromInline
  var status: CompactionStatus {
    state.withLock { state in
      guard let activeIdentifier = state.activeIdentifier else { return .idle }
      return state.interruptedIdentifier == activeIdentifier
        ? .interruptionRequested
        : .running
    }
  }

  @usableFromInline
  func begin() -> CompactionTicket {
    state.withLock { state in
      precondition(state.activeIdentifier == nil, "Compaction attempts must be serialized.")
      let identifier = state.nextIdentifier
      state.nextIdentifier &+= 1
      if state.nextIdentifier == 0 { state.nextIdentifier = 1 }
      state.activeIdentifier = identifier
      state.interruptedIdentifier = nil
      return CompactionTicket(identifier: identifier)
    }
  }

  @usableFromInline
  func requestInterruption() -> Bool {
    state.withLock { state in
      guard let activeIdentifier = state.activeIdentifier else { return false }
      state.interruptedIdentifier = activeIdentifier
      return true
    }
  }

  @usableFromInline
  func shouldInterrupt(_ ticket: CompactionTicket) -> Bool {
    state.withLock { state in
      state.activeIdentifier == ticket.identifier
        && state.interruptedIdentifier == ticket.identifier
    }
  }

  @usableFromInline
  func end(_ ticket: CompactionTicket) {
    state.withLock { state in
      guard state.activeIdentifier == ticket.identifier else { return }
      state.activeIdentifier = nil
      state.interruptedIdentifier = nil
    }
  }
}

/// Tracks the bounded work admitted by one compaction attempt.
@usableFromInline
struct CompactionLimiter {
  @usableFromInline let budget: CompactionBudget
  @usableFromInline let clock: ContinuousClock
  @usableFromInline let startedAt: ContinuousClock.Instant
  @usableFromInline var admittedInputByteCount: UInt64 = 0

  @usableFromInline
  init(budget: CompactionBudget) {
    let clock = ContinuousClock()
    self.budget = budget
    self.clock = clock
    self.startedAt = clock.now
  }

  @usableFromInline
  var reachedTimeLimit: Bool {
    guard let maximumDuration = budget.maximumDuration else { return false }
    return clock.now - startedAt >= maximumDuration
  }

  @usableFromInline
  mutating func admit(_ entry: InternalEntry) -> Bool {
    guard !reachedTimeLimit else { return false }
    let valueByteCount = UInt64(entry.version.value?.count ?? 0)
    let keyByteCount = UInt64(entry.key.count)
    let (keyAndValueByteCount, overflowedPayload) = keyByteCount.addingReportingOverflow(valueByteCount)
    let (entryByteCount, overflowedOverhead) = keyAndValueByteCount.addingReportingOverflow(24)
    guard !overflowedPayload, !overflowedOverhead else { return false }

    if let maximumInputByteCount = budget.maximumInputByteCount {
      guard admittedInputByteCount <= maximumInputByteCount,
            entryByteCount <= maximumInputByteCount - admittedInputByteCount
      else { return false }
    }
    let (newInputByteCount, overflowedTotal) = admittedInputByteCount.addingReportingOverflow(entryByteCount)
    guard !overflowedTotal else { return false }
    admittedInputByteCount = newInputByteCount
    return true
  }
}
