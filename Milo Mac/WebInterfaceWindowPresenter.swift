import AppKit
import WebKit

/// Presents Milō's own web interface (the one the Pi serves) in a window of its own, opened
/// from the panel's "Open Milō Interface…" row.
///
/// The window has no title bar: the page fills it edge to edge and only the three window
/// buttons float over it. That needs nothing from the frontend:
///
/// - In the desktop layout nothing interactive sits under the buttons (x ≈ 8–72, y ≈ 6–22
///   pt). The source views start their navigation header 48 px from the top and left edges;
///   the full-screen player's cover starts at (24, 24), just below them. Only the mobile
///   layout (narrower than 1024 px with an aspect ratio ≤ 4/3) tightens those margins to
///   16/24 px, so `minimumContentSize` keeps the window out of it.
/// - The frontend reaches its backend through `window.location.hostname` (the WebSocket on
///   port 8000), so it works whether the page is loaded by name or by IP. It is not taken for
///   the Pi's own touchscreen either: the kiosk is recognised by `localhost` alone.
@MainActor
enum WebInterfaceWindowPresenter {
    private static var controller: WebInterfaceWindowController?

    /// `url` is the address the app already talks to (the resolved IPv4 when there is one),
    /// so the page does not have to resolve `milo.local` again through mDNS.
    static func show(url: URL) {
        if let controller {
            controller.showWindow()
            return
        }

        let created = WebInterfaceWindowController(url: url)
        controller = created
        created.onClose = { controller = nil }
        created.showWindow()
    }

    /// Settings changed the zoom: an open window follows at once.
    static func zoomDidChange() {
        controller?.applyZoom()
    }
}

/// How large the Milō interface is drawn in its window, chosen in Settings
/// ("Interface size"). It is the web view's `pageZoom`, the same thing as ⌘+/⌘− in a
/// browser: the page lays itself out for a viewport of `window size ÷ zoom` CSS pixels.
///
/// Local to this Mac, and unrelated to the backend's `ui_scale`: that one is the device
/// scale factor of Milō's own touchscreen kiosk, which this window must not change.
@MainActor
enum WebInterfaceZoom {
    /// Stops rather than a continuous range, like the frontend's own scale presets. The top
    /// one is bounded by the window's minimum width (1024 CSS px × zoom, see
    /// `WebInterfaceWindowController.minimumContentSize`): 1.25 already asks for 1280 pt,
    /// and a 13-inch MacBook Air is 1470 pt wide at its default resolution.
    static let presets: [Double] = [0.8, 0.9, 1.0, 1.1, 1.15, 1.2, 1.25]

    static var current: Double {
        let stored = UserDefaults.standard.double(forKey: DefaultsKey.webInterfaceZoom)
        // 0 when never set; anything off the list (an older stop, a hand edit) falls back.
        return presets.contains(stored) ? stored : 1.0
    }

    static func set(_ zoom: Double) {
        guard presets.contains(zoom), zoom != current else { return }
        UserDefaults.standard.set(zoom, forKey: DefaultsKey.webInterfaceZoom)
        WebInterfaceWindowPresenter.zoomDidChange()
    }
}

