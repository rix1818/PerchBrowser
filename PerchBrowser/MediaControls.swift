import WebKit

/// Page-level media helpers: detect playing media (for the idle timer) and toggle Picture-in-Picture.
enum MediaControls {

    /// Enters Picture-in-Picture for the playing video (largest first), or leaves it if one is already open
    /// (in either the standard API or WebKit's presentation mode). Falls back to WebKit's presentation mode when the
    /// standard request is refused.
    static let pictureInPictureBody = """
    if (document.pictureInPictureElement) {
      await document.exitPictureInPicture();
      return 'exited';
    }
    var allVideos = Array.prototype.slice.call(document.querySelectorAll('video'));
    var webkitPip = allVideos.find(function (v) { return v.webkitPresentationMode === 'picture-in-picture'; });
    if (webkitPip) {
      try {
        webkitPip.webkitSetPresentationMode('inline');
        return 'exited';
      } catch (e) {
        return 'failed:' + e.name + ': ' + e.message;
      }
    }
    var videos = allVideos.filter(function (v) {
      return !v.paused && !v.ended && v.readyState > 2 && v.disablePictureInPicture !== true;
    });
    if (videos.length === 0) { return 'nothingPlaying'; }
    videos.sort(function (a, b) { return b.videoWidth * b.videoHeight - a.videoWidth * a.videoHeight; });
    var video = videos[0];
    if (document.pictureInPictureEnabled && typeof video.requestPictureInPicture === 'function') {
      try {
        await video.requestPictureInPicture();
        return 'entered';
      } catch (e) {
        if (!(video.webkitSupportsPresentationMode && video.webkitSupportsPresentationMode('picture-in-picture'))) {
          return 'failed:' + e.name + ': ' + e.message;
        }
      }
    }
    if (video.webkitSupportsPresentationMode && video.webkitSupportsPresentationMode('picture-in-picture')) {
      try {
        video.webkitSetPresentationMode('picture-in-picture');
        return 'entered';
      } catch (e) {
        return 'failed:' + e.name + ': ' + e.message;
      }
    }
    return 'unsupported';
    """

    enum PictureInPictureResult: Equatable {
        case entered
        case exited
        case nothingPlaying
        case unsupported
        case failed(String)

        /// Maps the string the page script returns (or nil when the call itself failed).
        static func parse(_ value: String?) -> PictureInPictureResult {
            switch value {
            case "entered": return .entered
            case "exited": return .exited
            case "nothingPlaying": return .nothingPlaying
            case "unsupported": return .unsupported
            case let text? where text.hasPrefix("failed:"): return .failed(String(text.dropFirst("failed:".count)))
            default: return .failed("no response from the page")
            }
        }
    }

    /// Asks WebKit whether media is playing in `webView` (covers main frame, cross-origin iframes, shadow DOM,
    /// and Web Audio). The completion runs on the main queue.
    static func isPlaying(in webView: WKWebView, completion: @escaping (Bool) -> Void) {
        webView.requestMediaPlaybackState { state in
            completion(state == .playing)
        }
    }

    /// Toggles Picture-in-Picture for the page's playing video. The completion runs on the main queue.
    static func togglePictureInPicture(in webView: WKWebView,
                                       completion: @escaping (PictureInPictureResult) -> Void) {
        webView.callAsyncJavaScript(pictureInPictureBody, arguments: [:], in: nil, in: .page) { result in
            switch result {
            case .success(let value):
                completion(PictureInPictureResult.parse(value as? String))
            case .failure(let error):
                completion(.failed(error.localizedDescription))
            }
        }
    }
}
