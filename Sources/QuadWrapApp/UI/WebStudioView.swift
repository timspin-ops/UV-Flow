import SwiftUI

#if os(iOS) && canImport(WebKit) && canImport(UIKit)
import WebKit
import UIKit

/// Native iOS/iPadOS Share Sheet wrapper for exporting PNG, Normal Map, OBJ, and GLB files
/// directly to Files, AirDrop, Procreate, or Nomad Sculpt on both iPhone and iPad.
public struct ActivityShareSheet: UIViewControllerRepresentable {
    public let activityItems: [Any]

    public init(activityItems: [Any]) {
        self.activityItems = activityItems
    }

    public func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    public func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Hosts the bundled offline QuadWrap WebGL Studio (`web/index.html`) inside a hardware-accelerated
/// WKWebView tuned for iPhone and iPad (full WebGL, Apple Pencil, safe-area layout, and native Share Sheet export).
public struct WebStudioView: UIViewRepresentable {
    public var onShareFile: (URL) -> Void

    public init(onShareFile: @escaping (URL) -> Void) {
        self.onShareFile = onShareFile
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(onShareFile: onShareFile)
    }

    public func makeUIView(context: Context) -> WKWebView {
        let contentController = WKUserContentController()
        contentController.add(context.coordinator, name: "iosShare")

        let config = WKWebViewConfiguration()
        config.userContentController = contentController
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0.067, green: 0.078, blue: 0.102, alpha: 1.0)
        webView.scrollView.backgroundColor = webView.backgroundColor
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never

        if let webDir = Bundle.main.url(forResource: "web", withExtension: nil) {
            let indexURL = webDir.appendingPathComponent("index.html")
            webView.loadFileURL(indexURL, allowingReadAccessTo: webDir)
        } else if let indexURL = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "web") {
            webView.loadFileURL(indexURL, allowingReadAccessTo: indexURL.deletingLastPathComponent())
        }
        return webView
    }

    public func updateUIView(_ uiView: WKWebView, context: Context) {}

    public final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        private let onShareFile: (URL) -> Void

        init(onShareFile: @escaping (URL) -> Void) {
            self.onShareFile = onShareFile
        }

        public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "iosShare",
                  let body = message.body as? [String: Any],
                  let filename = body["filename"] as? String,
                  let base64 = body["base64"] as? String,
                  let data = Data(base64Encoded: base64) else {
                return
            }
            let safeName = filename.replacingOccurrences(of: "/", with: "_")
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(safeName)
            do {
                try data.write(to: url, options: .atomic)
                DispatchQueue.main.async {
                    self.onShareFile(url)
                }
            } catch {
                // Ignore write error silently; JS fallback handles browser download
            }
        }
    }
}
#endif
