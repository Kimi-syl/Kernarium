// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import Darwin
import Foundation
import GhosttyTerminal
import SwiftUI
import UIKit

/// The guest serial console, rendered by Ghostty over a host-managed byte
/// stream: guest output is fed to the terminal, and the bytes the terminal
/// produces (encoded keys, pastes, and replies to the guest's queries) are
/// written back to the guest. No process is spawned. Grid resizes are
/// forwarded to the guest's resize agent over vsock (see
/// ConsoleResizeForwarder); without an agent they are dropped.
@MainActor
final class SerialConsoleController: ObservableObject {
    /// Receives the bytes the terminal sends to the guest. Ghostty calls it
    /// on its own I/O thread, in the order the input was produced.
    typealias InputSink = @Sendable (Data) -> Void

    /// The terminal configuration belongs to the application. No Ghostty
    /// configuration file of the user's is read, and the guest can neither
    /// copy to the host clipboard through OSC 52; reading it back asks.
    static let terminalConfiguration = TerminalConfiguration { builder in
        builder.withFontSize(Float(EmulatorConfiguration.consoleFontSize))
        builder.withCursorStyle(.block)
        builder.withCursorStyleBlink(true)
        builder.withCustom("clipboard-read", "ask")
        builder.withCustom("clipboard-write", "allow")
        // Ghostty's 50 MB default keeps about 49,000 lines of a full-screen
        // iPad console, and history stays uncompressed while output streams.
        // 10 MB still keeps about 9,300 such lines, and more on a narrower
        // screen.
        builder.withCustom("scrollback-limit-bytes", "10000000")
    }

    /// One colour scheme regardless of the system appearance.
    static let terminalTheme = TerminalTheme(light: .afterglow, dark: .afterglow)

    let session: InMemoryTerminalSession
    let terminal: TerminalController
    private let surfaceOptions: TerminalSurfaceOptions
    private weak var terminalView: TerminalView?
    /// Output that arrived while no terminal surface existed. The session
    /// itself would keep only the newest 1 MiB of it.
    private var pendingOutput = Data()
    private var isObserving = false
    /// Whether the terminal has keyboard focus, and with it the key bar and
    /// any software keyboard. A tap on the terminal changes it as well as
    /// the application's keyboard button.
    @Published private(set) var isFocused = false
    /// A long-press selection request from Ghostty, presented as a
    /// selectable text sheet by the console view. Ghostty owns the
    /// long-press detection and the viewport snapshot; the host only
    /// presents it, because the terminal surface itself has no
    /// UIKit selection UI.
    @Published var selectionRequest: TerminalTextSelectionRequest?
    private let resizeForwarder: ConsoleResizeForwarder
    private let inputSink: InputSink

    convenience init() {
        self.init(input: { SerialConsoleController.sendToGuest($0) })
        startObserving()
    }

    /// Creates a console whose input goes to `input` and which does not
    /// observe the runtime until `startObserving()` is called.
    init(input: @escaping InputSink) {
        inputSink = input
        let forwarder = ConsoleResizeForwarder()
        resizeForwarder = forwarder
        session = InMemoryTerminalSession(
            write: input,
            resize: { viewport in
                forwarder.forward(
                    columns: viewport.columns, rows: viewport.rows)
            }
        )
        terminal = TerminalController(
            configuration: Self.terminalConfiguration,
            theme: Self.terminalTheme
        )
        surfaceOptions = TerminalSurfaceOptions(backend: .inMemory(session))
    }

    func startObserving() {
        guard !isObserving else { return }
        isObserving = true
        // The loader delivers every chunk on the main queue, in the order the
        // guest wrote it; anything else is a broken contract, not a race.
        kernarium_runtime_loader_set_console_output_handler {
            @Sendable [weak self] data in
            MainActor.assumeIsolated {
                self?.receive(data)
            }
        }
    }

    func stopObserving() {
        guard isObserving else { return }
        isObserving = false
        kernarium_runtime_loader_set_console_output_handler(nil)
    }

