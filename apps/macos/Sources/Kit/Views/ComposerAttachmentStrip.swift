import KitConversationUI
import KitPresentation
import SwiftUI

struct ComposerAttachmentStrip: View {
    @Bindable var state: SessionStore
    var body: some View {
        let uploads = state.ui.uploads
        if let error = uploads.error {
            HStack { Text(error); Button("Dismiss") { uploads.error = nil } }.font(.kit(size: 12)).padding(12)
        }
        if !uploads.items.isEmpty {
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(uploads.items) { item in
                        ComposerAttachmentView(tile: ComposerAttachmentTile(item), imageRejectedBy: state.imageRejectingModel,
                                               retry: retry(item.id)) { uploads.remove(item.id) }
                    }
                }.padding(12)
            }.scrollIndicators(.never).background(HorizontalWheelScrolling())
            Rule()
        }
    }

    /// Uploads an item again, while the session has a client to send it with.
    private func retry(_ id: UUID) -> (() -> Void)? {
        guard let client = state.composerClient else { return nil }
        let uploads = state.ui.uploads, state = state
        return { uploads.retry(id, client: client, session: state.selectedID) }
    }
}

struct RestoredAttachmentStrip: View {
    @Bindable var state: SessionStore
    @State private var metadata: [String: WireAttachmentInfo] = [:]
    @State private var missing: Set<String> = []
    @State private var error: String?
    var body: some View {
        if !state.ui.serverAttachmentIDs.isEmpty {
            VStack(alignment: .leading) {
                ForEach(state.ui.serverAttachmentIDs, id: \.self) { id in
                    HStack {
                        Label { Text(metadata[id]?.filename ?? (missing.contains(id) ? "Attachment unavailable" : "Loading attachment…")) } icon: { IconView(.paperclip, size: 12) }
                        Button { state.ui.serverAttachmentIDs.removeAll { $0 == id } } label: { IconView(.x, size: 10) }
                            .buttonStyle(.plain).accessibilityLabel("Remove \(metadata[id]?.filename ?? "attachment")")
                    }
                }
                if let error { Text(error); Button("Retry") { Task { await load() } } }
            }.font(.kit(size: 12)).padding(12)
                .task(id: state.ui.serverAttachmentIDs) { await load() }
        }
    }
    private func load() async {
        guard let client = state.composerClient else { return }
        let session = state.selectedID, ids = state.ui.serverAttachmentIDs
        do {
            let result = try await client.resolveAttachments(session, ids: Array(Set(ids)))
            try Task.checkCancellation()
            guard session == state.selectedID else { return }
            metadata = Dictionary(uniqueKeysWithValues: (result.attachments ?? []).map { ($0.id, $0) })
            missing = Set(result.missingAttachmentIds ?? []); error = nil
        } catch is CancellationError {} catch { self.error = error.localizedDescription }
    }
}
