import CoreGraphics
import Foundation
import SwiftUI

/// One file attached to a draft, as the composer shows it while it uploads
/// and once it has.
public struct ComposerAttachmentTile: Identifiable {
    public var id: String
    public var filename: String
    /// A thumbnail of an image.
    public var preview: CGImage?
    /// Whether it's still uploading.
    public var busy: Bool
    /// Why it didn't upload.
    public var error: String?
    /// Whether a failed upload can be tried again.
    public var canRetry: Bool
    public var isImage: Bool
    public var isVideo: Bool
    /// Its size, formatted, such as "24 KB".
    public var size: String?
    /// On iOS, what the tile says in place of its state, such as for a file
    /// attached to an earlier message.
    public var note: String?

    public init(id: String, filename: String, preview: CGImage? = nil, busy: Bool = false, error: String? = nil,
                canRetry: Bool = false, isImage: Bool = false, isVideo: Bool = false, size: String? = nil,
                note: String? = nil) {
        self.id = id
        self.filename = filename
        self.preview = preview
        self.busy = busy
        self.error = error
        self.canRetry = canRetry
        self.isImage = isImage
        self.isVideo = isVideo
        self.size = size
        self.note = note
    }

    /// What a file's tile says under its name on iOS.
    public enum Detail: Equatable, Sendable {
        case text(String)
        case uploading
        /// It didn't upload, with Retry.
        case failed
    }

    /// What a file's tile says under its name on iOS: a failure, with Retry
    /// when it can be retried; Uploading; or what it is.
    public var detail: Detail {
        if let note { return .text(note) }
        if let error { return canRetry ? .failed : .text(error) }
        if busy { return .uploading }
        if isVideo { return .text("Not sent to the model") }
        return .text(size ?? "")
    }

    /// Whether the tile offers Retry. On the Mac, a failure that can be
    /// retried does; on iOS, a failed image always does, and a file does
    /// when it can be retried.
    public var offersRetry: Bool {
        guard error != nil else { return false }
        #if os(macOS)
        return canRetry
        #else
        return preview != nil || canRetry
        #endif
    }

    /// What the tile says to accessibility on iOS, where an image shows only
    /// its thumbnail.
    public var accessibilityLabel: String {
        error == nil ? filename : "\(filename), didn’t upload"
    }
}

/// An attachment in the composer: on the Mac a card with its name, state,
/// and preview; on iOS an image's thumbnail or a file's chip, with × at the
/// corner.
public struct ComposerAttachmentView: View {
    @Environment(\.conversationTheme) private var theme
    let tile: ComposerAttachmentTile
    let imageRejectedBy: String?
    let removeLabel: String
    let retry: (() -> Void)?
    let remove: () -> Void

    /// - Parameters:
    ///   - imageRejectedBy: On the Mac, the model that won't take an image.
    ///   - removeLabel: What the × says to accessibility, in place of
    ///     "Remove" and the file's name.
    ///   - retry: Uploads it again. Without it, the tile offers no Retry.
    ///   - remove: Takes it off the draft.
    public init(tile: ComposerAttachmentTile, imageRejectedBy: String? = nil, removeLabel: String? = nil,
                retry: (() -> Void)?, remove: @escaping () -> Void) {
        self.tile = tile
        self.imageRejectedBy = imageRejectedBy
        self.removeLabel = removeLabel ?? "Remove \(tile.filename)"
        self.retry = retry
        self.remove = remove
    }

    public var body: some View {
        #if os(macOS)
        card
        #else
        Removable(label: removeLabel, remove: remove) {
            if let preview = tile.preview, tile.note == nil {
                ImageTile(image: preview, busy: tile.busy, failed: tile.error != nil,
                          retry: tile.offersRetry ? retry : nil)
                    .accessibilityLabel(tile.accessibilityLabel)
            } else {
                FileChip(name: tile.filename, detail: tile.detail, retry: tile.offersRetry ? retry : nil)
            }
        }
        #endif
    }