    func makeTerminalView() -> TerminalView {
        let view = SerialConsoleTerminalView(frame: .zero)
        attach(view)
        return view
    }

    func attach(_ view: TerminalView) {
        terminalView = view
        view.delegate = self
        // The options come first: a controller installed on a view that
        // still carries the default options would build a surface that
        // executes a shell.
        view.configuration = surfaceOptions
        view.controller = terminal
    }

    func detach(_ view: TerminalView) {
        _ = view.resignFirstResponder()
        view.delegate = nil
        if terminalView === view {
            terminalView = nil
        }
    }

    /// Types text into the guest, as a command snippet does. Embedded
    /// newlines are dropped so a snippet cannot run half of itself;
    /// `run` appends the Enter a keyboard sends.
    func sendText(_ text: String, run: Bool) {
        var text = text.filter { $0 != "\n" && $0 != "\r" }
        guard !text.isEmpty else { return }
        if run {
            text += "\r"
        }
        inputSink(Data(text.utf8))
    }

    func becomeFirstResponder() {
        _ = terminalView?.acquireProgrammaticFocus()
    }

    func resignFirstResponder() {
        _ = terminalView?.resignFirstResponder()
    }

    func receive(_ data: Data) {
        guard !data.isEmpty else { return }
        // The debugging log keeps the guest's console even when no
        // surface exists yet, so a failed boot is exportable.
        KernariumLog.shared.recordConsole(data)
        guard terminalView?.surface != nil else {
            pendingOutput.append(data)
            if pendingOutput.count > 4_194_304 { pendingOutput.removeFirst(pendingOutput.count - 4_194_304) }
            return
        }
        session.receive(data)
    }

    nonisolated static func sendToGuest(_ data: Data) {
        let result = data.withUnsafeBytes { buffer -> Int32 in
            guard let baseAddress = buffer.baseAddress else { return 0 }
            return kernarium_runtime_loader_send_console_input(
                baseAddress,
                buffer.count
            )
        }
        if result != 0 {
            print("Kernarium: serial console input failed: \(result)")
        }
    }
}

extension SerialConsoleController: TerminalSurfaceLifecycleDelegate {
    func terminalDidAttachSurface(_: TerminalSurface) {
        guard !pendingOutput.isEmpty else { return }
        session.receive(pendingOutput)
        pendingOutput = Data()
    }

    func terminalDidDetachSurface() {}
}

extension SerialConsoleController: TerminalSurfaceOpenURLDelegate {
    /// Links in guest output are not opened on the host.
    func terminalDidRequestOpenURL(_: String, kind _: TerminalOpenURLKind) {}
}

extension SerialConsoleController:
    TerminalSurfaceTextSelectionRequestDelegate
{
    func terminalDidRequestTextSelection(
        _ request: TerminalTextSelectionRequest
    ) {
        selectionRequest = request
    }
}

extension SerialConsoleController: TerminalSurfaceFocusDelegate {
    /// Focus is the console's keyboard: the application's keyboard button
    /// follows it, and the console makes room for keyboard UI only while it
    /// has focus. UIKit does not report every focus change as a keyboard
    /// change.
    func terminalDidChangeFocus(_: Bool) {
        // Ghostty reports a loss of focus even when resigning failed.
        let focused = terminalView?.isFirstResponder ?? false
        if isFocused != focused {
            isFocused = focused
        }
        terminalView?.superview?.setNeedsLayout()
    }
}


/// The console's own key bar, replacing Ghostty's bundled accessory: the
/// bundled items cannot name the function and navigation keys, so the bar
/// is drawn here and presses go through `sendKey`, which encodes them for
/// the guest's terminal modes (application cursor keys included) and spends
/// armed sticky Ctrl/Alt exactly as typed input does.
final class SerialConsoleTerminalView: TerminalView {
    private lazy var keyBar: SerialConsoleKeyBar = {
        let bar = SerialConsoleKeyBar(frame: CGRect(x: 0, y: 0, width: 0, height: 48))
        bar.onKey = { [weak self] key in _ = self?.sendKey(key) }
        bar.onSticky = { [weak self] modifier in
            self?.toggleStickyModifier(modifier)
        }
        bar.onPaste = { [weak self] in
            guard let self, let text = UIPasteboard.general.string else { return }
            _ = paste(text: text)
        }
        return bar
    }()

