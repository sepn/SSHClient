import UIKit
import WebKit
import Combine

/// Hosts a WKWebView running xterm.js as the visible terminal surface, and
/// bridges it to a `Connection`.
///
/// Per-window model: the JS layer keeps one xterm.js instance per tmux
/// window (sentinel "__shell" for non-tmux), and only one is visible at a
/// time. Switching windows preserves scrollback per window.
///
/// Bridge contract (kept in sync with `WebTerm/index.html`):
///   JS -> Swift via webkit.messageHandlers.term:
///     { op: "ready" }               — xterm runtime is mounted, no window yet
///     { op: "data", d: <base64> }   — bytes the user typed (always active window)
///     { op: "resize", cols, rows }  — viewport-driven size change (active window)
///     { op: "selection", text }     — active window's selection changed
///     { op: "copy", text }          — response to __copySelection
///     { op: "openURL", url }        — web-links addon click
///   Swift -> JS via evaluateJavaScript:
///     window.__attachWindow(id)        — create-if-missing + show window `id`
///     window.__evictWindow(id)         — destroy window `id`
///     window.__feedWindow(id, <b64>)   — write bytes to window `id`'s xterm
///     window.__focus()                 — re-focus the active xterm input
///     window.__resize()                — re-fit the active xterm
///     window.__findNext(q, opts)       — search forward in active window
///     window.__findPrevious(q, opts)   — search backward in active window
///     window.__findClear()             — drop search decorations + selection
///     window.__copySelection()         — request a `copy` message back
///     window.__beginSelection(x, y)    — anchor a touch selection at point
///     window.__extendSelection(x, y)   — extend the anchored selection
///     window.__endSelection()          — drop the anchor (selection stays)
///     window.__adjustSelectionTo(...)  — drag-handle adjustment of one endpoint
///   JS -> Swift (continued):
///     { op: "selectionGeom", visible, startX, startY, endX, endY,
///                            startCol, startRow, endCol, endRow }
///                              — geometry of the current selection's endpoints
///                                in CSS coords; Swift positions handles from this
final class WebTerminalViewController: UIViewController {
    private let connection: Connection
    private var webView: WKWebView!
    private var keyBar: KeyBarView!
    private var keyBarBottom: NSLayoutConstraint!
    private var didStart = false
    private var ready = false
    /// Bytes that arrived before the JS layer was ready. Replayed in order
    /// once `ready` fires.
    private var pendingFeeds: [(windowID: String, data: Data)] = []
    /// Window-attach requests that arrived before ready. Only the *last*
    /// matters — replaying earlier ones is wasted work.
    private var pendingAttach: String?
    private var modifierObservers: Set<AnyCancellable> = []
    private var startHandle: SelectionHandleView!
    private var endHandle: SelectionHandleView!
    /// Most recent endpoint cell coords from the JS bridge. Snapshotted by
    /// a handle's pan recognizer at .began so the OTHER endpoint stays
    /// fixed as the user drags.
    private var lastStartCell: (col: Int, row: Int) = (0, 0)
    private var lastEndCell: (col: Int, row: Int) = (0, 0)

    init(connection: Connection) {
        self.connection = connection
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }
    deinit { NotificationCenter.default.removeObserver(self) }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(MessageHandlerProxy(target: self), name: "term")
        let prefs = WKWebpagePreferences()
        prefs.allowsContentJavaScript = true
        cfg.defaultWebpagePreferences = prefs

        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = self
        wv.scrollView.bounces = false
        wv.scrollView.alwaysBounceVertical = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.isOpaque = false
        wv.backgroundColor = .black
        wv.scrollView.backgroundColor = .black
        wv.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(wv)
        webView = wv

        // Touch selection — a long-press at 350ms anchors a selection,
        // subsequent drag extends it, release commits. Native recognizer
        // because two earlier JS-only approaches both broke against iOS's
        // gesture machinery: synthetic-mouse-event dispatch lost to iOS's
        // built-in text-selection recognizer (or got truncated by xterm's
        // mid-touch refresh), and a JS touchstart polyfill that did
        // preventDefault to win arbitration ended up killing native
        // scrolling and lost mid-drag preview. A UIKit recognizer wins
        // arbitration cleanly and lets us call term.select() through
        // evaluateJavaScript outside any touch-event context.
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleTerminalLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        longPress.allowableMovement = 14
        longPress.delegate = self
        wv.addGestureRecognizer(longPress)

        // Drag handles for editing the selection. Positioned and shown by
        // the `selectionGeom` JS->Swift message; hidden when no selection.
        startHandle = SelectionHandleView(side: .start) { [weak self] handle, gr in
            self?.handleSelectionHandlePan(handle, gr)
        }
        endHandle = SelectionHandleView(side: .end) { [weak self] handle, gr in
            self?.handleSelectionHandlePan(handle, gr)
        }
        view.addSubview(startHandle)
        view.addSubview(endHandle)

