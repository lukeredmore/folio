import AppKit
import WebKit

/// A live wiki embed: a web page that loads with the session cookie file over its placeholder in
/// an `HTMLBlockWebView`.
///
/// It is a top-level web view, not an iframe, so the session cookies are first-party and WebKit's
/// third-party cookie blocking does not apply. Only trusted `https` pages load; links that open
/// a new window open in the browser. Vertical scrolling moves the document unless the area
/// under the pointer can still scroll that way, as scrolling chains out of an iframe.
@MainActor
final class HTMLBlockEmbedView: WKWebView, WKNavigationDelegate, WKUIDelegate {

    let embedURL: URL
    private var loadTask: Task<Void, Never>?
    private let messageProxy = HTMLBlockEmbedMessageProxy()
    /// Whether the area under the pointer can scroll up or down, as the page last reported.
    private(set) var canScrollUp = false
    private(set) var canScrollDown = false

    static let messageHandlerName = "folioEmbed"

    /// Reports whether the nearest scrollable ancestor of the element under the pointer (or the
    /// page) can scroll up or down. Runs in the client content world, out of the page's reach.
    static let scrollReportScript = """
        (() => {
          let x = -1, y = -1, last = '';
          const scrollable = (el) => {
            if (el === document.scrollingElement) return el.scrollHeight > el.clientHeight + 1;
            const overflow = getComputedStyle(el).overflowY;
            return (overflow === 'auto' || overflow === 'scroll' || overflow === 'overlay') && el.scrollHeight > el.clientHeight + 1;
          };
          const report = () => {
            let up = false, down = false;
            let el = x >= 0 ? document.elementFromPoint(x, y) : null;
            for (; el; el = el.parentElement) {
              if (!scrollable(el)) continue;
              up = up || el.scrollTop > 0;
              down = down || el.scrollTop + el.clientHeight < el.scrollHeight - 1;
              if (up && down) break;
            }
            const page = document.scrollingElement;
            if (page && scrollable(page)) {
              up = up || page.scrollTop > 0;
              down = down || page.scrollTop + page.clientHeight < page.scrollHeight - 1;
            }
            const state = (up ? 'u' : '') + (down ? 'd' : '');
            if (state !== last) { last = state; window.webkit.messageHandlers.\(messageHandlerName).postMessage({ up, down }); }
          };
          addEventListener('mousemove', (e) => { x = e.clientX; y = e.clientY; report(); }, { passive: true, capture: true });
          addEventListener('scroll', report, { passive: true, capture: true });
          addEventListener('resize', report);
          addEventListener('load', report);
          report();
        })();
        """

    init(url: URL) {
        embedURL = url
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = FolioEmbedDataStore.store
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let contentController = WKUserContentController()
        contentController.addUserScript(
            WKUserScript(source: Self.scrollReportScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient)
        )
        contentController.add(messageProxy, contentWorld: .defaultClient, name: Self.messageHandlerName)
        configuration.userContentController = contentController
        super.init(frame: .zero, configuration: configuration)
        messageProxy.owner = self
        navigationDelegate = self
        uiDelegate = self
        allowsBackForwardNavigationGestures = false
        allowsLinkPreview = false
        underPageBackgroundColor = .clear
        loadTask = Task { @MainActor [weak self] in
            await FolioEmbedDataStore.prepare()
            guard let self, !Task.isCancelled else { return }
            self.load(URLRequest(url: url))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func tearDown() {
        loadTask?.cancel()
        loadTask = nil
        messageProxy.owner = nil
        configuration.userContentController.removeAllScriptMessageHandlers()
        navigationDelegate = nil
        uiDelegate = nil
        stopLoading()
        removeFromSuperview()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        return Self.navigationPolicy(
            for: navigationAction.request.url,
            navigationType: navigationAction.navigationType,
            session: FolioWebSession.shared.settings,
            openExternally: { NSWorkspace.shared.open($0) }
        )
    }

    static func navigationPolicy(
        for url: URL?,
        navigationType: WKNavigationType,
        session: FolioWebSessionSettings,
        openExternally: (URL) -> Void = { _ in }
    ) -> WKNavigationActionPolicy {
        guard let url else { return .cancel }
        let scheme = url.scheme?.lowercased() ?? ""
        if ["about", "blob", "data"].contains(scheme) {
            return .allow
        }
        if scheme == "https" || scheme == "http" {
            if session.isTrusted(url) {
                return .allow
            }
            if navigationType == .linkActivated {
                openExternally(url)
            }
            return .cancel
        }
        return .cancel
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            NSWorkspace.shared.open(url)
        }
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        load(URLRequest(url: embedURL))
    }

    fileprivate func handleScrollReport(_ body: Any) {
        guard let report = body as? [String: Any] else { return }
        canScrollUp = (report["up"] as? Bool) ?? false
        canScrollDown = (report["down"] as? Bool) ?? false
    }

    /// True when a vertical scroll by `deltaY` (positive moves content down, toward the top)
    /// should move the document instead of this page.
    func passesVerticalScroll(deltaY: CGFloat) -> Bool {
        if deltaY > 0 { return !canScrollUp }
        if deltaY < 0 { return !canScrollDown }
        return false
    }

    override func scrollWheel(with event: NSEvent) {
        let isVertical = abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX)
        if isVertical, passesVerticalScroll(deltaY: event.scrollingDeltaY), let block = superview {
            block.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

/// Forwards scroll reports without the content controller retaining the embed view.
@MainActor
private final class HTMLBlockEmbedMessageProxy: NSObject, WKScriptMessageHandler {
    weak var owner: HTMLBlockEmbedView?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.handleScrollReport(message.body)
    }
}