    override var inputAccessoryView: UIView? { keyBar }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setStickyModifierChangeHandler { [weak self] in
            guard let self else { return }
            keyBar.refreshSticky(
                ctrl: stickyActivation(for: .ctrl),
                alt: stickyActivation(for: .alt)
            )
        }
        // Two-finger swipes move the cursor. One finger is a pan
        // classifier instead of a swipe recognizer: a swipe plus
        // require(toFail:) made Ghostty's scroll/zoom wait and feel
        // stuck. The pan recognizes simultaneously with Ghostty's
        // own recognizers and never cancels touches, so slow drags
        // scroll and pinch zooms immediately; only a fast, short,
        // mostly straight flick on release also sends an arrow.
        for (direction, key) in [
            (UISwipeGestureRecognizer.Direction.left, TerminalKey.arrowLeft),
            (.right, .arrowRight),
            (.up, .arrowUp),
            (.down, .arrowDown),
        ] {
            let swipe = UISwipeGestureRecognizer(
                target: self, action: #selector(handleCursorSwipe(_:))
            )
            swipe.direction = direction
            swipe.numberOfTouchesRequired = 2
            swipe.accessibilityLabel =
                "Cursor swipe \(direction) 2 finger"
            addGestureRecognizer(swipe)
            cursorSwipeKeys[ObjectIdentifier(swipe)] = key
        }
        let flick = UIPanGestureRecognizer(
            target: self, action: #selector(handleCursorFlick(_:))
        )
        flick.maximumNumberOfTouches = 1
        flick.cancelsTouchesInView = false
        flick.delegate = flickDelegate
        flick.accessibilityLabel = "Cursor flick"
        addGestureRecognizer(flick)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var cursorSwipeKeys: [ObjectIdentifier: TerminalKey] = [:]
    private let flickDelegate = FlickGestureDelegate()

    @objc private func handleCursorSwipe(_ swipe: UISwipeGestureRecognizer) {
        if let key = cursorSwipeKeys[ObjectIdentifier(swipe)] {
            _ = sendKey(key)
        }
    }

    /// A fast, short, mostly straight one-finger flick is an arrow;
    /// anything slower or longer was a scroll and sends nothing.
    @objc private func handleCursorFlick(_ pan: UIPanGestureRecognizer) {
        guard pan.state == .ended else { return }
        let velocity = pan.velocity(in: self)
        let translation = pan.translation(in: self)
        let speed = hypot(velocity.x, velocity.y)
        let distance = hypot(translation.x, translation.y)
        let threshold = UserDefaults.standard.double(
            forKey: "console.gestureSensitivity"
        )
        guard speed > (threshold > 0 ? threshold : 500), distance > 20, distance < 300 else { return }
        let horizontal = abs(translation.x) > abs(translation.y) * 1.5
        let vertical = abs(translation.y) > abs(translation.x) * 1.5
        let key: TerminalKey?
        if horizontal {
            key = translation.x > 0 ? .arrowRight : .arrowLeft
        } else if vertical {
            key = translation.y > 0 ? .arrowDown : .arrowUp
        } else {
            key = nil
        }
        if let key {
            _ = sendKey(key)
        }
    }
}