        let bar = KeyBarView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.onBytes = { [weak self] bytes in
            self?.connection.send(bytes)
        }
        bar.onToggleCtrl = { [weak self] in
            guard let self else { return }
            self.connection.ctrlArmed.toggle()
        }
        bar.onToggleAlt = { [weak self] in
            guard let self else { return }
            self.connection.metaArmed.toggle()
        }
        view.addSubview(bar)
        keyBar = bar

        connection.$ctrlArmed
            .receive(on: DispatchQueue.main)
            .sink { [weak self] armed in self?.keyBar?.ctrlArmed = armed }
            .store(in: &modifierObservers)
        connection.$metaArmed
            .receive(on: DispatchQueue.main)
            .sink { [weak self] armed in self?.keyBar?.altArmed = armed }
            .store(in: &modifierObservers)

        let bottom = bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        keyBarBottom = bottom
        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: view.topAnchor),
            wv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            wv.bottomAnchor.constraint(equalTo: bar.topAnchor),

            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 40),
            bottom,
        ])

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)),
                       name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        nc.addObserver(self, selector: #selector(keyboardWillHide(_:)),
                       name: UIResponder.keyboardWillHideNotification, object: nil)

        if let url = Bundle.main.url(forResource: "index", withExtension: "html") {
            wv.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }

        connection.onWindowFeed = { [weak self] id, data in
            self?.feedWindow(id: id, data: data)
        }
        connection.onWindowAttach = { [weak self] id in
            self?.attachWindow(id: id)
        }
        connection.onWindowEvict = { [weak self] id in
            self?.evictWindow(id: id)
        }
        connection.onWindowReset = { [weak self] id in
            self?.resetWindow(id: id)
        }
        connection.hostKeyPresenter = { [weak self] prompt, decide in
            self?.presentHostKeyPrompt(prompt, decide: decide)
        }
    }

    @objc private func keyboardWillChangeFrame(_ note: Notification) {
        clearKeyboardAssistant()
        guard let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        let viewFrameInWindow = view.convert(view.bounds, to: nil)
        let intrusion = max(0, viewFrameInWindow.maxY - frame.minY)
        let safeBottom = view.safeAreaInsets.bottom
        keyBarBottom.constant = -(max(0, intrusion - safeBottom))
        UIView.animate(withDuration: duration) { self.view.layoutIfNeeded() }
    }

    @objc private func keyboardWillHide(_ note: Notification) {
        let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        keyBarBottom.constant = 0
        UIView.animate(withDuration: duration) { self.view.layoutIfNeeded() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        webView?.evaluateJavaScript("window.__focus && window.__focus()", completionHandler: nil)
    }

    // MARK: Bridge — Connection drives these

    private func attachWindow(id: String) {
        guard ready else {
            // Last write wins — earlier attaches are wasted if a newer one
            // arrived before JS came up.
            pendingAttach = id
            return
        }
        let escaped = jsEscape(id)
        webView.evaluateJavaScript("window.__attachWindow('\(escaped)')", completionHandler: nil)
    }

    private func feedWindow(id: String, data: Data) {
        guard ready else {
            pendingFeeds.append((id, data))
            return
        }
        let b64 = data.base64EncodedString()
        let escaped = jsEscape(id)
        webView.evaluateJavaScript("window.__feedWindow('\(escaped)', '\(b64)')", completionHandler: nil)
    }

    private func evictWindow(id: String) {
        // Even if the JS layer isn't ready yet, evicting a never-created
        // window is a no-op on the JS side, so we don't need to queue.
        guard ready else { return }
        let escaped = jsEscape(id)
        webView.evaluateJavaScript("window.__evictWindow('\(escaped)')", completionHandler: nil)
    }

    private func resetWindow(id: String) {
        guard ready else { return }
        let escaped = jsEscape(id)
        webView.evaluateJavaScript("window.__resetWindow('\(escaped)')", completionHandler: nil)
    }

    /// Escape a window id for inline JS-string embedding. tmux window ids are
    /// `@<n>`, but our sentinel is `__shell`; neither needs heavy escaping —
    /// belt-and-suspenders to keep this safe if we ever route richer ids.
    private func jsEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "'", with: "\\'")
    }

    /// Encode arbitrary (potentially user-typed) text as a JS/JSON string
    /// literal — including the surrounding quotes. Used for search queries,
    /// which may contain newlines, quotes, or U+2028/U+2029.
    private func jsStringLiteral(_ s: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        if let data = try? encoder.encode(s), let lit = String(data: data, encoding: .utf8) {
            return lit
        }
        return "\"\""
    }

    fileprivate func handleMessage(_ body: [String: Any]) {
        guard let op = body["op"] as? String else { return }
        switch op {
        case "ready":
            ready = true
            // Drain pending: attach first (so feeds land in the right term),
            // then replay buffered bytes in order.
            let initialID = pendingAttach ?? connection.initialWindowID
            pendingAttach = nil
            attachWindow(id: initialID)
            let feeds = pendingFeeds
            pendingFeeds.removeAll()
            for f in feeds { feedWindow(id: f.windowID, data: f.data) }
        case "data":
            if let b64 = body["d"] as? String, let data = Data(base64Encoded: b64) {
                connection.send(ArraySlice([UInt8](data)))
            }
        case "resize":
            let cols = body["cols"] as? Int ?? 80
            let rows = body["rows"] as? Int ?? 24
            // First resize after the initial attach is our cue to start the
            // SSH connection — we now know real cols/rows. Subsequent resizes
            // are container changes (rotation, keyboard) and just propagate.
            if !didStart {
                didStart = true
                connection.start(cols: cols, rows: rows)
            } else {
                connection.resize(cols: cols, rows: rows)
            }
        case "selection":
            connection.selectionText = (body["text"] as? String) ?? ""
        case "selectionGeom":
            applySelectionGeom(body)
        case "copy":
            if let text = body["text"] as? String, !text.isEmpty {
                UIPasteboard.general.string = text
            }
        case "openURL":
            if let s = body["url"] as? String,
               let url = URL(string: s),
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                UIApplication.shared.open(url)
            }
        default:
            break
        }
    }

    // MARK: Search / copy — SwiftUI calls these via the VC cache.

    func findNext(query: String, caseSensitive: Bool = false, incremental: Bool = false) {
        guard ready else { return }
        let q = jsStringLiteral(query)
        let opts = "{ caseSensitive: \(caseSensitive ? "true" : "false"), incremental: \(incremental ? "true" : "false") }"
        webView.evaluateJavaScript("window.__findNext(\(q), \(opts))", completionHandler: nil)
    }

    func findPrevious(query: String, caseSensitive: Bool = false) {
        guard ready else { return }
        let q = jsStringLiteral(query)
        let opts = "{ caseSensitive: \(caseSensitive ? "true" : "false") }"
        webView.evaluateJavaScript("window.__findPrevious(\(q), \(opts))", completionHandler: nil)
    }

    func clearFind() {
        guard ready else { return }
        // Drop the search decorations + selection, then hand focus back to
        // the terminal so the next keystroke goes to the shell instead of
        // the dismissed find bar.
        webView.evaluateJavaScript("window.__findClear(); window.__focus && window.__focus()", completionHandler: nil)
    }

    func copySelection() {
        guard ready else { return }
        webView.evaluateJavaScript("window.__copySelection()", completionHandler: nil)
    }

    private func applySelectionGeom(_ body: [String: Any]) {
        guard let visible = body["visible"] as? Bool, visible,
              let sx = body["startX"] as? Double,
              let sy = body["startY"] as? Double,
              let ex = body["endX"] as? Double,
              let ey = body["endY"] as? Double,
              let sCol = body["startCol"] as? Int,
              let sRow = body["startRow"] as? Int,
              let eCol = body["endCol"] as? Int,
              let eRow = body["endRow"] as? Int else {
            startHandle?.isHidden = true
            endHandle?.isHidden = true
            return
        }
        lastStartCell = (sCol, sRow)
        lastEndCell = (eCol, eRow)
        startHandle.center = CGPoint(x: sx, y: sy)
        endHandle.center = CGPoint(x: ex, y: ey)
        startHandle.isHidden = false
        endHandle.isHidden = false
        // Keep handles on top — view stacking can be reordered by other
        // additions during scene lifecycle.
        view.bringSubviewToFront(startHandle)
        view.bringSubviewToFront(endHandle)
    }

    private func handleSelectionHandlePan(_ handle: SelectionHandleView, _ gr: UIPanGestureRecognizer) {
        switch gr.state {
        case .began:
            // The handle being dragged moves; the OTHER endpoint stays
            // fixed for the duration of the drag.
            handle.fixedCell = handle.side == .start ? lastEndCell : lastStartCell
        case .changed:
            guard let fixed = handle.fixedCell else { return }
            let loc = gr.location(in: webView)
            let x = String(format: "%.1f", loc.x)
            let y = String(format: "%.1f", loc.y)
            webView.evaluateJavaScript(
                "window.__adjustSelectionTo(\(fixed.col),\(fixed.row),\(x),\(y))",
                completionHandler: nil)
        case .ended, .cancelled, .failed:
            handle.fixedCell = nil
        default:
            break
        }
    }

    @objc private func handleTerminalLongPress(_ gr: UILongPressGestureRecognizer) {
        guard ready else { return }
        let loc = gr.location(in: webView)
        // UIKit points map 1:1 to CSS pixels in our WKWebView (no zoom).
        let x = String(format: "%.1f", loc.x)
        let y = String(format: "%.1f", loc.y)
        switch gr.state {
        case .began:
            webView.evaluateJavaScript("window.__beginSelection(\(x),\(y))", completionHandler: nil)
        case .changed:
            webView.evaluateJavaScript("window.__extendSelection(\(x),\(y))", completionHandler: nil)
        case .ended, .cancelled, .failed:
            webView.evaluateJavaScript("window.__endSelection()", completionHandler: nil)
        default:
            break
        }
    }

    private func presentHostKeyPrompt(_ prompt: HostKeyPrompt, decide: @escaping (Bool) -> Void) {
        let title: String
        let message: String
        let trustTitle: String
        switch prompt {
        case .unknown(let host, let port, let fingerprint):
            title = "Unknown host"
            message = "First time connecting to \(host):\(port).\n\nFingerprint:\n\(fingerprint)\n\nTrust this key?"
            trustTitle = "Trust"
        case .changed(let host, let port, let stored, let current):
            title = "⚠️ HOST KEY CHANGED"
            message = "The host key for \(host):\(port) does not match the one previously trusted. This could indicate a man-in-the-middle attack.\n\nStored:\n\(stored)\n\nReceived:\n\(current)\n\nTrust the new key?"
            trustTitle = "Trust new key"
        }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Reject", style: .cancel) { _ in decide(false) })
        alert.addAction(UIAlertAction(title: trustTitle, style: .default) { _ in decide(true) })
        present(alert, animated: true)
    }
}