@MainActor
final class WebInterfaceWindowController: NSObject, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate,
                                          WKScriptMessageHandler {
    /// The frontend's desktop layout starts at 1024 px wide (see the type's comment above).
    /// Those are CSS pixels, so the window's minimum in points grows with the zoom.
    private static func minimumContentSize(zoom: Double) -> NSSize {
        NSSize(width: (1024 * zoom).rounded(.up), height: (640 * zoom).rounded(.up))
    }

    private static func defaultContentSize(zoom: Double) -> NSSize {
        NSSize(width: (1280 * zoom).rounded(), height: (800 * zoom).rounded())
    }
    private static let frameAutosaveName = "MiloWebInterfaceWindow"

    private let url: URL
    private var window: NSWindow?

    var onClose: (() -> Void)?

    init(url: URL) {
        self.url = url
        super.init()
    }

    func showWindow() {
        if let window {
            bringToFront(window)
            return
        }

        let zoom = WebInterfaceZoom.current
        let defaultSize = Self.defaultContentSize(zoom: zoom)
        let webView = WKWebView(frame: NSRect(origin: .zero, size: defaultSize),
                                configuration: WKWebViewConfiguration())
        webView.pageZoom = zoom
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.autoresizingMask = [.width, .height]

        let container = NSView(frame: webView.frame)
        container.addSubview(webView)

        // The page takes every click, so the window would have nothing left to be dragged
        // by: this strip, over the top of the page, gives it one. It is as tall as the band
        // the window buttons sit in, where the page puts nothing interactive. The rest of
        // the page's background moves the window too, through the page (`installBackgroundDrag`).
        let dragStrip = WindowDragStrip(frame: NSRect(
            x: 0, y: container.bounds.height - WindowDragStrip.height,
            width: container.bounds.width, height: WindowDragStrip.height))
        dragStrip.autoresizingMask = [.width, .minYMargin]
        container.addSubview(dragStrip)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false)
        // Hidden, but still what the Window menu, Mission Control and VoiceOver name it.
        window.title = L("menu.title")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.contentView = container
        window.contentMinSize = Self.minimumContentSize(zoom: zoom)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.tabbingMode = .disallowed

        // Where and how large it was last time; centred at the default size the first time.
        if !window.setFrameUsingName(Self.frameAutosaveName) {
            window.center()
        }
        window.setFrameAutosaveName(Self.frameAutosaveName)
        // The saved frame may come from a smaller zoom, and AppKit does not hold a restored
        // frame to `contentMinSize`.
        growToMinimumSize(window)

        self.window = window
        self.webView = webView
        installBackgroundDrag()
        bringToFront(window)
        // On screen, the title bar has its final layout: the pill can be fitted to the buttons
        // before the page loads, so it is there from the first frame.
        installButtonsPill()
        webView.load(URLRequest(url: url))
    }

    // MARK: - Zoom

    /// Applies the zoom chosen in Settings to the open window: the page, its minimum size
    /// (growing the window if it is now below it) and the pill, whose CSS pixels shrink or
    /// grow with the zoom while the buttons it sits under stay put.
    fileprivate func applyZoom() {
        guard let window, let webView else { return }
        let zoom = WebInterfaceZoom.current
        window.contentMinSize = Self.minimumContentSize(zoom: zoom)
        growToMinimumSize(window)
        webView.pageZoom = zoom
        installButtonsPill()
    }

    /// Grows the window to its minimum content size, keeping its top-left corner where it
    /// is, then nudges it back on screen if that pushed it past the right or bottom edge.
    private func growToMinimumSize(_ window: NSWindow) {
        // Full screen fills the screen whatever the zoom; it is left alone.
        guard !window.styleMask.contains(.fullScreen) else { return }
        let minimum = window.contentMinSize
        let content = window.contentRect(forFrameRect: window.frame)
        guard content.width < minimum.width || content.height < minimum.height else { return }

        var grown = content
        grown.size.width = max(content.width, minimum.width)
        grown.size.height = max(content.height, minimum.height)
        grown.origin.y = content.maxY - grown.height
        var frame = window.frameRect(forContentRect: grown)
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            frame.origin.x = max(visible.minX, min(frame.minX, visible.maxX - frame.width))
            frame.origin.y = max(visible.minY, min(frame.minY, visible.maxY - frame.height))
        }
        window.setFrame(frame, display: true)
    }

    // MARK: - The pill under the window buttons

    /// The space between the window buttons and the edge of the pill under them, equal on
    /// every side so it stays a stadium.
    private static let buttonsPillPadding: CGFloat = 6
    private static let buttonsPillID = "milo-mac-window-buttons"

    private var webView: WKWebView?

    /// A pill of glass under the three window buttons, so they stay legible over whatever
    /// the page puts there — the full-screen player's cover runs right under them.
    ///
    /// It is drawn by the page, not by AppKit: a WKWebView's content is rendered by another
    /// process, and neither `NSGlassEffectView` nor `NSVisualEffectView` sees it — both only
    /// drew their tint, a flat grey pill, and a dark one whenever the Mac's appearance and
    /// Milō's own theme differed. So the app injects an element wearing the frontend's own
    /// `.glass-shell`, the material of its dock and volume bar: it blurs the page behind it
    /// and follows Milō's theme (`data-theme`, not the Mac's), with nothing to change in the
    /// frontend. Should that class ever be renamed, the pill only goes transparent; the
    /// buttons stay.
    ///
    /// The title bar is drawn above the page, so AppKit keeps drawing and handling the
    /// buttons on top of the pill as usual (hover symbols, option-click on the green one).
    ///
    /// Called again when the zoom changes: the script is replaced for the next page loads
    /// and run once on the page already there, which updates the existing pill in place.
    private func installButtonsPill() {
        guard let points = buttonsPillFrame(), let webView else { return }
        // The buttons are in points; the page counts CSS pixels, which the zoom scales.
        let zoom = webView.pageZoom
        let frame = CGRect(x: points.minX / zoom, y: points.minY / zoom,
                           width: points.width / zoom, height: points.height / zoom)
        let script = """
        (() => {
          let pill = document.getElementById('\(Self.buttonsPillID)');
          if (!pill) {
            pill = document.createElement('div');
            pill.id = '\(Self.buttonsPillID)';
            pill.className = 'glass-shell';
            pill.setAttribute('aria-hidden', 'true');
            document.body.appendChild(pill);
          }
          const display = pill.style.display;
          pill.style.cssText = 'position: fixed; left: \(frame.minX)px; top: \(frame.minY)px; '
            + 'width: \(frame.width)px; height: \(frame.height)px; '
            + 'border-radius: \(frame.height / 2)px; pointer-events: none; z-index: 2147483647;';
          pill.style.display = display;
        })();
        """
        let contentController = webView.configuration.userContentController
        // There is no removing one script: all go, and the background drag's comes back.
        contentController.removeAllUserScripts()
        contentController.addUserScript(
            WKUserScript(source: Self.backgroundDragScript, injectionTime: .atDocumentStart,
                         forMainFrameOnly: true))
        contentController.addUserScript(
            WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        if webView.url != nil {
            webView.evaluateJavaScript(script)
        }
    }

    /// The buttons' bounds plus the padding, from the content view's top-left, in points
    /// (CSS pixels only at 100 %: `installButtonsPill` divides by the zoom). Anchored to the top-left like
    /// the buttons themselves, so a resize never moves it.
    private func buttonsPillFrame() -> CGRect? {
        guard let window, let container = window.contentView else { return nil }
        let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        let frames = buttons.compactMap { type -> NSRect? in
            guard let button = window.standardWindowButton(type),
                  let superview = button.superview else { return nil }
            return superview.convert(button.frame, to: container)
        }
        guard let first = frames.first else { return nil }
        let union = frames.dropFirst().reduce(first) { $0.union($1) }
            .insetBy(dx: -Self.buttonsPillPadding, dy: -Self.buttonsPillPadding)
            .integral
        return CGRect(x: union.minX, y: container.bounds.height - union.maxY,
                      width: union.width, height: union.height)
    }

    /// In full screen the title bar, buttons included, slides away: the pill goes with it.
    private func setButtonsPillHidden(_ hidden: Bool) {
        webView?.evaluateJavaScript("""
        document.getElementById('\(Self.buttonsPillID)')?.style.setProperty('display', '\(hidden ? "none" : "block")');
        """)
    }

    /// Same bargain as Settings (see `SettingsWindowController.bringToFront`): a Dock icon
    /// for as long as a real window of ours is open, which is what lets it come in front of
    /// other apps' windows.
    private func bringToFront(_ window: NSWindow) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        setButtonsPillHidden(true)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        setButtonsPillHidden(false)
    }

    func windowWillClose(_ notification: Notification) {
        removeBackgroundDrag()
        window = nil
        AppActivation.windowWillClose(notification.object as? NSWindow)
        onClose?()
    }

    // MARK: - Dragging the window by the page's background

    private static let backgroundDragMessage = "miloWindowDrag"

    /// The last left mouse-down in this window: `performDrag(with:)` wants the event that
    /// began the drag, and by the time the page has said it landed on its background, AppKit
    /// has already handed that event to the web view.
    private var lastMouseDown: NSEvent?
    private var mouseDownMonitor: Any?

    /// A mouse-down on the page's background moves the window, as on any Mac window whose
    /// content is its own title bar (Music, Weather).
    ///
    /// Only the page knows what lies under the pointer, and a WKWebView answers
    /// asynchronously, so the page reports it: the script below sees the mouse-down first (a
    /// capture listener on `window`) and posts a message when nothing it would act on lies
    /// under it. The message arrives a few milliseconds later, the button still down, and the
    /// window takes over the drag from the mouse-down kept here.
    private func installBackgroundDrag() {
        guard let window, let webView else { return }
        // Weakly: the content controller keeps its handlers, and this controller keeps the
        // web view that keeps the content controller.
        let contentController = webView.configuration.userContentController
        contentController.add(WeakScriptMessageHandler(self), name: Self.backgroundDragMessage)
        // `installButtonsPill` replaces every user script, so it adds this one back as well.
        contentController.addUserScript(
            WKUserScript(source: Self.backgroundDragScript, injectionTime: .atDocumentStart,
                         forMainFrameOnly: true))
        mouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self, weak window] event in
            MainActor.assumeIsolated {
                if let window, event.window === window {
                    self?.lastMouseDown = event
                }
            }
            return event
        }
    }

    private func removeBackgroundDrag() {
        if let mouseDownMonitor {
            NSEvent.removeMonitor(mouseDownMonitor)
        }
        mouseDownMonitor = nil
        lastMouseDown = nil
        webView?.configuration.userContentController
            .removeScriptMessageHandler(forName: Self.backgroundDragMessage)
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == Self.backgroundDragMessage,
              let window, let mouseDown = lastMouseDown,
              !window.styleMask.contains(.fullScreen),
              // Released already (a quick click): there is nothing left to drag.
              NSEvent.pressedMouseButtons & 1 != 0,
              // Only the mouse-down the page is answering, never an old one.
              ProcessInfo.processInfo.systemUptime - mouseDown.timestamp < 1
        else { return }
        lastMouseDown = nil
        window.performDrag(with: mouseDown)
    }

    /// Decides, in the page, whether a mouse-down landed on the background. Not when it
    /// lands on anything the frontend acts on:
    ///
    /// - a control, a link, a field, anything focusable or with an ARIA role;
    /// - an element with a Vue listener on it or on an ancestor (`_vei`, where Vue 3 keeps an
    ///   element's listeners): most of the frontend's tappable rows and cards are plain
    ///   `div`s with an `@click`, which nothing else tells apart from the background;
    /// - a pointer other than the arrow, which the page sets over what it makes clickable;
    /// - an open modal (its backdrop closes it, its body scrolls) and Lyrics, which owns
    ///   its swipes;
    /// - the bottom `.swipe-reveal-band`: a drag up from there opens the Dock (a mouse too,
    ///   from a document-level listener), so it must stay the page's.
    ///
    /// Anything that is not recognised stays the page's: a background it misses only does
    /// not move the window, while a control taken for background would stop working.
    private static let backgroundDragScript = """
    (() => {
      const interactive = 'a, button, input, select, textarea, label, summary, video, audio, '
        + 'iframe, [contenteditable]:not([contenteditable="false"]), [tabindex], [role], '
        + '[draggable="true"], .modal-overlay, .lyrics-view, .sleep-shield';
      const hasVueListener = (el) => {
        for (let node = el; node && node !== document.documentElement; node = node.parentElement) {
          if (node._vei && Object.values(node._vei).some(Boolean)) return true;
        }
        return false;
      };
      const inRevealBand = (x, y) => [...document.querySelectorAll('.swipe-reveal-band')].some((band) => {
        const r = band.getBoundingClientRect();
        return x >= r.left && x <= r.right && y >= r.top && y <= r.bottom;
      });
      window.addEventListener('mousedown', (e) => {
        if (e.button !== 0 || e.detail > 1 || e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return;
        const target = e.target instanceof Element ? e.target : null;
        if (!target || target.closest(interactive) || hasVueListener(target)) return;
        const cursor = getComputedStyle(target).cursor;
        if (cursor !== 'auto' && cursor !== 'default') return;
        if (inRevealBand(e.clientX, e.clientY)) return;
        window.webkit?.messageHandlers?.\(WebInterfaceWindowController.backgroundDragMessage)?.postMessage(null);
      }, true);
    })();
    """

    // MARK: - Links that leave Milō

    /// The interface stays Milō's: a link to anywhere else (a streaming service, a station's
    /// website) opens in the default browser instead of replacing the interface in this
    /// window, which has no address bar and no way back.
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let target = navigationAction.request.url,
              navigationAction.targetFrame?.isMainFrame ?? true,
              !isMilo(target)
        else {
            decisionHandler(.allow)
            return
        }
        if let scheme = target.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) {
            NSWorkspace.shared.open(target)
        }
        decisionHandler(.cancel)
    }

    /// `target="_blank"` and `window.open`: never a second web view, the browser instead.
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let target = navigationAction.request.url {
            NSWorkspace.shared.open(target)
        }
        return nil
    }

    private func isMilo(_ target: URL) -> Bool {
        if target.scheme == "about" || target.scheme == "blob" || target.scheme == "data" {
            return true
        }
        return target.host?.lowercased() == url.host?.lowercased()
    }
}

