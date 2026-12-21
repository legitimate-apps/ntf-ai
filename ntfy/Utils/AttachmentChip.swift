// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import ImageIO
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

struct AttachmentChip: View {
    let url: URL
    let name: String
    let remove: () -> Void
    @Environment(\.displayScale) private var scale
    @State private var preview: UIImage?
    private static let side: CGFloat = 64

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Group {
                    if let preview {
                        Image(uiImage: preview).resizable()
                            .aspectRatio(contentMode: isPhoto ? .fill : .fit)
                    } else {
                        Image(systemName: "doc").foregroundColor(.secondary)
                    }
                }
                .frame(width: Self.side, height: Self.side)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
                if !isPhoto || preview == nil && failed {
                    Text(name).font(.subheadline.weight(.medium))
                        .lineLimit(2).truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: name))
            Button(action: remove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3).foregroundColor(.secondary)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(String(localized: "Remove attachment"))
            .accessibilityIdentifier("share-remove-attachment")
        }
        .task(id: scale) {
            let image = await attachmentPreview(url, photo: isPhoto, side: Self.side, scale: scale)
            guard !Task.isCancelled else { return }
            preview = image
            failed = image == nil
        }
        .id(url)
    }

    @State private var failed = false
    private var isPhoto: Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
    }
}

private func attachmentPreview(_ url: URL, photo: Bool, side: CGFloat, scale: CGFloat) async -> UIImage? {
    if photo {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(ceil(side * scale)),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
    let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side),
                                               scale: scale, representationTypes: .thumbnail)
    return await withTaskCancellationHandler {
        try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
    } onCancel: {
        QLThumbnailGenerator.shared.cancel(request)
    }
}
