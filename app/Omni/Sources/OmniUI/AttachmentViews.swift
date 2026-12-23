import ImageIO
import OmniClient
import OmniCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// A picture drawn small (a composer chip, a sent message's thumbnail). Decoded off the main
/// actor, straight to the size shown.
struct ThumbnailImage: View {
    let data: Data
    var side: CGFloat = 64
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Metrics.cornerSmall).fill(.quaternary)
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: Metrics.cornerSmall))
        .task(id: data) { image = await Self.decode(data, maxPixels: Int(side * 3)) }
    }

    private static func decode(_ data: Data, maxPixels: Int) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
    }
}

/// A document as a chip: icon, name, size. In the composer and on a sent message.
struct DocumentChip: View {
    let name: String
    let size: Int?
    var dimmed = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: Self.symbol(for: name))
                .font(.title2)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.callout).lineLimit(1).truncationMode(.middle)
                if let size { Text(AttachmentText.size(size)).font(.caption).foregroundStyle(Color.quietText) }
            }
        }
        .padding(.horizontal, 10)
        .frame(minWidth: 120, maxWidth: 220, minHeight: 64, alignment: .leading)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: Metrics.cornerSmall))
        .opacity(dimmed ? 0.5 : 1)
    }

    static func symbol(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "pdf": "doc.richtext"
        case "xlsx", "csv": "tablecells"
        case "pptx": "rectangle.on.rectangle"
        case "json": "curlybraces"
        case "docx": "doc.text"
        default: "doc.plaintext"
        }
    }
}

/// The attachments waiting in the composer: thumbnail or document chip, upload progress, remove.
struct AttachmentChips: View {
    let tray: AttachmentTray
    /// Why the pictures here cannot be sent as things stand (the model reads text only).
    var blocked: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !tray.items.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(tray.items) { item in AttachmentChip(item: item, tray: tray) }
                    }
                    .padding(.top, 6)
                    .padding(.trailing, 6)
                }
            }
            if let note = tray.hasReadyImage ? (blocked ?? tray.problem) : tray.problem {
                Label(note, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(Color.quietText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("composer.attachments.note")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .padding(.top, tray.items.isEmpty && tray.problem == nil ? 0 : 4)
    }
}

private struct AttachmentChip: View {
    let item: ComposerAttachment
    let tray: AttachmentTray

    var body: some View {
        Group {
            if item.kind == .image {
                ThumbnailImage(data: item.preview).opacity(item.state == .uploading ? 0.5 : 1)
            } else {
                DocumentChip(name: item.name, size: item.size, dimmed: item.state == .uploading)
            }
        }
            .overlay {
                switch item.state {
                case .uploading:
                    ProgressView().controlSize(.small)
                case .failed:
                    Button { tray.retry(item.id) } label: {
                        Image(systemName: "arrow.clockwise.circle.fill")
                            .font(.title2)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .red)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("Upload failed. Try again")
                case .ready:
                    EmptyView()
                }
            }
            .overlay(alignment: .topTrailing) {
                Button { tray.remove(item.id) } label: {
                    Image(systemName: "xmark.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.65))
                        .font(.body)
                        // A small mark with a finger-sized target.
                        .frame(width: 30, height: 30, alignment: .topTrailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .offset(x: 6, y: -6)
                .accessibilityLabel("Remove \(item.name)")
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(label)
            .help(helpText)
    }

    private var label: String {
        switch item.state {
        case .uploading: "\(item.name), uploading"
        case .ready: "\(item.name), attached"
        case .failed(let why): "\(item.name), not uploaded. \(why)"
        }
    }

    private var helpText: String {
        if case .failed(let why) = item.state { return why }
        return item.name
    }
}

/// The "+" at the left of the composer's controls. iPhone and iPad: a menu (Photo Library, Take
/// Photo, Choose File). Mac: Choose File (a picture or a document can also be pasted or dropped
/// on the box).
struct AttachButton: View {
    let tray: AttachmentTray
    /// Why a PICTURE cannot be attached right now (the model reads text only). Documents still can.
    var blocked: String?
    @State private var choosingFile = false
    #if os(iOS)
    @State private var choosingPhotos = false
    @State private var takingPhoto = false
    @State private var picked: [PhotosPickerItem] = []
    #endif

    var body: some View {
        control
            .buttonStyle(.pressable)
            .help("Attach a picture or a file")
            .accessibilityLabel("Attach a picture or a file")
            .accessibilityIdentifier("composer.attach")
            .fileImporter(isPresented: $choosingFile, allowedContentTypes: AttachmentIntake.fileTypes, allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result else { return }
                Task { await AttachmentIntake.addFiles(urls, to: tray) }
            }
    }

    @ViewBuilder private var control: some View {
        #if os(iOS)
        Menu {
            Button { choosingPhotos = true } label: { Label("Photo Library", systemImage: "photo.on.rectangle") }
                .disabled(blocked != nil || !tray.canAddImage)
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button { takingPhoto = true } label: { Label("Take Photo", systemImage: "camera") }
                    .disabled(blocked != nil || !tray.canAddImage)
            }
            Button { choosingFile = true } label: { Label("Choose File", systemImage: "folder") }
            if let blocked { Text(blocked) }
        } label: { plus }
        .photosPicker(isPresented: $choosingPhotos, selection: $picked, maxSelectionCount: max(1, tray.imageRoom), matching: .images)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            Task {
                for item in items {
                    guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
                    await tray.add(data, name: "Photo")
                }
            }
        }
        .fullScreenCover(isPresented: $takingPhoto) {
            CameraPicker { data in
                takingPhoto = false
                if let data { Task { await tray.add(data, name: "Photo") } }
            }
            .ignoresSafeArea()
        }
        #else
        Button { choosingFile = true } label: { plus }
        #endif
    }

    private var plus: some View {
        Image(systemName: "plus")
            .font(.title3)
            .frame(width: Composer<EmptyView>.actionSize, height: Composer<EmptyView>.actionSize)
            .contentShape(Circle())
    }
}

#if os(iOS)
/// The system camera, for one photo. Needs `NSCameraUsageDescription` (Support/Info.plist).
private struct CameraPicker: UIViewControllerRepresentable {
    /// The photo as a JPEG, or nil when the owner cancelled.
    let onDone: (Data?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onDone: onDone) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onDone: (Data?) -> Void
        init(onDone: @escaping (Data?) -> Void) { self.onDone = onDone }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            onDone((info[.originalImage] as? UIImage)?.jpegData(compressionQuality: 0.9))
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { onDone(nil) }
    }
}
#endif

/// Reading what the owner handed over (chosen files, a drop, a paste) into the tray.
enum AttachmentIntake {
    /// What Choose File offers: pictures, and the documents the server accepts.
    static let fileTypes: [UTType] = {
        var types: [UTType] = [.image, .pdf, .plainText, .commaSeparatedText, .json]
        for ext in ["docx", "xlsx", "pptx", "md", "markdown"] {
            if let type = UTType(filenameExtension: ext) { types.append(type) }
        }
        return types
    }()

    /// Each file goes the way its kind needs (`AttachmentTray.addFile`): a picture is made smaller,
    /// a document is copied and uploaded as it is, anything else is refused with the reason.
    @MainActor
    static func addFiles(_ urls: [URL], to tray: AttachmentTray) async {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            await tray.addFile(at: url)
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
    }

    /// Things dropped on the composer: files, or image data dragged from another app.
    @MainActor
    static func addDropped(_ providers: [NSItemProvider], to tray: AttachmentTray) -> Bool {
        let wanted = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) || $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !wanted.isEmpty else { return false }
        for provider in wanted {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, url.isFileURL else { return }
                    Task { @MainActor in await addFiles([url], to: tray) }
                }
            } else {
                let name = provider.suggestedName
                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data else { return }
                    Task { @MainActor in await tray.add(data, name: name) }
                }
            }
        }
        return true
    }
}

