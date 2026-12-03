//
//  PopupWebView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import WebKit

class AudioHandler: NSObject, WKURLSchemeHandler {
    private var tasks = Set<ObjectIdentifier>()
    
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let requestUrl = task.request.url,
              let components = URLComponents(url: requestUrl, resolvingAgainstBaseURL: false),
              let targetUrlString = components.queryItems?.first(where: { $0.name == "url" })?.value,
              let targetUrl = URL(string: targetUrlString) else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        
        let taskId = ObjectIdentifier(task)
        tasks.insert(taskId)
        
        Task {
            do {
                let request = URLRequest(url: targetUrl, timeoutInterval: 4)
                let (data, _) = try await URLSession.shared.data(for: request)
                
                await MainActor.run {
                    guard self.tasks.contains(taskId) else { return }
                    
                    let response = HTTPURLResponse(
                        url: requestUrl,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Access-Control-Allow-Origin": "*",
                            "Content-Type": "application/json"
                        ]
                    )!
                    task.didReceive(response)
                    task.didReceive(data)
                    task.didFinish()
                    self.tasks.remove(taskId)
                }
            } catch {
                await MainActor.run {
                    guard self.tasks.contains(taskId) else { return }
                    task.didFailWithError(error)
                    self.tasks.remove(taskId)
                }
            }
        }
    }
    
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        tasks.remove(ObjectIdentifier(task))
    }
}

class ImageHandler: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let requestUrl = task.request.url,
              let components = URLComponents(url: requestUrl, resolvingAgainstBaseURL: false),
              let dictionary = components.queryItems?.first(where: { $0.name == "dictionary" })?.value,
              let mediaPath = components.queryItems?.first(where: { $0.name == "path" })?.value else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        
        LookupEngine.shared.withMediaFile(dictName: dictionary, mediaPath: mediaPath) { data in
            guard !data.isEmpty else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            
            let response = URLResponse(
                url: requestUrl,
                mimeType: mimeType(for: mediaPath),
                expectedContentLength: data.count,
                textEncodingName: nil
            )
            task.didReceive(response)
            task.didReceive(data)
            task.didFinish()
        }
    }
    
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
    
    private func mimeType(for path: String) -> String {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        case "heic": return "image/heic"
        case "svg": return "image/svg+xml"
        default: return "application/octet-stream"
        }
    }
}

struct PopupWebView: UIViewRepresentable {
    static let pool = SuiPopupWebViewPool(makeView: {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(AudioHandler(), forURLScheme: "audio")
        config.setURLSchemeHandler(ImageHandler(), forURLScheme: "image")
        config.mediaTypesRequiringUserActionForPlayback = []
        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.bounces = false
        web.scrollView.showsHorizontalScrollIndicator = false
        return web
    })

    let content: String
    let position: CGPoint
    var clearSelection: Bool
    var dictionaryStyles: [String: String] = [:]
    var lookupEntries: [[String: Any]] = []
    var cardStyle = PopupCardStyle()
    var isPreview = false
    var onFirstContent: (() -> Void)? = nil
    var onMine: (([String: String]) async -> Bool)? = nil
    var onLookupRedirect: ((String) async -> [[String: Any]])? = nil
    var onTextSelected: ((SelectionData) async -> Int?)? = nil
    var onTapOutside: (() -> Void)? = nil
    var onSwipeDismiss: (() -> Void)? = nil
    
    private static let selectionJs: String = {
        guard let url = Bundle.main.url(forResource: "selection", withExtension: "js"),
              let js = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return js
    }()
    
    private static let furiganaJs: String = {
        guard let url = Bundle.main.url(forResource: "furigana", withExtension: "js"),
              let js = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return js
    }()

    static let sharedPopup = try! HoshiCore.call("dictionary.popup", payload: ["platform": "ios"]) as! [String: String]

    static let popupJs: String = {
        guard let url = Bundle.main.url(forResource: "popup", withExtension: "js"),
              let js = try? String(contentsOf: url, encoding: .utf8) else {
            return ""
        }
        return sharedPopup["script"]! + "\n" + js
    }()

