import AppKit
import WebKit
import XCTest
@testable import PerchBrowser

final class PageScreenshotTests: XCTestCase {

    /// A one-page PDF of the given media box, filled red.
    private func makePDF(width: CGFloat, height: CGFloat) throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: width, height: height)
        let consumer = try XCTUnwrap(CGDataConsumer(data: data as CFMutableData))
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.setFillColor(NSColor.red.cgColor)
        context.fill(box)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    func testPNGDataHasPNGSignature() throws {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 2,
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                 isPlanar: false, colorSpaceName: .deviceRGB,
                                                 bytesPerRow: 0, bitsPerPixel: 0))
        let image = NSImage(size: NSSize(width: 4, height: 2))
        image.addRepresentation(rep)

        let png = try XCTUnwrap(PageScreenshot.pngData(image))
        XCTAssertEqual(Array(png.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
    }

    func testPDFPageKeepsItsAspectRatio() throws {
        let image = try XCTUnwrap(PageScreenshot.image(fromPDF: try makePDF(width: 200, height: 400)))
        XCTAssertEqual(image.size.width / image.size.height, 0.5, accuracy: 0.001)
    }

    func testTallPDFPageIsScaledToTheLimit() throws {
        let image = try XCTUnwrap(PageScreenshot.image(fromPDF: try makePDF(width: 200, height: 40_000)))
        XCTAssertLessThanOrEqual(max(image.size.width, image.size.height), PageScreenshot.maxPixelDimension + 0.5)
        XCTAssertEqual(image.size.width / image.size.height, 0.005, accuracy: 0.0001)
    }

    func testUnreadableDataGivesNoImage() {
        XCTAssertNil(PageScreenshot.image(fromPDF: Data("not a pdf".utf8)))
    }

    /// Whole-page capture runs `createPDF` on a web view that is not in a window, as the Save as PDF tests do.
    func testWholePageCaptureOfTallPageHasPageProportions() throws {
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString("<html><body style='margin:0'><div style='height:3000px;background:#48c'></div>"
                               + "</body></html>", baseURL: URL(string: "https://capture.test/"))
        XCTAssertTrue(pump(until: { waiter.finished }), "page did not load")

        var result: Result<NSImage, Error>?
        PageScreenshot.capture(webView, extent: .fullPage) { result = $0 }
        XCTAssertTrue(pump(until: { result != nil }, timeout: 30), "capture did not finish")

        let image = try XCTUnwrap(try result?.get())
        XCTAssertGreaterThan(image.size.height, image.size.width, "a 3000px-tall page should be taller than wide")
    }
}
