// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import CoreImage
import UIKit
import XCTest
@testable import ntfy

/// The long-press menus on images in messages offer a QR code's link only when Vision finds the code, so the
/// detector has to read a code as an agent would send it, and tell a web link from other payloads.
final class ImageCodeDetectorTests: XCTestCase {
    private func qrImage(_ payload: String) throws -> CGImage {
        let filter = try XCTUnwrap(CIFilter(name: "CIQRCodeGenerator"))
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        // A quiet white border and a size a screenshot would have; Vision misses a bare 25 px code.
        let code = try XCTUnwrap(filter.outputImage).transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let canvas = CIImage(color: .white).cropped(to: code.extent.insetBy(dx: -60, dy: -60))
        return try XCTUnwrap(CIContext().createCGImage(code.composited(over: canvas), from: canvas.extent))
    }

    func testFindsALinkInAQRCodeAndNamesItsHost() throws {
        let codes = ImageCodeDetector.detect(in: try qrImage("https://www.example.com/verify?t=1"))
        XCTAssertEqual(codes.map(\.payload), ["https://www.example.com/verify?t=1"])
        XCTAssertEqual(codes.first?.link?.absoluteString, "https://www.example.com/verify?t=1")
        XCTAssertEqual(codes.first?.linkTitle, "example.com")
    }

    func testFileReadingMatchesAndOtherPayloadsAreNotLinks() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("qr-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try XCTUnwrap(UIImage(cgImage: try qrImage("WIFI:T:WPA;S:Home;P:secret;;")).pngData()).write(to: url)
        let codes = await ImageCodeDetector.codes(inFileAt: url)
        XCTAssertEqual(codes.map(\.payload), ["WIFI:T:WPA;S:Home;P:secret;;"])
        XCTAssertNil(codes.first?.link, "only http and https links get Open and Copy Link")
        XCTAssertNil(DetectedImageCode(payload: "javascript:alert(1)").link)
        XCTAssertNil(DetectedImageCode(payload: "https://").link)
    }
}
