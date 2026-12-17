// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import Combine

@MainActor
private final class NavigationWindowReference {
    weak var window: NSWindow?
}

@MainActor
struct AgentNavigation: View {
    @ObservedObject var model: AgentMonitorModel
    @State private var windowReference = NavigationWindowReference()
    var body: some View {
        Picker("Agents view", selection: Binding(get: { model.page }, set: { page in
            // Several displays can mount this tab; only the one clicked takes focus.
            model.optionsFocusWindow = page == .needsInput && model.isAlive ? windowReference.window : nil
            model.navigate(page)
        })) {
            Text("Sessions").tag(AgentMonitorModel.Page.sessions)
            Text("Needs input").tag(AgentMonitorModel.Page.needsInput)
        }
        .pickerStyle(.segmented).controlSize(.mini).labelsHidden()
        .font(.system(size: 10, design: .monospaced))
        .frame(width: 132).disabled(!model.isAlive)
        .background(NavigationWindow { windowReference.window = $0 })
    }
}

@MainActor
private struct NavigationWindow: NSViewRepresentable {
    var onWindow: (NSWindow?) -> Void
    final class View: NSView {
        var onWindow: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let window = window
            DispatchQueue.main.async { [weak self] in self?.onWindow?(window) }
        }
    }
    func makeNSView(context: Context) -> View {
        let view = View()
        view.onWindow = onWindow
        return view
    }
    func updateNSView(_ view: View, context: Context) { view.onWindow = onWindow }
}

@MainActor
struct NeedsInputView: NSViewRepresentable {
    let model: AgentMonitorModel
    let compact: Bool
    func makeNSView(context: Context) -> NeedsInputPane { NeedsInputPane(model: model, compact: compact) }
    // The pane observes the model itself; SwiftUI updates would only refresh it twice.
    func updateNSView(_ view: NeedsInputPane, context: Context) {}
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
enum AnswerStatusStyle {
    static let lilac = NSColor(red: 169 / 255, green: 184 / 255, blue: 245 / 255, alpha: 1)
    static let mint = NSColor(red: 127 / 255, green: 220 / 255, blue: 192 / 255, alpha: 1)
    static let coral = NSColor(red: 255 / 255, green: 138 / 255, blue: 128 / 255, alpha: 1)
    static let muted = NSColor(white: 0.55, alpha: 1)

    /// nil means neutral (an unanswered question).
    static func color(_ status: AgentMonitorModel.Status) -> NSColor? {
        switch status {
        case .open: nil
        case .notifyOnly, .closed: muted
        case .answer(let phase):
            switch phase {
            case .sending, .accepted: lilac
            case .delivered: mint
            case .failed, .rejected: coral
            case .unconfirmed: muted
            }
        }
    }

    static func pulses(_ status: AgentMonitorModel.Status) -> Bool {
        status == .answer(.sending) || status == .answer(.accepted)
    }

    static func explanation(_ status: AgentMonitorModel.Status) -> String? {
        switch status {
        case .open: nil
        case .notifyOnly: "Notification only — this device can't answer it. Answer from the device that received the question."
        case .closed(.sessionMovedOn): "Closed — the session moved on before this was answered."
        case .closed(.sessionRemoved): "Closed — the session ended before this was answered."
        case .closed(.hubRestarted): "Closed — the hub restarted and no longer knows this question."
        case .closed(.withdrawn): "Closed — answered at the agent."
        case .answer(let phase):
            switch phase {
            case .sending: "Sending…"
            case .accepted: "Accepted — waiting for the agent's adapter to confirm receipt."
            case .delivered: "Delivered — the agent's adapter received it. That is not proof the agent acted on it."
            case .failed: "Failed — terminal. The agent has to ask again; this is not retried."
            case .rejected(let reason): "Not accepted by the hub — \(reason)"
            case .unconfirmed: "Unconfirmed — no delivery status arrived. It may or may not have reached the agent, and it won't be retried."
            }
        }
    }

