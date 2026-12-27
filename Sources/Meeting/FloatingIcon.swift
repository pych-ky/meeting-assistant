// Keep a movable icon on screen and use it to control the meeting session.
import AppKit
import SwiftUI

@MainActor final class FloatingIcon: MeetingDisplay {
    private let model = FloatingIconModel()
    private let records: URL
    private let summaries: URL
    private let icon = FloatingPanel()
    private let controls = FloatingPanel()
    private let card = FloatingPanel()
    var loadMeetings: (() async throws -> [StoredMeeting])?
    var trashMeetings: (([StoredMeeting]) async throws -> Void)?
    var replyModelItem: (() -> NSMenuItem)?
    private var keys: [Terminal.Key] = []
    private var quitsWhenIdle = false
    private var hiding: Task<Void, Never>?
    private var savedExpiry: Task<Void, Never>?
    private var recordingActivity: (any NSObjectProtocol)?

    // Place the icon and connect its controls to the session.
    init(records: URL, summaries: URL) {
        self.records = records
        self.summaries = summaries
        let face = FloatingHost(FloatingIconFace(model: model))
        face.click = { [weak self] in self?.press(.space) }
        face.menuRequested = { [weak self] in self?.showMenu() }
        face.entered = { [weak self] in self?.showControls() }
        face.moved = { [weak self] in self?.arrange() }
        icon.contentView = face
        let side = FloatingIconStyle.diameter + 2 * FloatingIconStyle.margin
        icon.setContentSize(NSSize(width: side, height: side))
        // Keep the icon clickable where another panel's shadow overlaps it.
        icon.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)

        controls.contentView = FloatingHost(FloatingIconControls(
            model: model, press: { [weak self] in self?.press($0) }, menu: { [weak self] in self?.showMenu() }
        ).onGeometryChange(for: CGSize.self, of: \.size) { [weak self] in self?.resize(self?.controls, to: $0) })
        card.contentView = FloatingHost(FloatingIconCard(
            model: model, open: { [weak self] in self?.open($0) }, discard: { [weak self] in self?.press(.discard) },
            trash: { [weak self] in self?.trashSelection() }
        ).onGeometryChange(for: CGSize.self, of: \.size) { [weak self] in
            self?.resize(self?.card, to: $0)
            self?.updateCard()
        })

