//
//  NotificationAttachmentSectionView.swift
//  ntfy
//
//  Created by Alek Michelson on 5/11/26.
//
// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.

import QuickLookThumbnailing
import SwiftUI

struct NotificationAttachmentSectionView: View {
    @ObservedObject var notification: Notification
    let attachment: MessageAttachment
    let authorizationHeader: String?
    @ObservedObject var controller: NotificationAttachmentController
    let onOpen: (URL) -> Void
    let onShare: (URL) -> Void
    let onSave: (URL) -> Void
    let onCopy: () -> Void
    @State private var isPreparingAutoDownload = false
    @State private var imageCodes: [DetectedImageCode] = []
    
    private var currentProgressState: AttachmentProgressState {
        controller.progressState(for: notification)
    }

    var body: some View {
        let resolvedLocalFileUrl = notification.attachmentLocalFileUrl()

        VStack(alignment: .leading, spacing: 6) {
            if shouldShowImagePreview(resolvedLocalFileUrl: resolvedLocalFileUrl) {
                // Long-press holds what the overlay button used to: Open, Share, Save, Copy URL. A QR code in
                // the picture puts its own Open, Copy Link and Share first, as Photos does.
                let isLoading = notification.isAttachmentDownloading(overrideState: currentProgressState)
                NotificationAttachmentImageView(localFileUrl: resolvedLocalFileUrl, isLoading: isLoading)
                    .contextMenu {
                        ImageCodeMenuItems(codes: imageCodes, onCopy: onCopy)
                        attachmentMenuItems(localFileUrl: resolvedLocalFileUrl)
                    }
                    .task(id: isLoading ? nil : resolvedLocalFileUrl?.path) {
                        guard !isLoading, let url = resolvedLocalFileUrl else { return }
                        imageCodes = await ImageCodeDetector.codes(inFileAt: url)
                    }
            } else if shouldShowImagePlaceholder(resolvedLocalFileUrl: resolvedLocalFileUrl),
                      shouldShowLoadingPlaceholder(resolvedLocalFileUrl: resolvedLocalFileUrl) {
                // Downloading: hold the space the image will take so the row doesn't jump.
                AttachmentLoadingPlaceholder()
                    .contextMenu { attachmentMenuItems(localFileUrl: resolvedLocalFileUrl) }
            } else {
                attachmentChip(localFileUrl: resolvedLocalFileUrl)
                    .contextMenu { attachmentMenuItems(localFileUrl: resolvedLocalFileUrl) }
            }

            // A failed download says so once, in the chip's red status; tapping the chip retries.
        }
        .padding(.top, 8)
        .onAppear {
            syncPreparingAutoDownloadState(resolvedLocalFileUrl: resolvedLocalFileUrl)
        }
        .onChange(of: resolvedLocalFileUrl?.path ?? "") { _ in
            syncPreparingAutoDownloadState(resolvedLocalFileUrl: resolvedLocalFileUrl)
        }
        .onChange(of: currentProgressState.persistedValue) { _ in
            syncPreparingAutoDownloadState(resolvedLocalFileUrl: resolvedLocalFileUrl)
        }
        .task(id: attachmentAutoDownloadKey(resolvedLocalFileUrl: resolvedLocalFileUrl)) {
            autoDownloadAttachmentIfNeeded(resolvedLocalFileUrl: resolvedLocalFileUrl)
        }
    }

    @ViewBuilder
    private func attachmentMenuItems(localFileUrl: URL?) -> some View {
        if let localFileUrl {
            Button(String(localized: "Open")) {
                openLocalFile(localFileUrl)
            }
            Button(String(localized: "Share")) {
                onShare(localFileUrl)
            }
            Button(String(localized: "Save")) {
                onSave(localFileUrl)
            }
            Button(String(localized: "Delete download"), role: .destructive) {
                controller.deleteDownloadedFile(notification: notification)
            }
        } else if notification.isAttachmentDownloading(overrideState: currentProgressState) {
            Button(String(localized: "Cancel")) {
                controller.cancelDownload(notification: notification)
            }
        } else if !attachmentExpired {
            Button(String(localized: "Download")) {
                controller.startDownload(
                    notification: notification,
                    attachment: attachment,
                    authorizationHeader: authorizationHeader
                )
            }
        }

        if !attachmentExpired, let remoteUrl = notification.attachmentRemoteUrl() {
            Button(String(localized: "Copy URL")) {
                UIPasteboard.general.string = remoteUrl.absoluteString
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                onCopy()
            }
        }
    }

