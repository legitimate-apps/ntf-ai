//
//  ImageCodeActions.swift
//  ntfy
//
// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.

import CoreML
import ImageIO
import SwiftUI
import UIKit
import Vision
import VisionKit

/// A QR (or Aztec, Data Matrix) code found in an image: what it says, and the web link when it is one.
struct DetectedImageCode: Hashable {
    let payload: String

    /// The http or https link the code holds. Other payloads (Wi-Fi, plain text, other schemes) are copy and share only.
    var link: URL? {
        let text = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// What "Open" names: the link's host without "www.", so the person sees where it goes before opening it.
    var linkTitle: String? {
        guard let host = link?.host?.lowercased() else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

/// Finds codes in images on device with Vision, for the long-press menus on images in messages. The full-screen
/// viewer uses VisionKit's Live Text interaction instead wherever the device runs it (`ImageCodeInteraction`).
enum ImageCodeDetector {
    private final class Entry {
        let codes: [DetectedImageCode]
        init(_ codes: [DetectedImageCode]) { self.codes = codes }
    }

    private static let cache = NSCache<NSString, Entry>()

    /// Large photos are read at this size; a code big enough to scan survives it, and memory stays small.
    static let maxPixelSize = 2048

    /// Reads in progress, so a card and its image asking for the same file at once share one Vision pass.
    @MainActor private static var reading: [NSString: Task<[DetectedImageCode]?, Never>] = [:]

    /// Codes in a downloaded attachment, read once per file.
    @MainActor
    static func codes(inFileAt url: URL) async -> [DetectedImageCode] {
        // Keyed by size and date too, so a re-downloaded file is read again; a file that can't be read yet isn't cached.
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let stamp = values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
        let key = "\(url.path)|\(values?.fileSize ?? -1)|\(stamp)" as NSString
        if let hit = cache.object(forKey: key) { return hit.codes }
        if let running = reading[key] { return await running.value ?? [] }
        let task = Task.detached(priority: .utility) { () -> [DetectedImageCode]? in
            let options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
            return detect(in: image)
        }
        reading[key] = task
        let codes = await task.value
        reading[key] = nil
        guard let codes else { return [] }
        cache.setObject(Entry(codes), forKey: key)
        return codes
    }

    /// Codes in an image already in memory (Markdown images, the full-screen viewer's fallback).
    static func codes(in image: UIImage) async -> [DetectedImageCode] {
        guard let cgImage = image.cgImage else { return [] }
        let orientation = cgOrientation(image.imageOrientation)
        return await Task.detached(priority: .utility) { detect(in: cgImage, orientation: orientation) }.value
    }

    /// Every distinct payload, in Vision's order.
    static func detect(in image: CGImage, orientation: CGImagePropertyOrientation = .up) -> [DetectedImageCode] {
        let request = VNDetectBarcodesRequest()
        #if targetEnvironment(simulator)
        // On the simulator, barcode revisions 3 and 4 find nothing and revision 2 throws "Could not create inference
        // context" unless it runs on the CPU (measured on an iOS 26.5 simulator, 2026-12-09). Devices keep the default.
        request.revision = VNDetectBarcodesRequestRevision2
        if #available(iOS 17.0, *) {
            for (stage, devices) in (try? request.supportedComputeStageDevices) ?? [:] {
                if let cpu = devices.first(where: { if case .cpu = $0 { return true } else { return false } }) {
                    request.setComputeDevice(cpu, for: stage)
                }
            }
        } else {
            request.usesCPUOnly = true
        }
        #endif
        let wanted: [VNBarcodeSymbology] = [.qr, .microQR, .aztec, .dataMatrix]
        let supported = Set((try? request.supportedSymbologies()) ?? wanted)
        request.symbologies = wanted.filter(supported.contains)
        do {
            try VNImageRequestHandler(cgImage: image, orientation: orientation).perform([request])
        } catch {
            Log.w("ImageCodeDetector", "Barcode detection failed", error)
            return []
        }
        var seen = Set<String>()
        return (request.results ?? []).compactMap { observation in
            guard let payload = observation.payloadStringValue, !payload.isEmpty, seen.insert(payload).inserted else {
                return nil
            }
            return DetectedImageCode(payload: payload)
        }
    }

    private static func cgOrientation(_ orientation: UIImage.Orientation) -> CGImagePropertyOrientation {
        switch orientation {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        case .upMirrored: return .upMirrored
        case .downMirrored: return .downMirrored
        case .leftMirrored: return .leftMirrored
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }
}

/// A code's actions at the top of an image's long-press menu, as iOS offers them on a code in Photos: Open,
/// Copy Link, Share. A code that isn't a web link offers Copy Text and Share.
struct ImageCodeMenuItems: View {
    let codes: [DetectedImageCode]
    var onCopy: () -> Void = {}
    @Environment(\.openURL) private var openURL

    var body: some View {
        ForEach(codes, id: \.self) { code in
            Section {
                if let link = code.link {
                    Button {
                        openURL(link)
                    } label: {
                        Label(String(localized: "Open \(code.linkTitle ?? link.absoluteString)"), systemImage: "safari")
                    }
                    Button {
                        UIPasteboard.general.url = link
                        copied()
                    } label: {
                        Label(String(localized: "Copy Link"), systemImage: "doc.on.doc")
                    }
                    if #available(iOS 16.0, *) {
                        ShareLink(item: link) {
                            Label(String(localized: "Share…"), systemImage: "square.and.arrow.up")
                        }
                    }
                } else {
                    Button {
                        UIPasteboard.general.string = code.payload
                        copied()
                    } label: {
                        Label(String(localized: "Copy Code"), systemImage: "doc.on.doc")
                    }
                    if #available(iOS 16.0, *) {
                        ShareLink(item: code.payload) {
                            Label(String(localized: "Share…"), systemImage: "square.and.arrow.up")
                        }
                    }
                }
            }
        }
    }

    private func copied() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        onCopy()
    }
}

