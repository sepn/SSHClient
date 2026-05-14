import UIKit

/// Custom accessory bar shown above the WKWebView terminal. Each button
/// either sends literal bytes to the connection or toggles a sticky modifier
/// (Ctrl/Alt). Sticky modifiers are visually highlighted while armed and
/// disarmed automatically by `Connection.send` after the next keystroke.
///
/// The bar lives at the bottom of `WebTerminalViewController.view` and is
/// pushed up above the keyboard when the keyboard appears (via the keyboard
/// frame observer in the view controller). It stays visible when the
/// keyboard is hidden, so users can still send Ctrl-C, Esc, arrow keys, etc.
/// from any state.
final class KeyBarView: UIView {
    /// Send raw bytes to the connection (bypasses xterm.js, goes straight to
    /// `Connection.send`). The connection's send path applies any armed
    /// Ctrl/Alt modifier before forwarding to SSH/tmux.
    var onBytes: ((ArraySlice<UInt8>) -> Void)?
    /// Toggle the connection's Ctrl-armed flag (sticky one-shot).
    var onToggleCtrl: (() -> Void)?
    /// Toggle the connection's Alt-armed flag (sticky one-shot).
    var onToggleAlt: (() -> Void)?

    /// Mirrored from the connection so the buttons can show their armed state.
    var ctrlArmed: Bool = false { didSet { ctrlButton.setArmed(ctrlArmed) } }
    var altArmed: Bool = false { didSet { altButton.setArmed(altArmed) } }

    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private let ctrlButton = KeyButton(title: "ctrl", style: .modifier)
    private let altButton = KeyButton(title: "alt", style: .modifier)

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }

    private func setup() {
        backgroundColor = UIColor(white: 0.10, alpha: 1.0)

        // Hairline separator at the top.
        let hairline = UIView()
        hairline.backgroundColor = UIColor(white: 1.0, alpha: 0.08)
        hairline.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hairline)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = true
        scrollView.contentInset = UIEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        addSubview(scrollView)

        stack.axis = .horizontal
        stack.spacing = 6
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)

        // Layout. Bar height is ~40 (set by the host's height constraint);
        // scroll view fills it; stack hugs the scroll view's content size.
        NSLayoutConstraint.activate([
            hairline.topAnchor.constraint(equalTo: topAnchor),
            hairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            hairline.heightAnchor.constraint(equalToConstant: 0.5),

            scrollView.topAnchor.constraint(equalTo: hairline.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),

            stack.topAnchor.constraint(equalTo: scrollView.topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: -2),
            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            stack.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor, constant: -4),
        ])

        populate()
    }

    private func populate() {
        // Order roughly mirrors what's reachable on a US-layout terminal: control
        // keys first, then movement, then symbols often eaten by the iOS keyboard
        // autocomplete/autocorrect layer.
        let items: [Item] = [
            .literal("esc", [0x1B]),
            .literal("tab", [0x09]),
            .modifierCtrl,
            .modifierAlt,
            .literal("←", [0x1B, 0x5B, 0x44]),
            .literal("↓", [0x1B, 0x5B, 0x42]),
            .literal("↑", [0x1B, 0x5B, 0x41]),
            .literal("→", [0x1B, 0x5B, 0x43]),
            .literal("~", [0x7E]),
            .literal("/", [0x2F]),
            .literal("|", [0x7C]),
            .literal("-", [0x2D]),
            .literal("`", [0x60]),
            // Convenience: send Ctrl-C as a single tap (no need to arm Ctrl
            // first). Useful enough that it earns a dedicated button.
            .literalLabeled("⌃C", [0x03]),
        ]

        for item in items {
            let button: KeyButton
            switch item {
            case .literal(let title, let bytes):
                button = KeyButton(title: title, style: .literal)
                button.action = { [weak self] in self?.onBytes?(ArraySlice(bytes)) }
            case .literalLabeled(let title, let bytes):
                button = KeyButton(title: title, style: .literal)
                button.action = { [weak self] in self?.onBytes?(ArraySlice(bytes)) }
            case .modifierCtrl:
                button = ctrlButton
                button.action = { [weak self] in self?.onToggleCtrl?() }
            case .modifierAlt:
                button = altButton
                button.action = { [weak self] in self?.onToggleAlt?() }
            }
            stack.addArrangedSubview(button)
        }
    }

    private enum Item {
        case literal(String, [UInt8])
        case literalLabeled(String, [UInt8])
        case modifierCtrl
        case modifierAlt
    }
}

/// Pill-shaped button used in the key bar. Two visual styles: regular
/// "literal" keys, and "modifier" keys which can be highlighted when armed.
private final class KeyButton: UIButton {
    enum Style { case literal, modifier }

    var action: (() -> Void)?
    private let style: Style

    init(title: String, style: Style) {
        self.style = style
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setTitle(title, for: .normal)
        titleLabel?.font = UIFont.monospacedSystemFont(ofSize: 14, weight: .medium)
        contentEdgeInsets = UIEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
        layer.cornerRadius = 6
        layer.cornerCurve = .continuous
        setArmed(false)
        addTarget(self, action: #selector(tapped), for: .touchUpInside)
        // Minimum tap target.
        heightAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true
        widthAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func tapped() {
        // Subtle haptic without pulling in UIFeedbackGenerator overhead.
        UISelectionFeedbackGenerator().selectionChanged()
        action?()
    }

    func setArmed(_ armed: Bool) {
        switch style {
        case .literal:
            backgroundColor = UIColor(white: 0.22, alpha: 1.0)
            setTitleColor(UIColor(white: 0.95, alpha: 1.0), for: .normal)
        case .modifier:
            if armed {
                backgroundColor = UIColor.systemBlue
                setTitleColor(.white, for: .normal)
            } else {
                backgroundColor = UIColor(white: 0.22, alpha: 1.0)
                setTitleColor(UIColor(white: 0.95, alpha: 1.0), for: .normal)
            }
        }
    }
}
