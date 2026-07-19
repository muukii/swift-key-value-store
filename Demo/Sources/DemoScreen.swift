import Combine
import SwiftUI
import UIKit

/// Presents every operation needed to inspect MobileKV persistence interactively.
struct DemoScreen: View {
  @Environment(\.scenePhase) private var scenePhase

  let model: DemoModel

  var body: some View {
    @Bindable var bindings = model

    NavigationStack {
      List {
        StoreStatusSection(
          isDatabaseOpen: model.isDatabaseOpen,
          isBusy: model.isBusy,
          activeOperation: model.activeOperation,
          lastOperation: model.lastOperation,
          lastLatencyMilliseconds: model.lastLatencyMilliseconds,
          lastAffectedCount: model.lastAffectedCount,
          visibleEntryCount: model.entries.count,
          errorMessage: model.errorMessage
        )
        EngineMetricsSection(
          metrics: model.metrics,
          lastCompactionOutcome: model.lastCompactionOutcome,
          isBusy: model.isBusy,
          onRefresh: { model.refreshMetrics() }
        )
        MutationSection(
          key: $bindings.keyText,
          value: $bindings.valueText,
          isBusy: model.isBusy,
          onPut: { model.put() },
          onDelete: { model.delete() }
        )
        EngineMaintenanceSection(
          isBusy: model.isBusy,
          activeOperation: model.activeOperation,
          onFlush: { model.flush() },
          onCompact: { model.compact() },
          onReleaseCachedBlocks: { model.releaseCachedBlocks() },
          onRequestCompactionInterruption: {
            model.requestCompactionInterruption()
          }
        )
        RangeRecoverySection(
          scanPrefix: $bindings.scanPrefix,
          isBusy: model.isBusy,
          onSeed: { model.seed() },
          onRangeScan: { model.rangeScan() },
          onCloseAndReopen: { model.closeAndReopen() },
          onReset: { model.reset() }
        )
        RangeResultsSection(entries: model.entries)
      }
      .navigationTitle("MobileKV Demo")
      .navigationBarTitleDisplayMode(.inline)
    }
    .task {
      model.prepare()
    }
    .onChange(of: scenePhase) { _, newPhase in
      switch newPhase {
      case .active:
        model.sceneBecameActive()
      case .background:
        model.prepareForBackground()
      case .inactive:
        break
      @unknown default:
        break
      }
    }
    .onReceive(
      NotificationCenter.default.publisher(
        for: UIApplication.didReceiveMemoryWarningNotification
      )
    ) { _ in
      model.handleMemoryPressure()
    }
  }
}

/// Displays connection state and the most recently completed operation.
private struct StoreStatusSection: View {
  let isDatabaseOpen: Bool
  let isBusy: Bool
  let activeOperation: DemoOperation?
  let lastOperation: DemoOperation?
  let lastLatencyMilliseconds: Double?
  let lastAffectedCount: Int
  let visibleEntryCount: Int
  let errorMessage: String?

  var body: some View {
    Section("Store") {
      LabeledContent("Connection") {
        if isBusy, let activeOperation {
          HStack(spacing: 8) {
            ProgressView()
            DemoOperationLabel(operation: activeOperation)
          }
        } else if isDatabaseOpen {
          Label("Open", systemImage: "checkmark.circle.fill")
            .foregroundStyle(.green)
        } else {
          Label("Closed", systemImage: "xmark.circle")
            .foregroundStyle(.secondary)
        }
      }

      LabeledContent("Last Operation") {
        if let lastOperation {
          DemoOperationLabel(operation: lastOperation)
        } else {
          Text("None")
            .foregroundStyle(.secondary)
        }
      }

      LabeledContent("Latency") {
        if let lastLatencyMilliseconds {
          Text(
            "\(lastLatencyMilliseconds, format: .number.precision(.fractionLength(2))) ms"
          )
          .monospacedDigit()
        } else {
          Text("—")
            .foregroundStyle(.secondary)
        }
      }

      LabeledContent("Affected") {
        Text(lastAffectedCount, format: .number)
          .monospacedDigit()
      }

      LabeledContent("Visible Rows") {
        Text(visibleEntryCount, format: .number)
          .monospacedDigit()
      }

      if let errorMessage {
        Text("Error: \(errorMessage)")
          .font(.footnote)
          .foregroundStyle(.red)
          .textSelection(.enabled)
      }
    }
  }
}