/// The invisible band along the top of the web interface's window that moves the window
/// (and zooms it on a double-click, as a title bar would).
private final class WindowDragStrip: NSView {
    /// The band the window buttons sit in; the page has nothing clickable there.
    static let height: CGFloat = 24

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            Self.performTitleBarDoubleClick(on: window)
        } else {
            window?.performDrag(with: event)
        }
    }

    /// What a title bar does on a double-click, per System Settings › Desktop & Dock
    /// ("Double-click a window's title bar to"): zoom (the default), minimise, or nothing.
    private static func performTitleBarDoubleClick(on window: NSWindow?) {
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window?.performMiniaturize(nil)
        case "None": break
        default: window?.performZoom(nil)
        }
    }
}

/// Holds the controller weakly for `WKUserContentController`, which keeps its message
/// handlers strongly.
@MainActor
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

/// The activation policy follows the app's real windows: `.regular` (a Dock icon) while
/// Settings or the web interface is open, `.accessory` (menu bar only) once the last of them
/// closes. Closing one must not take the Dock icon away from the other.
@MainActor
enum AppActivation {
    static func windowWillClose(_ closing: NSWindow?) {
        let anotherIsOpen = NSApp.windows.contains { window in
            window !== closing
                && window.styleMask.contains(.titled)
                && (window.isVisible || window.isMiniaturized)
        }
        if !anotherIsOpen {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}
