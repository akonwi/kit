import KitClient
import KitConversationUI
import KitPresentation
import SwiftUI

extension EnvironmentValues {
    /// The session's background tasks, which Start task and result rows
    /// follow, and what their keys and Stop do.
    @Entry var taskLinks: TaskLinks?
}

/// A session's background tasks (ADR 0091) and what their rows do: a key
/// pushes the task's log, and Stop stops a running task.
struct TaskLinks {
    let tasks: [BackgroundTaskRecord]
    let open: (BackgroundTaskRecord) -> Void
    let stop: (BackgroundTaskRecord) -> Void

    func task(_ id: String?) -> BackgroundTaskRecord? {
        guard let id else { return nil }
        return tasks.first { $0.id == id }
    }
}

/// A background task's outcome: one row shaped like a tool call, standing
/// alone between messages. Its key pushes the task's log; long-press
/// copies one line, such as "lint exited 1 after 38s".
struct TaskResultRow: View {
    @Environment(\.taskLinks) private var links
    let id: String
    let task: BackgroundTaskRecord
    @State private var expanded: Bool?
    @State private var selected: String?

    var body: some View {
        let shown = links?.task(task.id) ?? task
        ToolCallBatch(rows: [ToolCallRowModel(taskResult: task, id: id)], expanded: $expanded, selected: $selected,
                      link: { _ in
                          links.map { links in
                              ToolCallChipLink(label: "Open \(task.key)’s log", identifier: "open-task-\(task.key)") { links.open(shown) }
                          }
                      }) { _ in EmptyView() }
            .contextMenu {
                Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = task.summary() }
            }
            .accessibilityIdentifier("task-result-\(task.key)")
    }
}

/// The status strip's chip while tasks run: a spinner and how many, which
/// opens the Tasks sheet.
struct RunningTasksChip: View {
    let count: Int
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 5) {
                KitSpinner().frame(width: 12, height: 12)
                Text(count == 1 ? "1 task" : "\(count) tasks")
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
            }
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(Theme.raised, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.border, lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(count == 1 ? "1 running task" : "\(count) running tasks")
        .accessibilityHint("Shows the tasks")
        .accessibilityIdentifier("running-tasks")
    }
}

/// The session's running tasks: each one's key, command, live time, and
/// Stop. Tapping a row pushes its log full screen.
struct TasksSheet: View {
    let tasks: [BackgroundTaskRecord]
    let stopping: Set<String>
    let stop: (BackgroundTaskRecord) -> Void
    let open: (BackgroundTaskRecord) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Tasks")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Theme.text)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.muted)
                        .frame(width: 32, height: 32)
                        .background(Theme.surface, in: Circle())
                        .overlay(Circle().strokeBorder(Theme.border, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
            .padding(.leading, 4)
            if tasks.isEmpty {
                Text("No tasks are running.")
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.muted)
                    .padding(.leading, 4)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(tasks) { task in
                            row(task)
                            if task.id != tasks.last?.id { Divider().overlay(Theme.border) }
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 24)
        .padding(.bottom, 8)
        .background(Theme.raised)
        .presentationDetents([.medium, .large])
        .presentationBackground(Theme.raised)
        .accessibilityIdentifier("tasks-sheet")
    }

    private func row(_ task: BackgroundTaskRecord) -> some View {
        HStack(spacing: 10) {
            KitSpinner().frame(width: 16)
            Button { open(task) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(task.key)
                        .font(.system(size: 15, design: .monospaced))
                        .foregroundStyle(Theme.text)
                    HStack(spacing: 4) {
                        Text(task.command).lineLimit(1).truncationMode(.tail)
                        if let started = task.started {
                            Text("·")
                            TimelineView(.periodic(from: started, by: 1)) { timeline in
                                Text(BackgroundTaskRecord.clock(timeline.date.timeIntervalSince(started)))
                            }
                        }
                    }
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Theme.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows the log")
            StopButton(stopping: stopping.contains(task.id)) { stop(task) }
                .accessibilityLabel("Stop \(task.key)")
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.muted)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 4)
        .accessibilityIdentifier("task-\(task.key)")
    }
}

/// Stop for a running task, in danger, as in the transcript's rows.
struct StopButton: View {
    let stopping: Bool
    let stop: () -> Void

    var body: some View {
        Button(action: stop) {
            HStack(spacing: 4) {
                Image(systemName: "stop.fill").font(.system(size: 9))
                Text(stopping ? "Stopping…" : "Stop").font(.system(size: 13))
            }
            .foregroundStyle(Theme.danger)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Theme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.border, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .disabled(stopping)
    }
}

/// A task's log, full screen: the key and its state in the bar, with the
/// command and its time beneath, Stop while it runs, and the log pinned to
/// its end until scrolled away from. Another run of the key isn't followed
/// here: this screen is the run it was opened for.
struct TaskLogScreen: View {
    let id: String
    let session: String
    let client: any BackgroundTaskClient
    let tasks: [BackgroundTaskRecord]
    let stopping: Set<String>
    let stop: (BackgroundTaskRecord) -> Void
    @State private var follower = TaskLogFollower()

    private var task: BackgroundTaskRecord? { tasks.first { $0.id == id } }

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                if follower.log.clipped { note("Earlier output isn’t shown.") }
                ForEach(Array(follower.lines.enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : line)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                        .fixedSize()
                }
                if let failure = follower.failure {
                    note("Couldn’t read the log: " + failure)
                } else if follower.complete && follower.lines.isEmpty {
                    note("No output")
                }
            }
            .textSelection(.enabled)
            .padding(16)
            .fillingScrollViewHeight()
        }
        .defaultScrollAnchor(.bottomLeading)
        .defaultScrollAnchor(.bottomLeading, for: .sizeChanges)
        .background(Theme.surface)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { header }
            if let task, task.running {
                ToolbarItem(placement: .topBarTrailing) {
                    StopButton(stopping: stopping.contains(task.id)) { stop(task) }
                        .accessibilityLabel("Stop \(task.key)")
                }
            }
        }
        .task(id: id) { follower.follow(task, session: session, client: client) }
        .onDisappear { follower.stop() }
        .accessibilityIdentifier("task-log")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                if task?.running == true { KitSpinner().frame(width: 12, height: 12) }
                Text(task?.key ?? "Task")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.text)
            }
            HStack(spacing: 4) {
                Text(task?.command ?? "").lineLimit(1).truncationMode(.tail)
                if let task {
                    Text("·")
                    if task.running, let started = task.started {
                        TimelineView(.periodic(from: started, by: 1)) { timeline in
                            Text(BackgroundTaskRecord.clock(timeline.date.timeIntervalSince(started)))
                        }
                    } else {
                        Text(task.callFacts().joined(separator: " · "))
                            .foregroundStyle(task.mark == .failed || task.mark == .timedOut ? Theme.danger : Theme.muted)
                    }
                }
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(Theme.muted)
        }
        .frame(minWidth: 0, idealWidth: 10_000, maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Theme.muted)
    }
}

private extension View {
    /// Lays the view out from the top and at least as tall as the scroll
    /// view it's in, so content shorter than the scroll view starts at its
    /// top even where the scroll view is anchored to its end.
    func fillingScrollViewHeight() -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear.frame(width: 0).containerRelativeFrame(.vertical)
            self
        }
    }
}