extension WebTerminalViewController: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.evaluateJavaScript("window.__resize && window.__resize()", completionHandler: nil)
        webView.evaluateJavaScript("window.__focus && window.__focus()", completionHandler: nil)
        clearKeyboardAssistant()
        webView.suppressDefaultInputAccessoryView()
    }

    private func clearKeyboardAssistant() {
        guard let contentView = findContentView(in: webView) else { return }
        contentView.inputAssistantItem.leadingBarButtonGroups = []
        contentView.inputAssistantItem.trailingBarButtonGroups = []
    }

    private func findContentView(in view: UIView) -> UIView? {
        let name = String(describing: type(of: view))
        if name.hasPrefix("WKContent") { return view }
        for sub in view.subviews {
            if let found = findContentView(in: sub) { return found }
        }
        return nil
    }
}

extension WebTerminalViewController: UIGestureRecognizerDelegate {
    /// Make the terminal long-press wait for any selection-handle pan to
    /// fail before firing. Without this, touching a handle would race
    /// the 350ms long-press timer and could start a brand-new selection
    /// at the handle's position instead of dragging that endpoint.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        gestureRecognizer is UILongPressGestureRecognizer
            && other.view is SelectionHandleView
    }
}

/// Filled-dot grab handle at one end of a terminal selection. The view
/// itself is a wider invisible square (~36pt) for an easy hit target; the
/// visible dot is a 12pt circle inside. Position is set externally by
/// the view controller after each `selectionGeom` message from JS.
final class SelectionHandleView: UIView {
    enum Side { case start, end }
    let side: Side
    /// Snapshotted on .began by the owning VC — the cell of the OTHER
    /// endpoint, which must stay fixed for the duration of the drag.
    var fixedCell: (col: Int, row: Int)?