    private static let popupCss = sharedPopup["style"]!

    private static let swipeDismissJs = """
    (function() {
        if (!window.swipeThreshold) {
            return;
        }
        var startX, startY;
        document.addEventListener('touchstart', function(e) {
            startX = e.touches[0].clientX;
            startY = e.touches[0].clientY;
        });
        document.addEventListener('touchend', function(e) {
            var dx = e.changedTouches[0].clientX - startX;
            var dy = e.changedTouches[0].clientY - startY;
            var hasSelection = window.getSelection().toString();
            
            if (Math.abs(dx) > window.swipeThreshold && Math.abs(dy) < 20 && !hasSelection) {
                webkit.messageHandlers.swipeDismiss.postMessage(null);
            }
        });
    })();
    """
    
    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }
    
    func makeUIView(context: Context) -> WKWebView {
        let webView = Self.pool.take()
        let config = webView.configuration
        // A WKUserScript supplies dictionary data outside the HTML parser and paints the
        // first definition as soon as the document is ready, before the navigation callback.
        let payload: [String: Any] = ["entries": lookupEntries, "styles": dictionaryStyles]
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            let initialRender = """
            (() => {
                if (typeof window.renderPopup !== "function") return;
                const payload = \(String(decoding: data, as: UTF8.self));
                window.dictionaryStyles = payload.styles;
                window.lookupEntries = payload.entries;
                window.entryCount = payload.entries.length;
                window.renderPopup();
                webkit.messageHandlers.popupReady.postMessage("\(context.coordinator.id.uuidString)");
            })();
            """
            config.userContentController.addUserScript(WKUserScript(source: initialRender,
                injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        config.userContentController.add(context.coordinator, name: "popupReady")
        config.userContentController.add(context.coordinator, name: "textSelected")
        config.userContentController.add(context.coordinator, name: "tapOutside")
        config.userContentController.add(context.coordinator, name: "swipeDismiss")
        config.userContentController.add(context.coordinator, name: "playWordAudio")
        config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "mineEntry")
        config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "duplicateCheck")
        config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "lookupRedirect")
        return webView
    }
    
    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        webView.pageZoom = cardStyle.normalized.scale ?? 1
        if context.coordinator.fontScale != cardStyle.normalized.fontScale {
            context.coordinator.fontScale = cardStyle.normalized.fontScale
            context.coordinator.applyTypography(webView)
        }
        if !context.coordinator.wasLoaded {
            context.coordinator.redirectGeneration += 1
            context.coordinator.wasLoaded = true
            let html = constructHtml(content: content)
            webView.loadHTMLString(html, baseURL: nil)
        }
        
        if context.coordinator.clearSelection != clearSelection {
            context.coordinator.clearSelection = clearSelection
            webView.evaluateJavaScript("window.hoshiSelection.clearSelection()")
        }
    }
    
    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.selectionTask?.cancel()
        coordinator.active = false
        coordinator.redirectGeneration += 1
        Task {
            await WordAudioPlayer.shared.stop(id: coordinator.id)
        }
        pool.recycle(webView)
    }
    
    class Coordinator: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
        var selectionTask: Task<Void, Never>?
        var redirectGeneration = 0
        var active = true
        var hasContent = false
        var parent: PopupWebView
        var fontScale: Double?
        var wasLoaded: Bool = false
        var clearSelection: Bool = false
        let id = UUID()
        init(parent: PopupWebView) {
            self.parent = parent
        }

        func applyTypography(_ webView: WKWebView) {
            let scale = parent.cardStyle.normalized.fontScale ?? 1
            webView.evaluateJavaScript("document.documentElement.style.setProperty('--hoshi-popup-font-scale', '\(scale)')")
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
            guard active, message.frameInfo.isMainFrame, !parent.isPreview else { return (false, nil) }
            if !hasContent && message.name != "duplicateCheck" { return (nil, nil) }
            if message.name == "mineEntry", let content = message.body as? [String: String] {
                return (await parent.onMine?(content) ?? false, nil)
            }
            if message.name == "duplicateCheck", let word = message.body as? String {
                return (await AnkiManager.shared.checkDuplicate(word: word), nil)
            }
            if message.name == "lookupRedirect", let query = message.body as? String {
                selectionTask?.cancel()
                redirectGeneration += 1
                let generation = redirectGeneration
                let redirected = await parent.onLookupRedirect?(query) ?? []
                guard active, generation == redirectGeneration, !Task.isCancelled, !redirected.isEmpty else {
                    return ([], nil)
                }
                return (redirected, nil)
            }
            return (nil, nil)
        }
        
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard active, message.frameInfo.isMainFrame else { return }
            if message.name == "popupReady" {
                guard message.body as? String == id.uuidString, !hasContent else { return }
                hasContent = true
                message.webView?.isHidden = false
                parent.onFirstContent?()
                if parent.onTextSelected != nil {
                    // Keep one process ready for the next stacked definition.
                    DispatchQueue.main.async { PopupWebView.pool.warmup() }
                }
                return
            }
            guard hasContent, !parent.isPreview else { return }
            if message.name == "tapOutside" {
                selectionTask?.cancel(); redirectGeneration += 1
                parent.onTapOutside?()
                message.webView?.evaluateJavaScript("window.hoshiSelection.clearSelection()")
            }
            else if message.name == "swipeDismiss" {
                selectionTask?.cancel(); redirectGeneration += 1
                parent.onSwipeDismiss?()
            }
            else if message.name == "textSelected" {
                guard let body = message.body as? [String: Any],
                      let text = body["text"] as? String,
                      let sentence = body["sentence"] as? String,
                      let rectData = body["rect"] as? [String: Any],
                      let x = rectData["x"] as? CGFloat,
                      let y = rectData["y"] as? CGFloat,
                      let w = rectData["width"] as? CGFloat,
                      let h = rectData["height"] as? CGFloat else {
                    return
                }
                let adjustedInset = message.webView?.scrollView.adjustedContentInset ?? .zero
                // DOM rectangles are CSS pixels; pageZoom changes their size in UIKit points.
                let zoom = message.webView?.pageZoom ?? 1
                let rect = CGRect(
                    x: parent.position.x + x * zoom + adjustedInset.left,
                    y: parent.position.y + y * zoom + adjustedInset.top,
                    width: w * zoom,
                    height: h * zoom
                )
                let selectionData = SelectionData(text: text, sentence: sentence, rect: rect)
                
                redirectGeneration += 1
                selectionTask?.cancel()
                selectionTask = Task {
                    if let count = await parent.onTextSelected?(selectionData), !Task.isCancelled {
                        _ = try? await message.webView?.evaluateJavaScript("window.hoshiSelection.highlightSelection(\(count))")
                    }
                }
            }
            else if message.name == "playWordAudio",
                    let content = message.body as? [String: Any],
                    let urlString = content["url"] as? String {
                let requestedMode = (content["mode"] as? String).flatMap(AudioPlaybackMode.init) ?? .interrupt
                Task(priority: .userInitiated) {
                    await WordAudioPlayer.shared.play(urlString: urlString, requestedMode: requestedMode, id: self.id)
                }
            }
        }
    }
    
    private func constructHtml(content: String) -> String {
        """
        <!DOCTYPE html>
        <html>
        <head>
            <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
            <style>\(Self.popupCss)
            :root { --hoshi-popup-font-scale: \(cardStyle.normalized.fontScale ?? 1); }
            body { font-size: calc(16px * var(--hoshi-popup-font-scale, 1)); }
            </style>
            <script>\(Self.selectionJs)</script>
            <script>\(Self.furiganaJs)</script>
            <script>\(Self.popupJs)</script>
        </head>
        <body>
            \(content)
            <script>\(Self.swipeDismissJs)</script>
            <div class="overlay">
                <div class="overlay-close" onclick="closeOverlay()">×</div>
                <div class="overlay-content"></div>
            </div>
        </body>
        </html>
        """
    }
}