    #if os(macOS)
    private var card: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if tile.busy { KitSpinner() }
                Text(tile.filename).lineLimit(1).truncationMode(.middle)
                Button(action: remove) { ConversationIconView(.x, size: 10) }
                    .accessibilityLabel(removeLabel)
            }
            if tile.isVideo {
                Text("Only you can view this video").foregroundStyle(theme.muted)
            }
            if tile.isImage, let model = imageRejectedBy {
                Text("Not supported by \(model)").foregroundStyle(theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let preview = tile.preview {
                Image(decorative: preview, scale: 1).resizable().scaledToFit().frame(width: 120, height: 76)
                    .accessibilityLabel("Preview of \(tile.filename)")
            }
            if let error = tile.error {
                Text(error).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
                if tile.offersRetry, let retry {
                    Button("Retry upload", action: retry)
                }
            }
        }
        .font(theme.font(size: 12)).buttonStyle(.plain).padding(10).frame(width: 200, alignment: .leading)
        .background(theme.raised, in: RoundedRectangle(cornerRadius: 6))
    }
    #endif
}

#if os(iOS)
/// A tile with the × that removes it at its top right.
private struct Removable<Content: View>: View {
    @Environment(\.conversationTheme) private var theme
    let label: String
    let remove: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        content
            .overlay(alignment: .topTrailing) {
                Button(action: remove) {
                    Image(systemName: "xmark")
                        .font(theme.font(size: 9, weight: .bold))
                        .foregroundStyle(theme.surface)
                        .frame(width: 22, height: 22)
                        .background(theme.text, in: Circle())
                        .overlay { Circle().strokeBorder(theme.surface, lineWidth: 2) }
                        .contentShape(Circle().inset(by: -8))
                }
                .buttonStyle(.plain)
                .offset(x: 6, y: -6)
                .accessibilityLabel(label)
            }
    }
}

/// An attached image: its thumbnail, dimmed under a spinner while it
/// uploads, or with Retry when the upload failed.
private struct ImageTile: View {
    @Environment(\.conversationTheme) private var theme
    let image: CGImage
    let busy: Bool
    let failed: Bool
    let retry: (() -> Void)?

    var body: some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .scaledToFill()
            .frame(width: 64, height: 64)
            .overlay {
                if busy {
                    Color.black.opacity(0.35)
                    ProgressView().tint(.white)
                } else if failed {
                    Color.black.opacity(0.45)
                    Button { retry?() } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(theme.font(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 64, height: 64)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Retry upload")
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(theme.border, lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.14), radius: 7, y: 4)
            .accessibilityElement(children: .contain)
    }
}

/// An attached file: its extension, name, and size, or what went wrong.
private struct FileChip: View {
    @Environment(\.conversationTheme) private var theme
    let name: String
    let detail: ComposerAttachmentTile.Detail
    let retry: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Text(kind)
                .font(theme.font(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.muted)
                .padding(.bottom, 6)
                .frame(width: 36, height: 44, alignment: .bottom)
                .background(theme.raised, in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(theme.border, lineWidth: 0.5) }
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(theme.font(size: 15, weight: .semibold))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                switch detail {
                case .text(let text):
                    Text(text).foregroundStyle(theme.muted).lineLimit(1)
                case .uploading:
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Uploading").foregroundStyle(theme.muted)
                    }
                case .failed:
                    HStack(spacing: 6) {
                        Text("Didn’t upload").foregroundStyle(theme.danger)
                        Button("Retry") { retry?() }
                            .buttonStyle(.plain)
                            .foregroundStyle(theme.accent)
                    }
                }
            }
            .font(theme.font(size: 13))
            .frame(maxWidth: 160, alignment: .leading)
        }
        .padding(.leading, 10)
        .padding(.trailing, 14)
        .frame(height: 64)
        .conversationGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    /// The file's extension as a short label.
    private var kind: String {
        let ext = (name as NSString).pathExtension.uppercased()
        return ext.isEmpty ? "FILE" : String(ext.prefix(4))
    }
}
#endif