/// The flick classifier must never steal Ghostty's scroll,
/// selection, or pinch-zoom: everything recognizes together and
/// the flick only judges the gesture once it has ended. A separate
/// delegate object because TerminalView already conforms to
/// UIGestureRecognizerDelegate with a non-open method.
private final class FlickGestureDelegate: NSObject,
    UIGestureRecognizerDelegate
{
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

/// A horizontally scrolling row of terminal keys: Esc, Tab, sticky Ctrl
/// and Alt, arrows, Home/End/PgUp/PgDn, F1-F12, common symbols, paste.
final class SerialConsoleKeyBar: UIView {
    var onKey: ((TerminalKey) -> Void)?
    var onSticky: ((TerminalPublicStickyModifier) -> Void)?
    var onPaste: (() -> Void)?

    private var ctrlButton: UIButton?
    private var altButton: UIButton?

    override init(frame: CGRect) {
        super.init(frame: frame)
        autoresizingMask = .flexibleWidth
        backgroundColor = .secondarySystemBackground
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 6
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
        for item in Self.items {
            stack.addArrangedSubview(makeButton(item))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private enum Item {
        case key(String, TerminalKey, label: String)
        case sticky(String, TerminalPublicStickyModifier, label: String)
        case paste
    }

    private static let items: [Item] = [
        .key("Esc", .escape, label: "Escape"),
        .key("Tab", .tab, label: "Tab"),
        .sticky("Ctrl", .ctrl, label: "Control"),
        .sticky("Alt", .alt, label: "Option"),
        .key("\u{2190}", .arrowLeft, label: "Left Arrow"),
        .key("\u{2191}", .arrowUp, label: "Up Arrow"),
        .key("\u{2193}", .arrowDown, label: "Down Arrow"),
        .key("\u{2192}", .arrowRight, label: "Right Arrow"),
        .key("Home", .home, label: "Home"),
        .key("End", .end, label: "End"),
        .key("PgUp", .pageUp, label: "Page Up"),
        .key("PgDn", .pageDown, label: "Page Down"),
        .key("F1", .f1, label: "F1"),
        .key("F2", .f2, label: "F2"),
        .key("F3", .f3, label: "F3"),
        .key("F4", .f4, label: "F4"),
        .key("F5", .f5, label: "F5"),
        .key("F6", .f6, label: "F6"),
        .key("F7", .f7, label: "F7"),
        .key("F8", .f8, label: "F8"),
        .key("F9", .f9, label: "F9"),
        .key("F10", .f10, label: "F10"),
        .key("F11", .f11, label: "F11"),
        .key("F12", .f12, label: "F12"),
        .paste,
    ]

    private func makeButton(_ item: Item) -> UIButton {
        var configuration = UIButton.Configuration.gray()
        configuration.cornerStyle = .capsule
        configuration.contentInsets = NSDirectionalEdgeInsets(
            top: 6, leading: 12, bottom: 6, trailing: 12
        )
        let button = UIButton(configuration: configuration)
        button.titleLabel?.font = .systemFont(ofSize: 14, weight: .medium)
        switch item {
        case let .key(title, key, label):
            button.setTitle(title, for: .normal)
            button.accessibilityLabel = label
            button.addAction(UIAction { [weak self] _ in self?.onKey?(key) }, for: .touchUpInside)
        case let .sticky(title, modifier, label):
            button.setTitle(title, for: .normal)
            button.accessibilityLabel = label
            button.addAction(UIAction { [weak self] _ in self?.onSticky?(modifier) }, for: .touchUpInside)
            if modifier == .ctrl { ctrlButton = button } else { altButton = button }
        case .paste:
            button.setTitle("Paste", for: .normal)
            button.accessibilityLabel = "Paste"
            button.addAction(UIAction { [weak self] _ in self?.onPaste?() }, for: .touchUpInside)
        }
        return button
    }

    func refreshSticky(
        ctrl: TerminalPublicStickyActivation,
        alt: TerminalPublicStickyActivation
    ) {
        for (button, activation) in [(ctrlButton, ctrl), (altButton, alt)] {
            guard let button else { continue }
            button.configuration?.baseBackgroundColor =
                activation == .inactive ? nil : .systemBlue
            button.configuration?.baseForegroundColor =
                activation == .inactive ? nil : .white
        }
    }
}

/// How much of the console the keyboard's docked parts cover. The
/// application's content ignores the keyboard, so the console makes room for
/// it itself. Everything is in screen coordinates.
enum SerialConsoleKeyboardInset {
    /// The height at the bottom of `host` covered by keyboard UI docked at the
    /// bottom of the screen: the key bar, and a docked software keyboard with
    /// the bar on top of it. A floating keyboard, and a bar riding on one, is
    /// not docked. It overlaps the console wherever the user puts it, as it
    /// does every application, and leaves the rows alone.
    static func bottomInset(
        host: CGRect,
        screen: CGRect,
        obstructions: [CGRect]
    ) -> CGFloat {
        let tops = obstructions.filter { frame in
            !frame.isNull && !frame.isEmpty && frame.maxY >= screen.maxY - 1 && frame.minX < host.maxX
                && frame.maxX > host.minX
        }.map(\.minY)
        guard let top = tops.min() else { return 0 }
        return min(max(0, host.maxY - top), host.height)
    }
}

/// The console's terminal, sized to end where the keyboard's docked parts
/// begin, so its last row stays visible. The key bar is the terminal's input
/// accessory: it sits on a docked keyboard, and at the bottom of the screen
/// when the software keyboard floats or a hardware keyboard replaces it.
/// Keyboard notifications report a floating keyboard but not the bar below
/// it, so the bar is measured where it is.
final class SerialConsoleHostView: UIView {
    let terminal: TerminalView
    /// The keyboard's frame as last reported, in screen coordinates.
    private var keyboardFrame: CGRect?

    init(terminal: TerminalView) {
        self.terminal = terminal
        super.init(frame: .zero)
        addSubview(terminal)
        for name in [
            UIResponder.keyboardWillChangeFrameNotification,
            UIResponder.keyboardDidChangeFrameNotification,
            UIResponder.keyboardDidShowNotification,
            UIResponder.keyboardDidHideNotification,
        ] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(keyboardDidMove(_:)),
                name: name,
                object: nil
            )
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func keyboardDidMove(_ notification: Notification) {
        if let frame = notification.userInfo?[
            UIResponder.keyboardFrameEndUserInfoKey
        ] as? CGRect {
            keyboardFrame = frame
        }
        setNeedsLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let frame = CGRect(
            x: 0,
            y: 0,
            width: bounds.width,
            height: max(0, bounds.height - coveredHeight())
        )
        // Each change resizes the terminal's grid.
        if terminal.frame != frame {
            terminal.frame = frame
        }
    }

    /// Only a focused terminal has the key bar and a keyboard of its own.
    /// Any other keyboard UI overlaps the console; so does the console's own
    /// on its way out, which UIKit may still report where it was: a hardware
    /// keyboard's bar leaves with focus, reported at its last frame and with
    /// no hide notification.
    private func coveredHeight() -> CGFloat {
        guard let window, terminal.isFirstResponder else { return 0 }
        let space = window.screen.coordinateSpace
        var obstructions: [CGRect] = []
        if let keyboardFrame {
            obstructions.append(keyboardFrame)
        }
        if let bar = terminal.inputAccessoryView,
            bar.window != nil, !bar.isHidden
        {
            obstructions.append(bar.convert(bar.bounds, to: space))
        }
        return SerialConsoleKeyboardInset.bottomInset(
            host: convert(bounds, to: space),
            screen: space.bounds,
            obstructions: obstructions
        )
    }
}

struct SerialConsoleView: View {
    @ObservedObject var controller: SerialConsoleController
    let isVisible: Bool

    var body: some View {
        SerialConsoleRepresentable(controller: controller, isVisible: isVisible)
            .sheet(
                isPresented: Binding(
                    get: { controller.selectionRequest != nil },
                    set: { if !$0 { controller.selectionRequest = nil } }
                )
            ) {
                if let request = controller.selectionRequest {
                    SerialConsoleSelectionSheet(request: request)
                }
            }
    }
}

private struct SerialConsoleRepresentable: UIViewRepresentable {
    /// Carried by the terminal itself, the element that takes keyboard focus.
    static let accessibilityIdentifier = "serialConsoleView"

    let controller: SerialConsoleController
    /// A hidden console keeps parsing guest output but stops drawing.
    let isVisible: Bool

    func makeUIView(context: Context) -> SerialConsoleHostView {
        let view = SerialConsoleHostView(terminal: controller.makeTerminalView())
        view.terminal.accessibilityIdentifier = Self.accessibilityIdentifier
        view.terminal.setSurfaceVisible(isVisible)
        return view
    }

    func updateUIView(_ view: SerialConsoleHostView, context: Context) {
        controller.attach(view.terminal)
        view.terminal.setSurfaceVisible(isVisible)
    }

    static func dismantleUIView(
        _ view: SerialConsoleHostView,
        coordinator: ()
    ) {
        (view.terminal.delegate as? SerialConsoleController)?.detach(view.terminal)
    }
}

/// Forwards Ghostty grid resizes to the guest resize agent over vsock.
/// The console byte stream has no winsize channel, so the agent applies
/// TIOCSWINSZ to the guest's ttyS0 and the foreground process group gets
/// SIGWINCH. Protocol: one ASCII line "columns rows\n" per resize on a
/// long-lived stream to vsock port 1025. Images without the agent refuse
/// the connection; that is retried with backoff and never blocks typing.
final class ConsoleResizeForwarder: @unchecked Sendable {
    static let vsockPort: UInt32 = 1025

    private let queue = DispatchQueue(
        label: "kernarium.console-resize", qos: .utility)
    private var descriptor: Int32 = -1
    private var pending: (columns: UInt16, rows: UInt16)?
    private var lastSent: (columns: UInt16, rows: UInt16)?
    private var retryScheduled = false

    func forward(columns: UInt16, rows: UInt16) {
        guard columns > 0, rows > 0 else { return }
        queue.async { [self] in
            pending = (columns, rows)
            flush()
        }
    }

    private func flush() {
        guard let size = pending else { return }
        if let lastSent, lastSent == size { pending = nil; return }
        if descriptor < 0 {
            // Blocks up to the timeout; this queue is ours alone.
            let fd = kernarium_runtime_loader_connect_vsock(
                Self.vsockPort, 2000)
            guard fd >= 0 else { scheduleRetry(); return }
            descriptor = fd
            lastSent = nil
        }
        let line = "\(size.columns) \(size.rows)\n"
        var sent = 0
        let bytes = Array(line.utf8)
        while sent < bytes.count {
            let n = bytes.withUnsafeBufferPointer { write(descriptor, $0.baseAddress!.advanced(by: sent), bytes.count - sent) }
            if n <= 0 { break }
            sent += n
        }
        if sent == bytes.count {
            lastSent = size
            pending = nil
        } else {
            close(descriptor)
            descriptor = -1
            scheduleRetry()
        }
    }

    private func scheduleRetry() {
        guard !retryScheduled else { return }
        retryScheduled = true
        queue.asyncAfter(deadline: .now() + 2) { [self] in
            retryScheduled = false
            flush()
        }
    }
}

/// The long-press selection sheet: the viewport snapshot in a selectable
/// text view, pre-selected at Ghostty's anchor range, so the standard
/// iOS copy menu and drag handles work exactly as in other apps.
struct SerialConsoleSelectionSheet: View {
    let request: TerminalTextSelectionRequest
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SelectionTextView(request: request)
                .navigationTitle("Select text")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Copy") { UIPasteboard.general.string = request.text; dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }
}

private struct SelectionTextView: UIViewRepresentable {
    let request: TerminalTextSelectionRequest

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.text = request.text
        if let range = request.anchorRange,
            range.location + range.length <= (request.text as NSString).length
        {
            view.selectedRange = range
            view.scrollRangeToVisible(range)
        } else {
            view.selectAll(nil)
        }
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {}
}
