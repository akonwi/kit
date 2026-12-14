import ImageIO
import KitClient
import KitConversationUI
import KitPresentation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Which attachment picker is showing.
enum AttachmentSource: Identifiable {
    case photos, camera, files
    var id: Self { self }
}

/// The Photo Library, camera, and file pickers the composer's menu opens.
/// Each picked file joins the draft and uploads at once.
struct AttachmentPickers: ViewModifier {
    let composer: SessionComposer
    @Binding var source: AttachmentSource?
    @State private var photos: [PhotosPickerItem] = []

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: showing(.photos), selection: $photos,
                          maxSelectionCount: max(1, composer.attachmentRoom), matching: .images)
            .onChange(of: photos) {
                let picked = photos
                photos = []
                for item in picked { load(item) }
            }
            .fileImporter(isPresented: showing(.files), allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result else { return }
                for url in urls.prefix(composer.attachmentRoom) { composer.attach(url: url) }
            }
            .fullScreenCover(isPresented: showing(.camera)) {
                CameraPicker { image in
                    guard let data = image.jpegData(compressionQuality: 0.95) else { return }
                    attachPhoto(data, name: "Photo")
                }
                .ignoresSafeArea()
            }
    }

    private func showing(_ picker: AttachmentSource) -> Binding<Bool> {
        Binding { source == picker } set: { if !$0, source == picker { source = nil } }
    }

    private func load(_ item: PhotosPickerItem) {
        Task {
            guard let data = try? await item.loadTransferable(type: Data.self) else { return }
            attachPhoto(data, name: "Photo")
        }
    }

    /// Attaches a photo scaled to fit what models take.
    private func attachPhoto(_ data: Data, name: String) {
        Task {
            let prepared = await Task.detached(priority: .userInitiated) { PhotoPreparation.jpeg(data) }.value
            composer.attach(filename: name + ".jpg", data: prepared ?? data)
        }
    }
}

/// The camera, for Take Photo.
private struct CameraPicker: UIViewControllerRepresentable {
    let take: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.take(image) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}

/// The draft's attachments above the capsule: images as tiles, other files
/// as chips, and a notice when one couldn't be attached. Scrolls sideways
/// past four.
struct AttachmentStrip: View {
    let composer: SessionComposer

    var body: some View {
        let uploads = composer.uploads
        VStack(alignment: .leading, spacing: 8) {
            if let error = uploads.error {
                AttachmentNotice(text: error) { uploads.error = nil }
            } else if composer.hasRejectedImages, let model = composer.imageRejectingModel {
                AttachmentNotice(text: "\(model) doesn’t accept images. Remove them to send.", dismiss: nil)
            }
            if !uploads.items.isEmpty || !composer.restoredAttachmentIDs.isEmpty {
                ScrollView(.horizontal) {
                    HStack(alignment: .bottom, spacing: 10) {
                        ForEach(composer.restoredAttachmentIDs, id: \.self) { id in
                            ComposerAttachmentView(
                                tile: ComposerAttachmentTile(id: id, filename: composer.restoredNames[id] ?? "Attachment",
                                                             note: "Attached before"),
                                removeLabel: "Remove \(composer.restoredNames[id] ?? "attachment")",
                                retry: nil) { composer.removeRestored(id) }
                        }
                        ForEach(uploads.items) { item in
                            ComposerAttachmentView(tile: ComposerAttachmentTile(item), retry: { composer.retryUpload(item.id) }) {
                                uploads.remove(item.id)
                            }
                        }
                    }
                    .padding(.leading, 4)
                    .padding(.trailing, 6)
                    .padding(.top, 6)
                }
                .scrollIndicators(.hidden)
                .accessibilityIdentifier("attachment-strip")
                .task(id: composer.restoredAttachmentIDs) { await composer.loadRestoredNames() }
            }
        }
    }
}

/// Why an attachment wasn't attached, with Dismiss when it can be.
private struct AttachmentNotice: View {
    let text: String
    let dismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Theme.warning)
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(Theme.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let dismiss {
                Button("Dismiss", action: dismiss)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.accent)
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("attachment-notice")
    }
}
