//
//  DownloadDelegate.swift
//  ntfy
//
//  Created by Alek Michelson on 5/19/26.
//
// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.

import Foundation

/// Handles attachment downloads that need early size checks, mid download cancellation and coarse progress updates that `download(for:)` cannot provide on its own.
final class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private let maxSize: Int64?
    private let onProgress: ((Int16) -> Void)?
    private let baseUrl: String
    private let customHeaderNames: [String]
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var downloadTask: URLSessionDownloadTask?
    private var activeSession: URLSession?
    private var cancelledBeforeStart = false
    private var finished = false

    init(maxSize: Int64?, onProgress: ((Int16) -> Void)?, baseUrl: String, customHeaderNames: [String]) {
        self.maxSize = maxSize
        self.onProgress = onProgress
        self.baseUrl = baseUrl
        self.customHeaderNames = customHeaderNames
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(ServerCredentials.removingCredentialsFromCrossOriginRedirect(
            request,
            baseUrl: baseUrl,
            customHeaderNames: customHeaderNames
        ))
    }

    func download(using session: URLSession, request: URLRequest) async throws -> (URL, URLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if cancelledBeforeStart || Task.isCancelled {
                    finished = true
                    lock.unlock()
                    session.invalidateAndCancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                self.activeSession = session
                let task = session.downloadTask(with: request)
                self.downloadTask = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.cancelActiveDownload()
        }
    }

    private func cancelActiveDownload() {
        lock.lock()
        cancelledBeforeStart = true
        if finished {
            lock.unlock()
            return
        }
        let task = downloadTask
        let session = activeSession
        guard let continuation = self.continuation else {
            lock.unlock()
            return
        }
        finished = true
        self.continuation = nil
        self.downloadTask = nil
        self.activeSession = nil
        lock.unlock()
        task?.cancel()
        session?.invalidateAndCancel()
        continuation.resume(throwing: CancellationError())
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let expectedLength = totalBytesExpectedToWrite > 0
            ? totalBytesExpectedToWrite
            : (downloadTask.response?.expectedContentLength ?? -1)
        if let maxSize, (expectedLength > 0 && expectedLength > maxSize) || totalBytesWritten > maxSize {
            finish(session: session, result: .failure(AttachmentDownloadError.tooLarge))
            downloadTask.cancel()
            return
        }

        guard expectedLength > 0 else {
            return
        }
        let fraction = Double(totalBytesWritten) / Double(expectedLength)
        let percent = Int16(min(99, max(0, Int(fraction * 100))))
        onProgress?(percent)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let response = downloadTask.response else {
            finish(session: session, result: .failure(AttachmentDownloadError.badResponse))
            return
        }
        do {
            let stableTemporaryUrl = try persistDownloadedFile(at: location)
            finish(session: session, result: .success((stableTemporaryUrl, response)))
        } catch {
            finish(session: session, result: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(session: session, result: .failure(error))
        } else {
            // Defensive: if a download task completes without invoking didFinishDownloadingTo,
            // never leave the continuation suspended indefinitely.
            finish(session: session, result: .failure(AttachmentDownloadError.badResponse))
        }
    }

    private func finish(session: URLSession, result: Result<(URL, URLResponse), Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        self.downloadTask = nil
        self.activeSession = nil
        lock.unlock()
        session.invalidateAndCancel()
        switch result {
        case .success(let value):
            continuation?.resume(returning: value)
        case .failure(let error):
            continuation?.resume(throwing: error)
        }
    }

    private func persistDownloadedFile(at location: URL) throws -> URL {
        let tempDir = FileManager.default.temporaryDirectory
        let filename = location.lastPathComponent.isEmpty ? UUID().uuidString : location.lastPathComponent
        let stableUrl = tempDir.appendingPathComponent("\(UUID().uuidString)-\(filename)")
        try? FileManager.default.removeItem(at: stableUrl)
        do {
            try FileManager.default.moveItem(at: location, to: stableUrl)
        } catch {
            try FileManager.default.copyItem(at: location, to: stableUrl)
        }
        return stableUrl
    }
}
