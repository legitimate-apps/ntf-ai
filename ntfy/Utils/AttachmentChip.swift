// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import ImageIO
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct ComposeAttachments: View {
    @ObservedObject var model: ComposeModel

    var body: some View {
        if model.files.count == 1, let file = model.fileURL {
            chip(file, compact: false)
        } else {
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(model.files, id: \.self) { file in
                        chip(file, compact: true)
                    }
                }.padding(.bottom, 6)
            }
        }
    }

    private func chip(_ url: URL, compact: Bool) -> some View {
        AttachmentChip(url: url, name: url.lastPathComponent, compact: compact) {
            model.removeFile(url)
        }
    }
}

/// What is about to be sent, in the composer and the share sheet: the photo itself, or a file's first page
/// beside its name. The preview's space is fixed, so nothing moves when it arrives.
struct AttachmentChip: View {
    let url: URL
    let name: String
    var compact = false
    let remove: () -> Void
    @Environment(\.displayScale) private var scale
    @State private var preview: UIImage?
    @State private var failed = false
    private static let side: CGFloat = 64

    var body: some View {
        Group {
            if compact {
                VStack(spacing: 4) {
                    ZStack(alignment: .topTrailing) {
                        thumbnail.padding(.top, 10).padding(.horizontal, 16)
                        removeButton
                    }
                    Text(verbatim: name).font(.caption).lineLimit(2).truncationMode(.middle)
                        .accessibilityHidden(true)
                }.frame(width: 96)
            } else {
                HStack(spacing: 10) {
                    thumbnail
                    if !isPhoto || failed {
                        Text(verbatim: name).font(.subheadline.weight(.medium))
                            .lineLimit(2).truncationMode(.middle).accessibilityHidden(true)
                    }
                    Spacer(minLength: 0)
                    removeButton
                }
            }
        }
        .task(id: scale) {
            let image = await attachmentPreview(url, photo: isPhoto, side: Self.side, scale: scale)
            guard !Task.isCancelled else { return }
            preview = image
            failed = image == nil
        }
        .id(url)
    }

    private var thumbnail: some View {
        picture.frame(width: Self.side, height: Self.side)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: name))
    }

    private var removeButton: some View {
        Button(action: remove) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 22))
                .foregroundColor(compact ? .primary : .secondary)
                .background(Circle().fill(Color(.systemBackground)))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(String(localized: "Remove attachment") + ", " + name))
        .accessibilityIdentifier("share-remove-attachment")
    }

    /// The outline keeps a white page or screenshot visible on the white card.
    @ViewBuilder
    private var picture: some View {
        if isPhoto, !failed {
            Color(.secondarySystemFill)
                .overlay { if let preview { Image(uiImage: preview).resizable().scaledToFill() } }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(outline(10))
        } else if let preview {
            Image(uiImage: preview).resizable()
                .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                .overlay(outline(3))
                .aspectRatio(preview.size, contentMode: .fit)
        } else {
            Image(systemName: "doc").font(.title2).foregroundColor(.secondary)
        }
    }

    private func outline(_ radius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5)
    }

    private var isPhoto: Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
    }
}

private actor PhotoThumbnails {
    static let shared = PhotoThumbnails()

    func render(_ url: URL, side: CGFloat, scale: CGFloat) -> UIImage? {
        guard !Task.isCancelled else { return nil }
        return autoreleasepool { thumbnail(url, side: side, scale: scale) }
    }

    private func thumbnail(_ url: URL, side: CGFloat, scale: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        // The square is filled, so its size is the photo's short side; the cap keeps a panorama small.
        let size = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = size?[kCGImagePropertyPixelWidth] as? CGFloat ?? 1, height = size?[kCGImagePropertyPixelHeight] as? CGFloat ?? 1
        let stretch = min(max(width, height) / max(min(width, height), 1), 4)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(ceil(side * scale * stretch)),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

private func attachmentPreview(_ url: URL, photo: Bool, side: CGFloat, scale: CGFloat) async -> UIImage? {
    if photo { return await PhotoThumbnails.shared.render(url, side: side, scale: scale) }
    let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side),
                                               scale: scale, representationTypes: .thumbnail)
    return await withTaskCancellationHandler {
        try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
    } onCancel: {
        QLThumbnailGenerator.shared.cancel(request)
    }
}
