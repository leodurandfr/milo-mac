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
}

@MainActor
final class WebInterfaceWindowController: NSObject, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate {
    /// The frontend's desktop layout starts at 1024 px wide (see the type's comment above).
    private static let minimumContentSize = NSSize(width: 1024, height: 640)
    private static let defaultContentSize = NSSize(width: 1280, height: 800)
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

        let webView = WKWebView(frame: NSRect(origin: .zero, size: Self.defaultContentSize),
                                configuration: WKWebViewConfiguration())
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.autoresizingMask = [.width, .height]

        let container = NSView(frame: webView.frame)
        container.addSubview(webView)

        // The page takes every click, so the window would have nothing left to be dragged
        // by: this strip, over the top of the page, gives it one. It is as tall as the band
        // the window buttons sit in, where the page puts nothing interactive.
        let dragStrip = WindowDragStrip(frame: NSRect(
            x: 0, y: container.bounds.height - WindowDragStrip.height,
            width: container.bounds.width, height: WindowDragStrip.height))
        dragStrip.autoresizingMask = [.width, .minYMargin]
        container.addSubview(dragStrip)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false)
        // Hidden, but still what the Window menu, Mission Control and VoiceOver name it.
        window.title = L("menu.title")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.contentView = container
        window.contentMinSize = Self.minimumContentSize
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.tabbingMode = .disallowed

        // Where and how large it was last time; centred at the default size the first time.
        if !window.setFrameUsingName(Self.frameAutosaveName) {
            window.center()
        }
        window.setFrameAutosaveName(Self.frameAutosaveName)

        self.window = window
        self.webView = webView
        bringToFront(window)
        // On screen, the title bar has its final layout: the pill can be fitted to the buttons
        // before the page loads, so it is there from the first frame.
        installButtonsPill()
        webView.load(URLRequest(url: url))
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
    private func installButtonsPill() {
        guard let frame = buttonsPillFrame(), let webView else { return }
        let script = """
        (() => {
          if (document.getElementById('\(Self.buttonsPillID)')) return;
          const pill = document.createElement('div');
          pill.id = '\(Self.buttonsPillID)';
          pill.className = 'glass-shell';
          pill.setAttribute('aria-hidden', 'true');
          pill.style.cssText = 'position: fixed; left: \(frame.minX)px; top: \(frame.minY)px; '
            + 'width: \(frame.width)px; height: \(frame.height)px; '
            + 'border-radius: \(frame.height / 2)px; pointer-events: none; z-index: 2147483647;';
          document.body.appendChild(pill);
        })();
        """
        webView.configuration.userContentController.addUserScript(
            WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
    }

    /// The buttons' bounds plus the padding, in the page's coordinates (from the top-left,
    /// in CSS pixels, which are points at the default zoom). Anchored to the top-left like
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
        window = nil
        AppActivation.windowWillClose(notification.object as? NSWindow)
        onClose?()
    }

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