    private static let hit: CGFloat = 36
    private static let dot: CGFloat = 12
    private let onPan: (SelectionHandleView, UIPanGestureRecognizer) -> Void

    init(side: Side, onPan: @escaping (SelectionHandleView, UIPanGestureRecognizer) -> Void) {
        self.side = side
        self.onPan = onPan
        super.init(frame: CGRect(x: 0, y: 0, width: Self.hit, height: Self.hit))
        backgroundColor = .clear
        isHidden = true
        let inset = (Self.hit - Self.dot) / 2
        let dotView = UIView(frame: CGRect(x: inset, y: inset, width: Self.dot, height: Self.dot))
        dotView.backgroundColor = .systemBlue
        dotView.layer.cornerRadius = Self.dot / 2
        dotView.isUserInteractionEnabled = false
        addSubview(dotView)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        addGestureRecognizer(pan)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func handlePan(_ gr: UIPanGestureRecognizer) {
        onPan(self, gr)
    }
}

/// WKScriptMessageHandler retains its target strongly. Going through a thin
/// proxy with a weak reference avoids a retain cycle that would otherwise
/// keep the view controller alive for the life of the WKWebViewConfiguration.
private final class MessageHandlerProxy: NSObject, WKScriptMessageHandler {
    weak var target: WebTerminalViewController?
    init(target: WebTerminalViewController) { self.target = target }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        target?.handleMessage(body)
    }
}