    static func text(_ text: String, color: NSColor?, range: NSRange, font: NSFont, neutral: NSColor) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: neutral])
        if let color { result.addAttribute(.foregroundColor, value: color, range: range) }
        return result
    }
}

@MainActor
private final class AnswerStatusDot: NSView {
    var color: NSColor?
    var pulses = false
    var isAlive = false
    private var windowObservation: AnyCancellable?
    private let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 2.5
        identifier = .init("answer-status-dot")
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("unavailable") }
    func update() {
        if isHidden != (color == nil) { isHidden = color == nil }
        layer?.backgroundColor = color?.cgColor
        let animate = pulses && isAlive && !reduceMotion && window?.isVisible == true && !isHiddenOrHasHiddenAncestor
        if animate {
            if layer?.animation(forKey: "pulse") == nil {
                let animation = CABasicAnimation(keyPath: "opacity")
                animation.fromValue = 1; animation.toValue = 0.25
                animation.duration = 0.6; animation.autoreverses = true
                animation.repeatCount = .infinity
                layer?.add(animation, forKey: "pulse")
            }
        } else {
            layer?.removeAnimation(forKey: "pulse")
        }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservation = nil
        if let window {
            windowObservation = NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification, object: window).sink { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            }
        }
        update()
    }
    override func viewDidHide() { super.viewDidHide(); update() }
    override func viewDidUnhide() { super.viewDidUnhide(); update() }
}

@MainActor
final class QuestionRow: NSView {
    let title = NSTextField(labelWithString: "")
    let metadata = NSTextField(labelWithString: "")
    var onSelect: (() -> Void)?
    override var isFlipped: Bool { true }
    init(title text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        title.stringValue = text
        title.font = .monospacedSystemFont(ofSize: 10, weight: .bold)
        title.textColor = .white
        title.maximumNumberOfLines = 1
        title.lineBreakMode = .byTruncatingTail
        metadata.font = .monospacedSystemFont(ofSize: 9, weight: .regular)
        metadata.textColor = NSColor(white: 0.48, alpha: 1)
        metadata.lineBreakMode = .byTruncatingTail
        addSubview(title); addSubview(metadata)
        setAccessibilityElement(true); setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError("unavailable") }
    override func layout() {
        super.layout()
        title.frame = NSRect(x: 7, y: 8, width: max(0, bounds.width - 14), height: 14)
        metadata.frame = NSRect(x: 7, y: 26, width: max(0, bounds.width - 14), height: 13)
    }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseDown(with event: NSEvent) { onSelect?() }
    override func accessibilityPerformPress() -> Bool { onSelect?(); return true }
    func select(_ selected: Bool) {
        layer?.backgroundColor = (selected ? NSColor(red: 22 / 255, green: 22 / 255, blue: 24 / 255, alpha: 1) : .clear).cgColor
        layer?.cornerRadius = 4
        setAccessibilityValue(selected ? "Selected" : "")
    }
}