        if !icon.setFrameUsingName("MeetingIcon"), let area = NSScreen.main?.visibleFrame {
            icon.setFrameOrigin(NSPoint(x: area.maxX - side - 12, y: area.minY + 80))
        }
        icon.setFrameAutosaveName("MeetingIcon")
        keepOnScreen()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.keepOnScreen() } }
        describe()
        icon.orderFrontRegardless()
        status("Zoomでミュートしてもマイクは録音されます。止めるときはアイコンを押してください。")
    }

    // Return the controls pressed since the last read.
    func readKeys() -> [Terminal.Key] {
        defer { keys.removeAll() }
        return keys
    }

    // Drop controls pressed before the session changed state.
    func discardKeys() { keys.removeAll() }

    // Show the new state without the terminal key instructions.
    func guide(_ phase: MeetingPhase, _ text: String) {
        model.phase = phase
        model.progress = text
        model.confirmsDiscard = false
        if phase == .preparing {
            model.saved = nil
            model.meetings = nil
            model.messages.removeAll()
        }
        if phase == .idle {
            model.elapsed = ""
            if quitsWhenIdle { NSApp.terminate(nil) }
        }
        // App Nap would delay reading captured audio while another app is active.
        if phase == .idle {
            recordingActivity.map(ProcessInfo.processInfo.endActivity)
            recordingActivity = nil
        } else if recordingActivity == nil {
            recordingActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Recording a meeting"
            )
        }
        describe()
        updateCard()
    }

    // Show a message briefly beside the icon.
    func status(_ text: String) {
        let message = FloatingIconModel.Message(text: Terminal.safe(text))
        model.messages = model.messages.suffix(2) + [message]
        updateCard()
        Task {
            try? await Task.sleep(for: .seconds(8))
            model.messages.removeAll { $0.id == message.id }
            updateCard()
        }
    }

    // Reflect recording time and speech activity in the icon.
    func activity(frame: Int64, mic: Bool, zoom: Bool, preparing: Bool) {
        let elapsed = Utterance.time(at: frame)
        if model.elapsed != elapsed { model.elapsed = elapsed }
        if model.mic != mic { model.mic = mic }
        if model.zoom != zoom { model.zoom = zoom }
        if model.preparingReply != preparing { model.preparingReply = preparing }
    }

    var keepsReplies: Bool { true }

    // Show a proposed reply above the previous one long enough to read both.
    func suggestion(_ text: String, citations: [String], to question: String, revising: Bool) {
        let reply = FloatingIconModel.Reply(
            question: Terminal.safe(question), text: Terminal.safe(text),
            source: citations.isEmpty ? "" : "出典 " + citations.map(Terminal.safe).joined(separator: "、")
        )
        model.replies = [reply] + model.replies.dropFirst(revising ? 1 : 0).prefix(1)
        updateCard()
        Task {
            try? await Task.sleep(for: .seconds(30))
            model.replies.removeAll { $0.id == reply.id }
            updateCard()
        }
    }

    // Add the reason for a reply that is still displayed.
    func explain(_ text: String, to question: String, reason: String) {
        guard let index = model.replies.firstIndex(where: {
            $0.text == Terminal.safe(text) && $0.question == Terminal.safe(question)
        }) else { return }
        model.replies[index].source = "理由 " + Terminal.safe(reason)
        updateCard()
    }

    // Leave earlier replies until they expire or recording stops.
    func clear() {}

    // Return the icon to a silent state when capture stops.
    func endRecording() {
        model.mic = false
        model.zoom = false
        model.preparingReply = false
        model.replies.removeAll()
        updateCard()
    }

    // Offer the saved files for a short time.
    func saved(_ meeting: SavedMeeting) {
        model.messages.removeAll()
        model.saved = meeting
        updateCard()
        savedExpiry?.cancel()
        savedExpiry = Task {
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            model.saved = nil
            updateCard()
        }
    }

    // Queue a control for the session loop.
    private func press(_ key: Terminal.Key) {
        quitsWhenIdle = key == .discard
        keys.append(key)
    }

    // List stored meetings for cleanup.
    private func showMeetings() {
        Task {
            do {
                let meetings = try await loadMeetings?() ?? []
                guard model.phase == .idle else { return }
                model.saved = nil
                model.selection.removeAll()
                model.meetings = meetings.isEmpty ? nil : meetings
                if meetings.isEmpty { status("保存された録音はありません") }
            } catch { status("録音の一覧を読み取れません（" + error.localizedDescription + "）") }
            updateCard()
        }
    }

    // Move the selected meetings to the Trash and refresh the list.
    private func trashSelection() {
        let selected = (model.meetings ?? []).filter { model.selection.contains($0.id) }
        guard !selected.isEmpty else { return }
        Task {
            do {
                try await trashMeetings?(selected)
                status("\(selected.count)件をゴミ箱に入れました")
            } catch { status("ゴミ箱に入れられません（" + error.localizedDescription + "）") }
            showMeetings()
        }
    }

    // Show the controls until the pointer has stayed away from them and the icon.
    private func showControls() {
        model.hovering = true
        arrange()
        controls.orderFrontRegardless()
        hiding?.cancel()
        hiding = Task {
            var away = 0
            while away < 6 {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                // The overlapping panels can report entering one before leaving the other.
                let area = icon.frame.union(controls.frame).insetBy(dx: -12, dy: -12)
                away = area.contains(NSEvent.mouseLocation) ? 0 : away + 1
            }
            model.hovering = false
            controls.orderOut(nil)
        }
    }

    // Show the card only while it has content.
    private func updateCard() {
        if model.replies.isEmpty && model.saved == nil && model.messages.isEmpty && !model.confirmsDiscard && model.meetings == nil {
            card.orderOut(nil)
        } else {
            arrange()
            card.orderFrontRegardless()
        }
    }

    // Match a panel to its content.
    private func resize(_ panel: FloatingPanel?, to size: CGSize) {
        panel?.setContentSize(size)
        arrange()
    }

    // Open the panels toward the center of the screen containing the icon.
    private func arrange() {
        guard let area = (icon.screen ?? NSScreen.main)?.visibleFrame else { return }
        let margin = FloatingIconStyle.margin
        let face = icon.frame.insetBy(dx: margin, dy: margin)
        let opensRight = face.midX < area.midX
        let opensDown = face.midY > area.midY
        if model.opensDown != opensDown { model.opensDown = opensDown }
        controls.setFrameOrigin(NSPoint(
            x: opensRight ? face.maxX + 6 - margin : face.minX - 6 + margin - controls.frame.width,
            y: face.midY - controls.frame.height / 2
        ))
        card.setFrameOrigin(NSPoint(
            x: opensRight ? face.minX - margin : face.maxX + margin - card.frame.width,
            y: opensDown ? face.minY - 8 + margin - card.frame.height : face.maxY + 8 - margin
        ))
    }

    // Bring the icon back when its display is no longer connected.
    private func keepOnScreen() {
        let center = NSPoint(x: icon.frame.midX, y: icon.frame.midY)
        if !NSScreen.screens.contains(where: { $0.frame.contains(center) }), let area = NSScreen.main?.visibleFrame {
            icon.setFrameOrigin(NSPoint(x: area.maxX - icon.frame.width - 12, y: area.minY + 80))
        }
        arrange()
    }

    // Describe the click action to assistive technologies.
    private func describe() {
        let label = switch model.phase {
        case .idle: "録音を始める"
        case .recording: "録音中、一時停止する"
        case .paused: "一時停止中、録音を再開する"
        case .preparing, .saving: model.progress
        }
        icon.contentView?.setAccessibilityLabel(label)
    }

    // List every action available in the current state.
    private func showMenu() {
        let menu = NSMenu()
        // Add an action to the menu.
        func add(_ title: String, _ action: @escaping @MainActor () -> Void) { menu.addItem(FloatingMenuItem(title, action)) }
        switch model.phase {
        case .idle:
            add("録音を始める") { self.press(.space) }
            add("音声だけ録音する（文字起こしは次回起動時）") { self.press(.recordAudio) }
        case .recording, .paused:
            add(model.phase == .recording ? "一時停止" : "録音を再開") { self.press(.space) }
            add("しおりを付ける") { self.press(.bookmark) }
            add("会議を保存") { self.press(.enter) }
        case .preparing, .saving: break
        }
        if menu.numberOfItems > 0 { menu.addItem(.separator()) }
        add("要約のフォルダを開く") { self.open(self.summaries) }
        add("文字起こしと録音のフォルダを開く") { self.open(self.records) }
        if model.phase == .idle { add("録音を整理…") { self.showMeetings() } }
        menu.addItem(.separator())
        if let item = replyModelItem?() {
            menu.addItem(item)
            menu.addItem(.separator())
        }
        if model.phase == .recording || model.phase == .paused {
            add("保存せずに終了…") {
                self.model.confirmsDiscard = true
                self.updateCard()
            }
        }
        add(model.phase == .idle ? "終了" : "中断して終了（次回起動時に復旧）") { NSApp.terminate(nil) }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    // Open a file, or reveal it when no application can read it.
    private func open(_ url: URL) {
        if !NSWorkspace.shared.open(url) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }
}