/// Displays memory, WAL, SST, sequence, and block-cache accounting.
private struct EngineMetricsSection: View {
  let metrics: DemoDatabaseMetrics?
  let lastCompactionOutcome: DemoCompactionOutcome?
  let isBusy: Bool
  let onRefresh: @MainActor @Sendable () -> Void

  var body: some View {
    Section {
      if let metrics {
        LabeledContent("Latest Sequence") {
          Text(metrics.latestSequence, format: .number)
            .monospacedDigit()
        }

        LabeledContent("Mutable Table") {
          Text(
            Int64(metrics.mutableTableByteCount),
            format: .byteCount(style: .memory)
          )
          .monospacedDigit()
        }

        LabeledContent("SST Files") {
          Text(metrics.tableCount, format: .number)
            .monospacedDigit()
        }

        LabeledContent("SST Bytes") {
          Text(
            Int64(clamping: metrics.tableByteCount),
            format: .byteCount(style: .file)
          )
          .monospacedDigit()
        }

        LabeledContent("Active WALs") {
          Text(metrics.activeWALCount, format: .number)
            .monospacedDigit()
        }

        LabeledContent("Block Cache") {
          Text(
            Int64(metrics.blockCacheByteCount),
            format: .byteCount(style: .memory)
          )
          .monospacedDigit()
        }

        LabeledContent("Cache Hits / Misses") {
          Text("\(metrics.blockCacheHits) / \(metrics.blockCacheMisses)")
            .monospacedDigit()
        }

        LabeledContent("Cache Hit Rate") {
          if let hitRate = metrics.blockCacheHitRate {
            Text(
              hitRate,
              format: .percent.precision(.fractionLength(1))
            )
            .monospacedDigit()
          } else {
            Text("No lookups")
              .foregroundStyle(.secondary)
          }
        }

        LabeledContent("Oldest Snapshot") {
          if let sequence = metrics.oldestSnapshotSequence {
            Text(sequence, format: .number)
              .monospacedDigit()
          } else {
            Text("None")
              .foregroundStyle(.secondary)
          }
        }

        LabeledContent("Compaction State") {
          DemoCompactionStateLabel(state: metrics.compactionState)
        }

        LabeledContent("Last Compaction") {
          if let lastCompactionOutcome {
            DemoCompactionOutcomeLabel(outcome: lastCompactionOutcome)
          } else {
            Text("None")
              .foregroundStyle(.secondary)
          }
        }
      } else {
        Text("Open the database to read engine metrics.")
          .foregroundStyle(.secondary)
      }

      Button {
        onRefresh()
      } label: {
        Label("Refresh Metrics", systemImage: "gauge.with.dots.needle.67percent")
      }
      .disabled(isBusy)
    } header: {
      Text("Engine Metrics")
    }
  }
}

/// Provides point put and delete controls for UTF-8 demo keys.
private struct MutationSection: View {
  @Binding var key: String
  @Binding var value: String
  let isBusy: Bool
  let onPut: @MainActor @Sendable () -> Void
  let onDelete: @MainActor @Sendable () -> Void

  var body: some View {
    Section("Point Mutation") {
      TextField("Key", text: $key)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()

      TextField("Value", text: $value, axis: .vertical)
        .lineLimit(2...4)

      HStack {
        Button {
          onPut()
        } label: {
          Label("Put", systemImage: "square.and.arrow.down")
        }
        .buttonStyle(.borderedProminent)

        Button(role: .destructive) {
          onDelete()
        } label: {
          Label("Delete", systemImage: "trash")
        }
        .buttonStyle(.bordered)
      }
      .disabled(isBusy || key.isEmpty)
    }
  }
}

/// Exposes explicit SST maintenance and bounded cache eviction controls.
private struct EngineMaintenanceSection: View {
  let isBusy: Bool
  let activeOperation: DemoOperation?
  let onFlush: @MainActor @Sendable () -> Void
  let onCompact: @MainActor @Sendable () -> Void
  let onReleaseCachedBlocks: @MainActor @Sendable () -> Void
  let onRequestCompactionInterruption: @MainActor @Sendable () -> Void

  private var canRequestCompactionInterruption: Bool {
    switch activeOperation {
    case .some(.compact):
      true
    default:
      false
    }
  }