@MainActor
final class OptionRow: NSView {
    let label = NSTextField(wrappingLabelWithString: "")
    var onHighlight: (() -> Void)?
    var onFocus: (() -> Void)?
    var onSubmit: (() -> Void)?
    var inputEnabled = true
    override var acceptsFirstResponder: Bool { true }
    override var needsPanelToBecomeKey: Bool { true }
    override var isFlipped: Bool { true }
    init(text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        label.frame = .zero
        label.stringValue = text
        label.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        label.textColor = .white
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(text)
    }
    required init?(coder: NSCoder) { fatalError("unavailable") }
    override func layout() {
        super.layout()
        guard bounds.width > 14, bounds.height > 12 else { label.frame = .zero; return }
        label.frame = bounds.insetBy(dx: 7, dy: 6)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { onHighlight?() }
    override func mouseDown(with event: NSEvent) { guard inputEnabled else { return }; onHighlight?(); onFocus?(); onSubmit?() }
    override func accessibilityPerformPress() -> Bool { guard inputEnabled else { return false }; onHighlight?(); onFocus?(); onSubmit?(); return true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    func highlight(_ selected: Bool) {
        layer?.backgroundColor = NSColor(white: selected ? 0.22 : 0.075, alpha: 1).cgColor
        layer?.cornerRadius = 4
        setAccessibilityValue(inputEnabled ? (selected ? "Highlighted" : "") : "Answered; submission disabled")
        setAccessibilityEnabled(inputEnabled)
    }
}

@MainActor
final class OptionsScrollView: NSScrollView {
    var onArrow: ((Int) -> Void)?
    var onTab: (() -> Void)?
    var onSubmit: (() -> Void)?
    var inputEnabled = true
    override var acceptsFirstResponder: Bool { true }
    override var needsPanelToBecomeKey: Bool { true }
    func focus() {
        guard inputEnabled else { return }
        window?.makeKey(); window?.makeFirstResponder(self)
    }
    override func becomeFirstResponder() -> Bool {
        // NSScrollView normally forwards focus to its document view. Here the
        // scroll view itself handles arrow-key navigation.
        return true
    }
    override func mouseDown(with event: NSEvent) {
        guard inputEnabled else { return }
        focus(); super.mouseDown(with: event)
    }
    override func keyDown(with event: NSEvent) {
        // Tab still works after answering, so focus can leave the review panel.
        if event.keyCode == 48 {
            onTab?()
            return
        }
        guard inputEnabled else { return }
        if event.keyCode == 125 { onArrow?(1) }
        else if event.keyCode == 126 { onArrow?(-1) }
        else if event.keyCode == 36 || event.keyCode == 76 { onSubmit?() }
        else { super.keyDown(with: event) }
    }
    func ensureVisible(_ row: NSView) {
        let visible = contentView.bounds
        var y = visible.minY
        if row.frame.height > visible.height || row.frame.minY < visible.minY { y = row.frame.minY }
        else if row.frame.maxY > visible.maxY { y = row.frame.maxY - visible.height }
        contentView.scroll(to: NSPoint(x: 0, y: y))
        reflectScrolledClipView(contentView)
    }
}

@MainActor
final class ReplyTextView: NSTextView {
    override var needsPanelToBecomeKey: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty {
            ("Type a reply…" as NSString).draw(at: NSPoint(x: textContainerInset.width + 5, y: textContainerInset.height),
                withAttributes: [.font: font!, .foregroundColor: NSColor.gray])
        }
    }
}

/// Needs input: question list (regular) or picker (compact), then the selected
/// question's prompt above its options or answer review.
///
/// Rendering has one path: any model change schedules a single `refresh()` on
/// the next main-loop turn, which updates views and marks layout as needed.
/// Everything that was rendered is keyed by request ID, never list position.
@MainActor
final class NeedsInputPane: NSView, NSTextViewDelegate {
    let model: AgentMonitorModel
    let compact: Bool
    let questions = NSScrollView()
    let prompt = NSScrollView()
    let options = OptionsScrollView()
    private let questionDocument = FlippedView()
    private let optionDocument = FlippedView()
    private let promptLabel = NSTextField(wrappingLabelWithString: "")
    private let header = NSTextField(labelWithString: "")
    private let picker = NSPopUpButton()
    private let send = NSButton(title: "Send reply", target: nil, action: nil)
    private let review = NSTextField(wrappingLabelWithString: "")
    private let statusDot = AnswerStatusDot(frame: .zero)
    let reply = ReplyTextView()
    let replyScroll = NSScrollView()
    private var observation: AnyCancellable?
    private var ageTimer: Timer?
    private var rows: [OptionRow] = []
    private var questionRows: [QuestionRow] = []
    private var listIDs: [UUID] = []
    private var renderedQuestionID: UUID?
    private var renderedStatus: AgentMonitorModel.Status?
    private var refreshScheduled = false
    private var focusOptionsAfterRefresh = false
    override var isFlipped: Bool { true }

