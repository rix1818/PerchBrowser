import AppKit
import PDFKit
import WebKit

/// Captures a page as an image: the visible area (`takeSnapshot`), or the whole scrollable page (rendered from
/// `createPDF`, the same capture as Save as PDF).
enum PageScreenshot {

    enum Extent: Equatable {
        case visible
        case fullPage
    }

    enum CaptureError: LocalizedError {
        case noImage
        case unreadablePage

        var errorDescription: String? {
            switch self {
            case .noImage: return "The page returned no image."
            case .unreadablePage: return "The page could not be rendered as an image."
            }
        }
    }

    /// Longest side, in pixels, of a full-page image. Taller pages are scaled down to fit.
    static let maxPixelDimension: CGFloat = 16_384

    /// Captures `webView`. The completion runs on the main queue.
    static func capture(_ webView: WKWebView, extent: Extent, completion: @escaping (Result<NSImage, Error>) -> Void) {
        switch extent {
        case .visible:
            webView.takeSnapshot(with: WKSnapshotConfiguration()) { image, error in
                if let error {
                    completion(.failure(error))
                } else if let image {
                    completion(.success(image))
                } else {
                    completion(.failure(CaptureError.noImage))
                }
            }
        case .fullPage:
            webView.createPDF { result in
                switch result {
                case .success(let data):
                    DispatchQueue.global(qos: .userInitiated).async {
                        let rendered = image(fromPDF: data)
                        DispatchQueue.main.async {
                            if let rendered {
                                completion(.success(rendered))
                            } else {
                                completion(.failure(CaptureError.unreadablePage))
                            }
                        }
                    }
                case .failure(let error):
                    completion(.failure(error))
                }
            }
        }
    }

    /// Renders the first page of a PDF at up to 2x, keeping the longest side under `maxPixelDimension`.
    static func image(fromPDF data: Data) -> NSImage? {
        guard let page = PDFDocument(data: data)?.page(at: 0) else { return nil }
        let box = page.bounds(for: .mediaBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let scale = min(2, maxPixelDimension / max(box.width, box.height))
        let size = NSSize(width: box.width * scale, height: box.height * scale)
        return page.thumbnail(of: size, for: .mediaBox)
    }

    /// PNG bytes for `image`, or nil when it has no bitmap representation.
    static func pngData(_ image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}