    /// One line for a file, or an image not downloaded yet: icon, name, and a status line only
    /// when there is something to say. 44 pt minimum, the system's touch target.
    private func attachmentChip(localFileUrl: URL?) -> some View {
        let notLoadedImage = shouldShowImagePlaceholder(resolvedLocalFileUrl: localFileUrl)
        let status = notLoadedImage
            ? [statusText, String(localized: "Tap to load image")].filter { !$0.isEmpty }.joined(separator: " · ")
            : statusText
        return Button(action: {
            handlePrimaryTap(localFileUrl: localFileUrl)
        }) {
            HStack(alignment: .center, spacing: 10) {
                let icon = Image(systemName: notLoadedImage ? "arrow.down.circle" : attachment.systemImageName())
                    .accessibilityHidden(true)
                    .font(.body)
                    .foregroundColor(.secondary)
                    .frame(width: 24, height: 24)
                if let url = attachment.thumbnailURL(localFileURL: localFileUrl, progress: currentProgressState,
                                                     expired: attachmentExpired) {
                    AttachmentDocumentThumbnail(url: url, placeholder: icon)
                        .id(url)
                        .accessibilityHidden(true)
                } else {
                    icon
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(attachment.displayName())
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !status.isEmpty {
                        Text(status)
                            .font(.caption)
                            .foregroundColor(statusColor)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 0)

                if notification.isAttachmentDownloading(overrideState: currentProgressState) {
                    ProgressView()
                        .scaleEffect(0.85)
                }
            }
            .padding(10)
            .frame(minHeight: 44)
            .background(Color(.secondarySystemFill))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var attachmentExpired: Bool {
        notification.attachmentIsExpired()
    }

    private func shouldShowImagePreview(resolvedLocalFileUrl: URL?) -> Bool {
        guard attachment.isImageAttachment() else {
            return false
        }
        return resolvedLocalFileUrl != nil
    }

    private func shouldShowImagePlaceholder(resolvedLocalFileUrl: URL?) -> Bool {
        guard attachment.isImageAttachment() else {
            return false
        }
        guard resolvedLocalFileUrl == nil else {
            return false
        }
        return !attachmentExpired
    }

    private var statusText: String {
        notification.attachmentStatusDescription(overrideState: currentProgressState)
    }

    private var statusColor: Color {
        if currentProgressState == .failed {
            return .red
        } else if attachmentExpired {
            return .red
        } else {
            return .secondary
        }
    }

    private func handlePrimaryTap(localFileUrl: URL?) {
        if let localFileUrl {
            openLocalFile(localFileUrl)
        } else if !attachmentExpired && !notification.isAttachmentDownloading(overrideState: currentProgressState) {
            controller.startDownload(
                notification: notification,
                attachment: attachment,
                authorizationHeader: authorizationHeader
            )
        }
    }

    private func openLocalFile(_ localFileUrl: URL) {
        onOpen(localFileUrl)
    }

    private func attachmentAutoDownloadKey(resolvedLocalFileUrl: URL?) -> String {
        [
            notification.id ?? "",
            resolvedLocalFileUrl?.path ?? ""
        ].joined(separator: "|")
    }

    private func autoDownloadAttachmentIfNeeded(resolvedLocalFileUrl: URL?) {
        syncPreparingAutoDownloadState(resolvedLocalFileUrl: resolvedLocalFileUrl)
        guard shouldAutoDownloadAttachment(resolvedLocalFileUrl: resolvedLocalFileUrl) else {
            isPreparingAutoDownload = false
            if resolvedLocalFileUrl == nil,
               !attachmentExpired,
               currentProgressState == .none,
               !Store.shared.shouldAutoDownloadAttachment(attachment) {
                Log.d("NotificationAttachmentSectionView", "Skipping auto-download for \(notification.id ?? "<nil>") because it exceeds the auto-download policy")
                notification.skipAttachmentAutoDownload()
            }
            return
        }
        Log.d("NotificationAttachmentSectionView", "Starting auto-download for \(notification.id ?? "<nil>")")
        controller.startDownload(
            notification: notification,
            attachment: attachment,
            authorizationHeader: authorizationHeader,
            isAutomatic: true
        )
        isPreparingAutoDownload = false
    }

    private func shouldShowLoadingPlaceholder(resolvedLocalFileUrl: URL?) -> Bool {
        isPreparingAutoDownload
            || notification.isAttachmentDownloading(overrideState: currentProgressState)
            || (attachment.isImageAttachment() && shouldAutoDownloadAttachment(resolvedLocalFileUrl: resolvedLocalFileUrl))
    }

    private func shouldAutoDownloadAttachment(resolvedLocalFileUrl: URL?) -> Bool {
        guard resolvedLocalFileUrl == nil else {
            return false
        }
        guard !notification.isAttachmentDownloading(overrideState: currentProgressState) else {
            return false
        }
        guard currentProgressState != .failed else {
            return false
        }
        guard currentProgressState != .canceled else {
            return false
        }
        guard currentProgressState != .skipped else {
            return false
        }
        guard currentProgressState != .deleted else {
            return false
        }
        guard !attachmentExpired else {
            return false
        }
        guard Store.shared.shouldAutoDownloadAttachment(attachment) else {
            return false
        }
        return true
    }

    private func syncPreparingAutoDownloadState(resolvedLocalFileUrl: URL?) {
        isPreparingAutoDownload = attachment.isImageAttachment()
            && shouldAutoDownloadAttachment(resolvedLocalFileUrl: resolvedLocalFileUrl)
    }
}

extension MessageAttachment {
    // The caller has already resolved the path and checked that the file still exists.
    func thumbnailURL(localFileURL: URL?, progress: AttachmentProgressState, expired: Bool) -> URL? {
        guard progress == .done, !expired, !isImageAttachment() else { return nil }
        return localFileURL
    }
}

private struct AttachmentDocumentThumbnail<Placeholder: View>: View {
    let url: URL
    let placeholder: Placeholder
    @Environment(\.displayScale) private var scale
    @State private var thumbnail: UIImage?

    var body: some View {
        Group {
            if let thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .scaledToFit()
                    .shadow(color: .black.opacity(0.15), radius: 1, y: 1)
            } else {
                placeholder
            }
        }
        .frame(width: 40, height: 48)
        .task(id: scale) {
            guard thumbnail == nil else { return }
            let image = await documentThumbnail(url: url, scale: scale)
            guard !Task.isCancelled else { return }
            thumbnail = image
        }
    }
}

// Keep request creation off the main actor. Quick Look caches generated thumbnails.
private func documentThumbnail(url: URL, scale: CGFloat) async -> UIImage? {
    // Skip rows that pass through the viewport during a fling.
    try? await Task.sleep(nanoseconds: 80_000_000)
    guard !Task.isCancelled else { return nil }
    let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 40, height: 48),
                                               scale: scale, representationTypes: .thumbnail)
    return await withTaskCancellationHandler {
        try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
    } onCancel: {
        QLThumbnailGenerator.shared.cancel(request)
    }
}