    init(model: AgentMonitorModel, compact: Bool) {
        self.model = model; self.compact = compact
        super.init(frame: .zero)
        identifier = .init("needs-input")
        for (scroll, name) in [(questions, "question-list"), (prompt, "question-scroll"), (options, "options-scroll")] {
            scroll.identifier = .init(name)
            scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
            scroll.drawsBackground = false
            scroll.borderType = .noBorder
            scroll.focusRingType = .none
            scroll.clipsToBounds = true; scroll.contentView.clipsToBounds = true
            addSubview(scroll)
        }
        questions.documentView = questionDocument
        options.documentView = optionDocument
        promptLabel.frame = .zero
        promptLabel.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        promptLabel.textColor = .white
        promptLabel.isSelectable = true
        let promptDocument = FlippedView()
        promptDocument.addSubview(promptLabel); prompt.documentView = promptDocument
        header.font = .monospacedSystemFont(ofSize: 9, weight: .regular)
        header.textColor = .secondaryLabelColor
        header.identifier = .init("answer-header")
        addSubview(header)
        picker.font = .monospacedSystemFont(ofSize: 9, weight: .regular)
        picker.target = self; picker.action = #selector(pickQuestion)
        addSubview(picker)
        send.font = .monospacedSystemFont(ofSize: 8, weight: .regular)
        send.isEnabled = false
        send.target = self; send.action = #selector(sendReply)
        send.identifier = .init("send-reply")
        addSubview(send)
        review.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        review.textColor = .white
        review.isSelectable = true
        review.identifier = .init("answer-review")
        optionDocument.addSubview(review)
        optionDocument.addSubview(statusDot)
        reply.identifier = .init("reply-text")
        reply.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        reply.textColor = .white
        reply.delegate = self
        reply.focusRingType = .none
        reply.isRichText = false
        reply.isHorizontallyResizable = false
        reply.isVerticallyResizable = true
        reply.autoresizingMask = [.width]
        reply.textContainerInset = NSSize(width: 4, height: 2)
        reply.textContainer?.widthTracksTextView = true
        reply.textContainer?.containerSize = NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude)
        reply.backgroundColor = NSColor(white: 0.075, alpha: 1)
        replyScroll.documentView = reply
        replyScroll.hasVerticalScroller = true
        replyScroll.autohidesScrollers = true
        replyScroll.borderType = .noBorder
        replyScroll.focusRingType = .none
        optionDocument.addSubview(replyScroll)
        options.onTab = { [weak self] in
            guard let self, self.model.isAlive else { return }
            if !self.model.canAnswer {
                // The editor is hidden once answered; move to something still visible.
                self.window?.makeFirstResponder(self.compact ? self.picker : self.promptLabel)
            } else if !self.reply.isHidden {
                self.window?.makeFirstResponder(self.reply)
            }
        }
        options.onArrow = { [weak self] delta in
            guard let self, self.model.isAlive else { return }
            self.model.moveOption(delta)
            // Highlight now rather than next turn so scrolling follows the key.
            self.refreshHighlights()
            if self.model.highlight == self.rows.count {
                self.options.ensureVisible(self.replyScroll)
                self.window?.makeFirstResponder(self.reply)
            } else if self.rows.indices.contains(self.model.highlight) {
                self.options.ensureVisible(self.rows[self.model.highlight])
            }
        }
        options.onSubmit = { [weak self] in
            guard let self else { return }
            self.model.submitChoice(self.model.highlight)
        }
        observation = model.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("unavailable") }

    // MARK: Refresh