  var body: some View {
    Section {
      Button {
        onFlush()
      } label: {
        Label("Flush to SST", systemImage: "arrow.down.doc")
      }
      .disabled(isBusy)

      Button {
        onCompact()
      } label: {
        Label("Compact SSTs (2 s budget)", systemImage: "rectangle.3.group")
      }
      .disabled(isBusy)

      Button {
        onReleaseCachedBlocks()
      } label: {
        Label("Release Block Cache", systemImage: "memorychip")
      }
      .disabled(isBusy)

      Button {
        onRequestCompactionInterruption()
      } label: {
        Label("Interrupt Compaction", systemImage: "stop.circle")
      }
      .disabled(!canRequestCompactionInterruption)
    } header: {
      Text("Engine Maintenance")
    } footer: {
      Text(
        "Manual compaction has a two-second budget. Background and memory-pressure events interrupt compaction and release raw blocks."
      )
    }
  }
}

/// Provides prefix scanning, persistence recovery, sample data, and destructive reset controls.
private struct RangeRecoverySection: View {
  @Binding var scanPrefix: String
  let isBusy: Bool
  let onSeed: @MainActor @Sendable () -> Void
  let onRangeScan: @MainActor @Sendable () -> Void
  let onCloseAndReopen: @MainActor @Sendable () -> Void
  let onReset: @MainActor @Sendable () -> Void

  @State private var isResetConfirmationPresented = false

  var body: some View {
    Section("Range & Recovery") {
      TextField("Scan Prefix", text: $scanPrefix)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()

      Button {
        onRangeScan()
      } label: {
        Label("Range Scan", systemImage: "text.magnifyingglass")
      }

      Button {
        onSeed()
      } label: {
        Label("Seed 1,000 Entries", systemImage: "shippingbox")
      }

      Button {
        onCloseAndReopen()
      } label: {
        Label("Close & Reopen", systemImage: "arrow.clockwise")
      }

      Button(role: .destructive) {
        isResetConfirmationPresented = true
      } label: {
        Label("Reset Store", systemImage: "trash.slash")
      }
      .confirmationDialog(
        "Reset the demo store?",
        isPresented: $isResetConfirmationPresented,
        titleVisibility: .visible
      ) {
        Button("Reset Store", role: .destructive) {
          onReset()
        }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("This permanently removes every key in the demo database.")
      }
    }
    .disabled(isBusy)
  }
}

/// Displays the bounded result of the most recent prefix scan.
private struct RangeResultsSection: View {
  let entries: [DemoEntry]

  var body: some View {
    Section {
      if entries.isEmpty {
        Text("No matching entries")
          .foregroundStyle(.secondary)
      } else {
        ForEach(entries) { entry in
          DemoEntryRow(key: entry.key, value: entry.value)
        }
      }
    } header: {
      Text("Range Results")
    } footer: {
      Text("The demo shows at most 100 bytewise-ordered entries.")
    }
  }
}

/// Displays one UTF-8 projection while preserving database key identity in the parent list.
private struct DemoEntryRow: View {
  let key: String
  let value: String

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(key)
        .font(.body.monospaced())
        .textSelection(.enabled)

      Text(value)
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(2)
        .textSelection(.enabled)
    }
  }
}

/// Maps live compaction state to localized user-facing text.
private struct DemoCompactionStateLabel: View {
  let state: DemoCompactionState

  var body: some View {
    switch state {
    case .idle:
      Text("Idle")
    case .running:
      Text("Running")
    case .interruptionRequested:
      Text("Stopping")
    }
  }
}

/// Maps a completed compaction attempt to localized user-facing text.
private struct DemoCompactionOutcomeLabel: View {
  let outcome: DemoCompactionOutcome

  var body: some View {
    switch outcome {
    case .noWork:
      Text("No Work")
    case .completed:
      Text("Completed")
    case .interrupted:
      Text("Interrupted")
    }
  }
}

/// Maps operation identity to localized user-facing text.
private struct DemoOperationLabel: View {
  let operation: DemoOperation

  var body: some View {
    switch operation {
    case .open:
      Text("Open")
    case .seed:
      Text("Seed")
    case .reset:
      Text("Reset")
    case .put:
      Text("Put")
    case .delete:
      Text("Delete")
    case .rangeScan:
      Text("Range Scan")
    case .flush:
      Text("Flush")
    case .compact:
      Text("Compact")
    case .refreshMetrics:
      Text("Refresh Metrics")
    case .releaseCachedBlocks:
      Text("Release Block Cache")
    case .requestCompactionInterruption:
      Text("Request Compaction Stop")
    case .backgroundTransition:
      Text("Background Cache Release")
    case .memoryPressure:
      Text("Memory-Pressure Cache Release")
    case .closeAndReopen:
      Text("Close & Reopen")
    }
  }
}
