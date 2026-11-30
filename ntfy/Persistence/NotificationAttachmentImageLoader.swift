//
//  NotificationAttachmentImageLoader.swift
//  ntfy
//
//  Created by Alek Michelson on 5/11/26.
//

import ImageIO
import SwiftUI

@MainActor
final class NotificationAttachmentImageLoader: ObservableObject {
    enum Phase {
        case idle
        case loading
        case loaded
        case failed
    }

    @Published var image: UIImage?
    @Published private(set) var phase: Phase = .idle

    private static let cache = NSCache<NSString, UIImage>()
    private static let sizeCache = NSCache<NSString, NSValue>()
    private var currentPath: String?

    /// Synchronous in-memory image lookup so cached images render on Frame 1 without flashing a placeholder (#75).
    static func cachedImage(for localFileUrl: URL?) -> UIImage? {
        guard let path = localFileUrl?.path else { return nil }
        return cache.object(forKey: path as NSString)
    }

    /// Synchronous header-only dimension lookup (ImageIO, no pixel decode) so an uncached local image's
    /// loading placeholder matches its final fitted height on Frame 1 with zero row-height jump (#75).
    static func cachedImageSize(for localFileUrl: URL?) -> CGSize? {
        guard let localFileUrl else { return nil }
        let path = localFileUrl.path
        let key = path as NSString
        if let cached = cache.object(forKey: key) {
            return cached.size
        }
        if let cachedSize = sizeCache.object(forKey: key) {
            return cachedSize.cgSizeValue
        }
        guard let source = CGImageSourceCreateWithURL(localFileUrl as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixelWidth = props[kCGImagePropertyPixelWidth] as? CGFloat,
              let pixelHeight = props[kCGImagePropertyPixelHeight] as? CGFloat,
              pixelWidth > 0, pixelHeight > 0 else {
            return nil
        }
        let orientation = (props[kCGImagePropertyOrientation] as? UInt32) ?? 1
        let swapped = orientation >= 5 && orientation <= 8
        let size = swapped ? CGSize(width: pixelHeight, height: pixelWidth) : CGSize(width: pixelWidth, height: pixelHeight)
        sizeCache.setObject(NSValue(cgSize: size), forKey: key)
        return size
    }

    func load(from localFileUrl: URL?) async {
        guard let localFileUrl else {
            image = nil
            phase = .idle
            currentPath = nil
            return
        }

        let path = localFileUrl.path
        guard currentPath != path || image == nil else {
            return
        }

        currentPath = path
        if let cachedImage = Self.cache.object(forKey: path as NSString) {
            image = cachedImage
            phase = .loaded
            return
        }

        phase = .loading
        image = nil

        let decodedImage = await Task.detached(priority: .userInitiated) {
            UIImage(contentsOfFile: path)
        }.value

        guard currentPath == path else {
            return
        }

        if let decodedImage {
            Self.cache.setObject(decodedImage, forKey: path as NSString)
            Self.sizeCache.setObject(NSValue(cgSize: decodedImage.size), forKey: path as NSString)
            image = decodedImage
            phase = .loaded
        } else {
            image = nil
            phase = .failed
        }
    }
}