    /// objectWillChange fires before the value changes, so read the model on the
    /// next turn. Bursts of changes collapse into one refresh.
    func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in self?.refresh() }
    }

    func refresh() {
        refreshScheduled = false
        rebuildListIfNeeded()
        picker.isEnabled = model.isAlive
        for (row, question) in zip(questionRows, model.questions) {
            let status = model.status(of: question)
            let metadata = status.label + " · " + model.origin(of: question) + " · " + Age.text(since: question.receivedAt)
            row.select(question.id == model.selectedID)
            row.metadata.attributedStringValue = AnswerStatusStyle.text(metadata, color: AnswerStatusStyle.color(status), range: NSRange(location: 0, length: status.label.utf16.count), font: row.metadata.font!, neutral: NSColor(white: 0.48, alpha: 1))
            row.title.textColor = status == .open ? .white : NSColor(white: 0.65, alpha: 1)
            row.setAccessibilityLabel(question.request.prompt + ", " + status.label)
        }
        for (index, question) in model.questions.enumerated() {
            picker.item(at: index)?.title = "Q\(model.questions.count - index) · " + question.request.title + " · " + model.status(of: question).label
        }

        guard let question = model.selected else {
            // Nothing to show. The SwiftUI tab shows its own empty state.
            for view in [prompt, options, header, send] as [NSView] { view.isHidden = true }
            renderedQuestionID = nil
            return
        }
        for view in [prompt, options, header] as [NSView] { view.isHidden = false }
        let status = model.status(of: question)
        if renderedQuestionID != question.id {
            renderedQuestionID = question.id
            renderedStatus = nil
            promptLabel.stringValue = question.request.prompt
            rebuildOptionRows(for: question.request)
            prompt.contentView.scroll(to: .zero)
        }
        if let index = model.questions.firstIndex(where: { $0.id == question.id }) { picker.selectItem(at: index) }

        options.inputEnabled = model.canAnswer
        let open = status == .open
        rows.forEach { $0.isHidden = !open; $0.inputEnabled = model.canAnswer }
        let offersReply = question.request.replyActionID != nil
        send.isHidden = !offersReply || !open
        send.isEnabled = model.canSend
        reply.isEditable = model.canAnswer
        reply.isSelectable = model.isAlive
        reply.isHidden = !offersReply || !open
        replyScroll.isHidden = reply.isHidden
        if reply.string != model.draft {
            reply.string = model.draft
            reply.needsDisplay = true
            replyScroll.contentView.scroll(to: .zero)
        }

        let color = AnswerStatusStyle.color(status)
        let headerText = open ? "↑↓ · Enter submits" : status.label
        header.attributedStringValue = AnswerStatusStyle.text(headerText, color: color, range: NSRange(location: 0, length: headerText.utf16.count), font: header.font!, neutral: .secondaryLabelColor)
        statusDot.color = color
        statusDot.pulses = AnswerStatusStyle.pulses(status)
        statusDot.isAlive = model.isAlive
        statusDot.update()
        review.isHidden = open
        if let explanation = AnswerStatusStyle.explanation(status) {
            var text = explanation
            if let answer = model.answers[question.id] {
                let answerText = answer.body.payload.text
                    ?? question.request.options.first { $0.choice.id == answer.body.payload.choice_id }?.choice.label ?? ""
                text += "\n\nYour answer:\n" + answerText
            }
            review.attributedStringValue = AnswerStatusStyle.text(text, color: color, range: NSRange(location: 0, length: explanation.utf16.count), font: review.font!, neutral: .white)
        }
        refreshHighlights()
        needsLayout = true
        if renderedStatus != status {
            renderedStatus = status
            options.contentView.scroll(to: .zero)
        }
        focusIfRequested()
    }

    private func rebuildListIfNeeded() {
        let ids = model.questions.map(\.id)
        guard ids != listIDs else { return }
        listIDs = ids
        questionRows.forEach { $0.removeFromSuperview() }
        picker.removeAllItems()
        questionRows = model.questions.map { question in
            let id = question.id
            picker.addItem(withTitle: question.request.title)
            let row = QuestionRow(title: question.request.title)
            row.onSelect = { [weak self] in self?.choose(id) }
            questionDocument.addSubview(row)
            return row
        }
        needsLayout = true
    }

    private func rebuildOptionRows(for request: InteractionRequest) {
        rows.forEach { $0.removeFromSuperview() }
        rows = request.options.enumerated().map { index, option in
            let row = OptionRow(text: "\(index + 1). " + option.choice.label)
            row.identifier = .init("option-\(index)")
            row.onHighlight = { [weak self] in
                guard let self, self.model.isAlive else { return }
                self.model.highlightOption(index); self.refreshHighlights()
            }
            row.onSubmit = { [weak self] in self?.model.submitChoice(index) }
            row.onFocus = { [weak self] in
                guard let self, self.model.isAlive else { return }
                self.options.focus()
            }
            optionDocument.addSubview(row)
            return row
        }
        options.contentView.scroll(to: .zero)
    }

    private func refreshHighlights() { for (index, row) in rows.enumerated() { row.highlight(index == model.highlight) } }

    // MARK: Actions and focus

    private func choose(_ id: UUID) {
        guard model.isAlive else { return }
        model.select(id)
        // Focus after the refresh has enabled (or disabled) the new options.
        focusOptionsAfterRefresh = true
        scheduleRefresh()
    }

    @objc private func pickQuestion() {
        let index = picker.indexOfSelectedItem
        guard model.questions.indices.contains(index) else { return }
        choose(model.questions[index].id)
    }

    @objc private func sendReply() { model.submitReply() }

    private func focusIfRequested() {
        if focusOptionsAfterRefresh {
            focusOptionsAfterRefresh = false
            options.focus()
        }
        if let window, model.isAlive, model.optionsFocusWindow === window {
            // Descendants may not have their window until this mount finishes.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window, self.model.isAlive,
                      self.model.optionsFocusWindow === window else { return }
                self.model.optionsFocusWindow = nil
                self.options.focus()
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        ageTimer?.invalidate()
        ageTimer = nil
        if window != nil {
            // Keeps "3m" ages current while mounted; stops when removed.
            ageTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            }
        }
        focusIfRequested()
    }

    func textDidChange(_ notification: Notification) {
        model.setDraft(reply.string)
        reply.needsDisplay = true
        send.isEnabled = model.canSend
    }
    func textDidBeginEditing(_ notification: Notification) { model.highlightOption(rows.count); refreshHighlights() }
    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        // Newlines and arrows stay native editing, never submission or navigation.
        if (selector == #selector(NSResponder.insertBacktab(_:)) || selector == #selector(NSResponder.insertTab(_:))), model.isAlive {
            model.highlightOption(max(0, rows.count - 1)); refreshHighlights(); options.focus()
            return true
        }
        return false
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        guard bounds.width > 1, bounds.height > 1, bounds.width.isFinite, bounds.height.isFinite else { return }
        let left = compact ? 0 : bounds.width * 0.3
        questions.isHidden = compact; picker.isHidden = !compact
        questions.frame = NSRect(x: 0, y: 0, width: left, height: bounds.height)
        for (index, row) in questionRows.enumerated() { row.frame = NSRect(x: 0, y: CGFloat(index) * 50, width: max(1, left - 8), height: 48) }
        questionDocument.frame = NSRect(x: 0, y: 0, width: left, height: CGFloat(questionRows.count) * 50)
        let x = compact ? 0 : left
        let width = max(1, bounds.width - x)
        let pickerHeight: CGFloat = compact ? 21 : 0
        picker.frame = NSRect(x: 0, y: 0, width: width, height: pickerHeight)
        header.frame = NSRect(x: x, y: pickerHeight, width: max(1, width - 93), height: 16)
        send.frame = NSRect(x: x + width - 93, y: pickerHeight, width: 93, height: 16)
        let top = pickerHeight + 16
        let half = max(0, bounds.height - top) / 2
        prompt.frame = NSRect(x: x, y: top, width: width, height: half)
        options.frame = NSRect(x: x, y: top + half, width: width, height: half)
        let textWidth = max(1, width - 14)
        func textHeight(_ field: NSTextField, width: CGFloat) -> CGFloat {
            ceil((field.stringValue as NSString).boundingRect(with: NSSize(width: max(1, width - 4), height: 10_000), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: field.font!]).height) + 2
        }
        let promptHeight = textHeight(promptLabel, width: textWidth) + 8
        prompt.documentView?.frame = NSRect(x: 0, y: 0, width: width, height: promptHeight)
        promptLabel.frame = NSRect(x: 4, y: 4, width: textWidth, height: promptHeight - 8)
        var y: CGFloat = 0
        for row in rows where !row.isHidden {
            let height = textHeight(row.label, width: textWidth - 14) + 12
            row.frame = NSRect(x: 0, y: y, width: textWidth, height: height)
            y += height + 4
        }
        // Two full native line heights plus vertical text insets, even at 125pt.
        let replyHeight = ceil((reply.layoutManager?.defaultLineHeight(for: reply.font!) ?? 12) * 2) + 4
        replyScroll.frame = NSRect(x: 2, y: y + 2, width: max(1, textWidth - 4), height: replyHeight)
        reply.minSize = NSSize(width: 0, height: replyHeight)
        reply.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        reply.setFrameSize(NSSize(width: replyScroll.contentSize.width, height: max(replyHeight, reply.frame.height)))
        if !replyScroll.isHidden { y += replyHeight + 6 }
        if !review.isHidden {
            let height = textHeight(review, width: max(1, textWidth - 10)) + 8
            review.frame = NSRect(x: 14, y: 4, width: max(1, textWidth - 10), height: height)
            statusDot.frame = NSRect(x: 5, y: 8, width: 5, height: 5)
            y = height + 8
        }
        optionDocument.frame = NSRect(x: 0, y: 0, width: width, height: y)
    }
}