private final class FloatingPanel: NSPanel {
    // Float above every space without taking focus from the meeting.
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        // The system shadow outlines the soft shadow drawn by the views.
        hasShadow = false
        hidesOnDeactivate = false
    }
}

private final class FloatingHost<Content: View>: NSHostingView<Content> {
    var click: (() -> Void)?
    var menuRequested: (() -> Void)?
    var entered: (() -> Void)?
    var moved: (() -> Void)?
    private var grab: (pointer: CGPoint, origin: NSPoint)?
    private var dragging = false

    // Track the pointer and leave sizing to the panel.
    required init(rootView: Content) {
        super.init(rootView: rootView)
        sizingOptions = []
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self))
    }

    // Host a view without an argument label.
    convenience init(_ content: Content) { self.init(rootView: content) }

    // Reject loading from an archive.
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // Accept clicks while another application is active.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Report the pointer without hiding the event from SwiftUI.
    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        entered?()
    }

    // Distinguish a click from moving the icon.
    override func mouseDown(with event: NSEvent) {
        guard click != nil, let window, let pointer = event.cgEvent?.location else { return super.mouseDown(with: event) }
        grab = (pointer, window.frame.origin)
        dragging = false
    }

    // Move the window with the pointer.
    override func mouseDragged(with event: NSEvent) {
        guard let grab, let window, let pointer = event.cgEvent?.location else { return super.mouseDragged(with: event) }
        // Core Graphics measures y downward from the top of the main display.
        let offset = CGSize(width: pointer.x - grab.pointer.x, height: grab.pointer.y - pointer.y)
        if !dragging && hypot(offset.width, offset.height) < 4 { return }
        dragging = true
        window.setFrameOrigin(NSPoint(x: grab.origin.x + offset.width, y: grab.origin.y + offset.height))
        moved?()
    }

    // Finish a click when the pointer has not moved the icon.
    override func mouseUp(with event: NSEvent) {
        guard grab != nil else { return super.mouseUp(with: event) }
        grab = nil
        if !dragging { click?() }
    }

    // Open the menu from the icon.
    override func rightMouseDown(with event: NSEvent) {
        guard let menuRequested else { return super.rightMouseDown(with: event) }
        menuRequested()
    }

    // Expose the icon itself to assistive technologies.
    override func isAccessibilityElement() -> Bool { click != nil || super.isAccessibilityElement() }
    // Describe the icon as a button.
    override func accessibilityRole() -> NSAccessibility.Role? { click == nil ? super.accessibilityRole() : .button }

    // Let assistive technologies press the icon.
    override func accessibilityPerformPress() -> Bool {
        guard let click else { return super.accessibilityPerformPress() }
        click()
        return true
    }
}

@MainActor final class FloatingMenuItem: NSMenuItem {
    private let run: @MainActor () -> Void

    // Pair a menu title with its action.
    init(_ title: String, _ run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(choose), keyEquivalent: "")
        target = self
    }

    // Reject loading from an archive.
    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }

    // Run the chosen action.
    @objc private func choose() { run() }
}
