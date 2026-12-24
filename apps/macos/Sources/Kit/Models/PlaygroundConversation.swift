#if DEBUG || KIT_STREAMING_PLAYGROUND
import KitClient

/// A deterministic conversation for exercising transcript arrival and tool groups.
@MainActor
enum PlaygroundConversation {
    static func history(phase: Int) -> [TranscriptMessage] {
        var messages = [
            TranscriptMessage(id: "playground-earlier-user", role: "user",
                              text: "How does the transcript keep my place?", tools: []),
            TranscriptMessage(id: "playground-earlier-assistant", role: "assistant",
                              text: "It follows new content while you are at the bottom, and preserves your position when you scroll away.", tools: []),
            TranscriptMessage(id: "playground-current-user", role: "user",
                              text: "Check how streaming updates and tool activity appear together.", tools: []),
        ]

        if phase >= 1 {
            messages.append(TranscriptMessage(id: "playground-progress-1", role: "assistant",
                                              text: "I'll inspect the transcript and the tool group before summarizing the behavior.", tools: []))
        }
        if phase >= 2 {
            let completed = phase >= 3
            let tools = [
                ToolActivity(id: "playground-read-transcript", name: "read", summary: "NativeTranscript.swift",
                             output: "Transcript rows preserve their identity across updates.", failed: false, status: "Completed"),
                ToolActivity(id: "playground-read-tools", name: "read", summary: "ToolActivityView.swift",
                             output: completed ? "Tool calls are presented together in a group." : "",
                             failed: false, status: completed ? "Completed" : "Running…"),
            ]
            messages.append(TranscriptMessage(id: "playground-tools", role: "tools", text: "", tools: tools))
        }
        if phase >= 3 {
            messages.append(TranscriptMessage(id: "playground-progress-2", role: "assistant",
                                              text: "The tool group is complete. I'll bring the findings together in the final response.", tools: []))
        }
        return messages
    }
}
#endif