@MainActor
enum AgentTabIcon {
    static func publication() -> String {
        let symbol = ["robot", "robot.fill"].first { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil }
        var tab: [String: Any] = ["id": "agents", "title": "Agents", "symbol": symbol ?? "person.crop.square", "presentations": ["regular", "compact"]]
        if symbol == nil {
            // Static alpha-mask robot outline, within the ABI's 128px / 16KB bounds.
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            NSColor.clear.setFill()
            NSRect(x: 0, y: 0, width: 32, height: 32).fill(using: .copy)
            NSColor.white.setStroke()
            let path = NSBezierPath(roundedRect: NSRect(x: 5, y: 6, width: 22, height: 19), xRadius: 4, yRadius: 4)
            path.lineWidth = 2; path.stroke()
            let details = NSBezierPath()
            for (a, b) in [(NSPoint(x: 16, y: 25), NSPoint(x: 16, y: 30)), (NSPoint(x: 10, y: 11), NSPoint(x: 22, y: 11)), (NSPoint(x: 2, y: 12), NSPoint(x: 2, y: 20)), (NSPoint(x: 30, y: 12), NSPoint(x: 30, y: 20))] { details.move(to: a); details.line(to: b) }
            details.lineWidth = 2; details.stroke()
            NSColor.white.setFill()
            for x in [10, 20] { NSBezierPath(ovalIn: NSRect(x: x, y: 17, width: 3, height: 3)).fill() }
            NSGraphicsContext.restoreGraphicsState()
            tab["iconPNG"] = bitmap.representation(using: .png, properties: [:])!.base64EncodedString()
        }
        return String(data: try! JSONSerialization.data(withJSONObject: ["tabs": [tab]], options: [.sortedKeys]), encoding: .utf8)!
    }
}
