//
//  NotificationAttachmentController.swift
//  ntfy
//
//  Created by Alek Michelson on 5/11/26.
//
// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.

import CoreData
import SwiftUI

@MainActor
final class NotificationAttachmentController: ObservableObject {
    private var downloadTask: Task<Void, Never>?
    private var downloadToken: UUID?
    @Published private var activeNotificationObjectID: NSManagedObjectID?
    @Published private var transientProgressState: AttachmentProgressState?

    func progressState(for notification: Notification) -> AttachmentProgressState {
        if activeNotificationObjectID == notification.objectID, let transientProgressState {
            return transientProgressState
        }
        return notification.attachmentStoredProgressState()
    }

    /// The most a tapped download may write. A message that says "1 KB" while its URL serves 200 MB
    /// (or never stops) filled the device until the 600 s resource timeout (L1 bug hunt, 2026-12-07).
    /// ntfy reports an uploaded file's exact size, so twice the declared size, and at least 1 MB more,
    /// leaves room for an honest mismatch. With no declared size the user chose an unknown size.
    nonisolated static func manualDownloadLimit(declaredSize: Int64?) -> Int64? {
        guard let declaredSize, declaredSize > 0 else { return nil }
        let (doubled, overflow) = declaredSize.multipliedReportingOverflow(by: 2)
        return overflow ? nil : max(doubled, declaredSize + 1_048_576)
    }

    func startDownload(
        notification: Notification,
        attachment: MessageAttachment,
        authorizationHeader: String?,
        isAutomatic: Bool = false
    ) {
        guard downloadTask == nil else {
            return
        }
        guard let notificationID = notification.id, let remoteUrl = notification.attachmentRemoteUrl() else {
            return
        }
        guard let baseUrl = notification.subscription?.baseUrl else {
            return
        }
        let logPrefix = isAutomatic ? "automatic" : "manual"
        let maxSize: Int64?
        if isAutomatic {
            guard Store.shared.shouldAutoDownloadAttachment(attachment) else {
                Log.d("NotificationAttachmentController", "Skipping \(logPrefix) attachment download for \(notificationID): policy denied")
                notification.skipAttachmentAutoDownload()
                return
            }
            maxSize = Store.shared.resolvedAttachmentAutoDownloadMaxSize()
        } else {
            maxSize = Self.manualDownloadLimit(declaredSize: attachment.size)
        }

        Log.d("NotificationAttachmentController", "Starting \(logPrefix) attachment download for \(notificationID) from \(remoteUrl.absoluteString)")
        setTransientProgressState(.progress(0), for: notification)
        let token = UUID()
        downloadToken = token
        downloadTask = Task {
            defer {
                Task { @MainActor in
                    guard self.downloadToken == token else { return }
                    self.downloadTask = nil
                    self.downloadToken = nil
                }
            }

            do {
                let downloaded = try await AttachmentFileStore.download(
                    notificationID: notificationID,
                    remoteUrl: remoteUrl,
                    attachment: attachment,
                    baseUrl: baseUrl,
                    authorizationHeader: authorizationHeader,
                    maxSize: maxSize,
                    onProgress: { progress in
                        Task { @MainActor in
                            guard self.downloadToken == token else { return }
                            self.setTransientProgressState(.progress(progress), for: notification)
                        }
                    }
                )
                await MainActor.run {
                    guard self.downloadToken == token, !Task.isCancelled else { return }
                    Log.d("NotificationAttachmentController", "Completed \(logPrefix) attachment download for \(notificationID) at \(downloaded.localFileUrl.path)")
                    notification.completeAttachmentDownload(
                        localPath: downloaded.localFileUrl.path,
                        resolvedType: downloaded.mimeType,
                        resolvedSize: downloaded.size
                    )
                    self.clearTransientProgressState(for: notification)
                }
            } catch is CancellationError {
                await MainActor.run {
                    Log.d("NotificationAttachmentController", "Canceled \(logPrefix) attachment download for \(notificationID)")
                    if notification.attachmentStoredProgressState() != .canceled {
                        notification.resetAttachmentDownload()
                    }
                    if self.downloadToken == token {
                        self.clearTransientProgressState(for: notification)
                    }
                }
            } catch AttachmentDownloadError.tooLarge {
                await MainActor.run {
                    guard self.downloadToken == token else { return }
                    Log.d("NotificationAttachmentController", "Rejected \(logPrefix) attachment download for \(notificationID): too large")
                    if isAutomatic {
                        notification.skipAttachmentAutoDownload()
                    } else {
                        notification.failAttachmentDownload()
                    }
                    self.clearTransientProgressState(for: notification)
                }
            } catch {
                await MainActor.run {
                    guard self.downloadToken == token else { return }
                    Log.w("NotificationAttachmentController", "Failed \(logPrefix) attachment download for \(notificationID)", error)
                    notification.failAttachmentDownload()
                    self.clearTransientProgressState(for: notification)
                }
            }
        }
    }

    func cancelDownload(notification: Notification) {
        notification.cancelAttachmentDownload()
        clearTransientProgressState(for: notification)
        downloadToken = nil
        downloadTask?.cancel()
        downloadTask = nil
    }

    func deleteDownloadedFile(notification: Notification) {
        guard let localFileUrl = notification.attachmentLocalFileUrl() else {
            return
        }
        do {
            try notification.markAttachmentDeleted()
            try? FileManager.default.removeItem(at: localFileUrl)
            clearTransientProgressState(for: notification)
        } catch {
            notification.managedObjectContext?.rollback()
            Log.w("NotificationAttachmentController", "Cannot delete downloaded attachment", error)
        }
    }

    deinit {
        downloadTask?.cancel()
    }

    private func setTransientProgressState(_ state: AttachmentProgressState, for notification: Notification) {
        activeNotificationObjectID = notification.objectID
        transientProgressState = state
    }

    private func clearTransientProgressState(for notification: Notification) {
        guard activeNotificationObjectID == notification.objectID else {
            return
        }
        activeNotificationObjectID = nil
        transientProgressState = nil
    }
}
