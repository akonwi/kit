import KitClient
import KitConversationUI
import KitPresentation
import SwiftUI

/// A background task's Log tab (ADR 0091): the command, its clock and Stop
/// while it runs or how it ended once it settles, then its log rendered in a
/// process-free `libghostty-vt` grid view, which stays pinned to the end until
/// scrolled away from. One tab per key shows the key's latest run; when the
/// key runs again, the log starts over.
struct TaskLogPane: View {
    @Environment(\.mica) private var theme
    let state: SessionStore
    let key: String
    @State private var follower = TaskLogByteFollower()

    private var task: BackgroundTaskRecord? { state.selected?.latestTask(key: key) }
    private var active: Bool { state.ui.workspace.isVisible(.task(key)) }
    private var followKey: String { "\(state.selectedID)|\(task?.id ?? "")" }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rule()
            log
        }
        .background(theme.surface)
        .onChange(of: active, initial: true) { _, shown in if shown { state.touchTaskTab(key) } }
        .onChange(of: followKey, initial: true) {
            follower.follow(task, session: state.selectedID, client: state.backgroundTaskClient)
        }
        .onDisappear { follower.stop() }
    }

    @ViewBuilder private var header: some View {
        HStack(spacing: 10) {
            Text(task?.command ?? key)
                .font(.kit(size: 12, design: .monospaced)).foregroundStyle(theme.text)
                .lineLimit(1).truncationMode(.tail).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let task {
                if task.running {
                    if let started = task.started {
                        TimelineView(.periodic(from: started, by: 1)) { timeline in
                            Text(BackgroundTaskRecord.clock(timeline.date.timeIntervalSince(started)))
                                .font(.kit(size: 11, design: .monospaced)).foregroundStyle(theme.muted)
                        }
                    }
                    let stopping = state.stoppingTasks.contains(task.id)
                    Button { state.stopTask(task) } label: {
                        HStack(spacing: 4) {
                            IconView(.stop, size: 10)
                            Text(stopping ? "Stopping…" : "Stop")
                        }
                        .font(.kit(size: 11))
                    }
                    .buttonStyle(.plain)
                    .disabled(stopping)
                    .help("Stop \(task.key)")
                    .accessibilityLabel("Stop \(task.key)")
                } else {
                    Text(task.callFacts().joined(separator: " · "))
                        .font(.kit(size: 11, design: .monospaced))
                        .foregroundStyle(task.mark == .failed || task.mark == .timedOut ? theme.danger : theme.muted)
                }
            }
        }
        .padding(.horizontal, 12).frame(height: 32)
    }

    private var log: some View {
        VStack(alignment: .leading, spacing: 0) {
            if follower.clipped {
                note("Earlier output isn’t shown.")
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
            }
            ZStack(alignment: .topLeading) {
                TaskTerminalView(
                    follower: follower,
                    theme: theme,
                    accessibilityLabel: "Task output · \(key)"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if follower.complete && !follower.hasOutput && follower.failure == nil {
                    note("No output")
                        .padding(12)
                }
            }
            if let failure = follower.failure {
                note("Couldn’t read the log: " + failure)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.kit(size: 12)).foregroundStyle(theme.muted)
    }
}