/// The attachments on a message the owner sent (stored history, or the one being delivered).
struct MessageAttachments: View {
    let uploads: [OmniUpload]
    let model: ThreadModel

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            let pictures = uploads.filter(\.isImage)
            if !pictures.isEmpty {
                HStack(spacing: 6) {
                    ForEach(pictures) { upload in SentPicture(upload: upload, model: model) }
                }
            }
            ForEach(uploads.filter { !$0.isImage }) { upload in
                if upload.expired {
                    GoneAttachment(text: "Attachment expired")
                } else {
                    DocumentChip(name: upload.name ?? "File", size: upload.size)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("File: \(upload.name ?? "attachment")")
                }
            }
        }
    }
}

private struct GoneAttachment: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "photo.badge.exclamationmark")
            .font(.caption)
            .foregroundStyle(Color.quietText)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: Metrics.cornerSmall))
    }
}

/// A sent picture: a thumbnail; pressing it opens the picture full size.
private struct SentPicture: View {
    let upload: OmniUpload
    let model: ThreadModel
    @State private var data: Data?
    @State private var missing = false
    @State private var viewing = false

    var body: some View {
        Group {
            if let data {
                Button { viewing = true } label: { ThumbnailImage(data: data, side: 96) }
                    .buttonStyle(.pressable)
                    .accessibilityLabel(upload.name.map { "Picture: \($0)" } ?? "Picture")
                    .accessibilityHint("Opens the picture full size")
                    .sheet(isPresented: $viewing) { PictureViewer(data: data, name: upload.name) }
            } else if upload.expired || missing {
                GoneAttachment(text: upload.expired ? "Attachment expired" : "Attachment unavailable")
            } else {
                RoundedRectangle(cornerRadius: Metrics.cornerSmall).fill(.quaternary)
                    .frame(width: 96, height: 96)
                    .overlay { ProgressView().controlSize(.small) }
                    .accessibilityLabel("Loading picture")
            }
        }
        .task(id: upload.id) {
            guard !upload.expired, data == nil else { return }
            data = await model.thumbnail(for: upload)
            missing = data == nil
        }
    }
}

/// A sent picture at full size (what was uploaded: at most 2048 px), with pinch to zoom.
private struct PictureViewer: View {
    let data: Data
    let name: String?
    @Environment(\.dismiss) private var dismiss
    @State private var image: CGImage?
    @State private var zoom: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        NavigationStack {
            GeometryReader { area in
                ScrollView([.horizontal, .vertical]) {
                    if let image {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .scaledToFit()
                            .frame(width: area.size.width * zoom * pinch, height: area.size.height * zoom * pinch)
                            .accessibilityLabel(name.map { "Picture: \($0)" } ?? "Picture")
                    } else {
                        ProgressView().frame(width: area.size.width, height: area.size.height)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .gesture(MagnifyGesture().updating($pinch) { value, state, _ in state = value.magnification }
                    .onEnded { value in zoom = min(6, max(1, zoom * value.magnification)) })
                .onTapGesture(count: 2) { zoom = zoom > 1 ? 1 : 2.5 }
            }
            .background(.black.opacity(0.9))
            .navigationTitle(name ?? "Picture")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 480)
        #endif
        .task {
            let data = data
            image = await Task.detached(priority: .userInitiated) {
                CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            }.value
        }
    }
}