extension View {
    /// A long-press menu holding only the image's code actions, added once a code is found, so an image without
    /// one keeps its plain tap (no menu, no lift).
    @ViewBuilder
    func imageCodeContextMenu(_ codes: [DetectedImageCode]) -> some View {
        if codes.isEmpty {
            self
        } else {
            contextMenu { ImageCodeMenuItems(codes: codes) }
        }
    }
}

@available(iOS 16.0, *)
private enum SharedImageAnalyzer {
    /// Apple recommends one analyzer reused across images.
    @MainActor static let analyzer = ImageAnalyzer()
}

/// Long press in the full-screen image viewer. Where VisionKit runs (iOS 16 and later on an A12 or newer chip),
/// it is Apple's own Live Text interaction: the system menu on a QR code (Open, Copy Link, Share), text
/// selection and data detectors, exactly as in Photos. Elsewhere (iOS 15, older chips) a menu offers the same
/// actions for the codes Vision finds.
@MainActor
final class ImageCodeInteraction: NSObject, UIContextMenuInteractionDelegate {
    private weak var imageView: UIImageView?
    private var interaction: UIInteraction?
    private var image: UIImage?
    private var codes: [DetectedImageCode] = []
    private var task: Task<Void, Never>?

    deinit {
        task?.cancel()
    }

    /// Analyzes `image` in `imageView` once; calling it again with the same image does nothing.
    func attach(to imageView: UIImageView, image: UIImage) {
        guard image !== self.image || imageView !== self.imageView else { return }
        self.imageView = imageView
        self.image = image
        imageView.isUserInteractionEnabled = true
        task?.cancel()
        codes = []
        if #available(iOS 16.0, *), ImageAnalyzer.isSupported, !liveTextFailed {
            let liveText = (interaction as? ImageAnalysisInteraction) ?? ImageAnalysisInteraction()
            // No corner Live Text button: it lives inside the zoomed image view and would grow with the zoom.
            liveText.isSupplementaryInterfaceHidden = true
            if liveText.view !== imageView {
                imageView.addInteraction(liveText)
            }
            interaction = liveText
            liveText.analysis = nil
            task = Task { [weak self, weak liveText] in
                let configuration = ImageAnalyzer.Configuration([.text, .machineReadableCode])
                do {
                    let analysis = try await SharedImageAnalyzer.analyzer.analyze(image, configuration: configuration)
                    guard !Task.isCancelled else { return }
                    liveText?.analysis = analysis
                    liveText?.preferredInteractionTypes = .automatic
                } catch {
                    // Seen on the simulator ("Could not create inference context"): keep the long press working
                    // with Vision and our own menu rather than leave the image with none.
                    Log.w("ImageCodeInteraction", "Live Text analysis failed; using the code menu", error)
                    guard !Task.isCancelled, let self else { return }
                    self.liveTextFailed = true
                    self.useCodeMenu(on: imageView, image: image)
                }
            }
        } else {
            useCodeMenu(on: imageView, image: image)
        }
    }

    private var liveTextFailed = false

    private func useCodeMenu(on imageView: UIImageView, image: UIImage) {
        if let existing = interaction, !(existing is UIContextMenuInteraction) {
            imageView.removeInteraction(existing)
            interaction = nil
        }
        if interaction == nil {
            let menu = UIContextMenuInteraction(delegate: self)
            imageView.addInteraction(menu)
            interaction = menu
        }
        task = Task { [weak self] in
            let found = await ImageCodeDetector.codes(in: image)
            guard !Task.isCancelled else { return }
            self?.codes = found
        }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard !codes.isEmpty else { return nil }
        let codes = self.codes
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: codes.map { code in
                UIMenu(options: .displayInline, children: self?.actions(for: code, at: location) ?? [])
            })
        }
    }

    private func actions(for code: DetectedImageCode, at location: CGPoint) -> [UIAction] {
        var actions: [UIAction] = []
        if let link = code.link {
            actions.append(UIAction(title: String(localized: "Open \(code.linkTitle ?? link.absoluteString)"),
                                    image: UIImage(systemName: "safari")) { _ in
                UIApplication.shared.open(link)
            })
            actions.append(UIAction(title: String(localized: "Copy Link"), image: UIImage(systemName: "doc.on.doc")) { _ in
                UIPasteboard.general.url = link
            })
        } else {
            actions.append(UIAction(title: String(localized: "Copy Code"), image: UIImage(systemName: "doc.on.doc")) { _ in
                UIPasteboard.general.string = code.payload
            })
        }
        let item: Any = code.link ?? code.payload
        actions.append(UIAction(title: String(localized: "Share…"), image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
            self?.share(item, at: location)
        })
        return actions
    }

    private func share(_ item: Any, at location: CGPoint) {
        guard let view = imageView,
              let presenter = sequence(first: view as UIResponder, next: { $0.next })
                .first(where: { $0 is UIViewController }) as? UIViewController else { return }
        let sheet = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = CGRect(origin: location, size: .zero)
        presenter.present(sheet, animated: true)
    }
}
