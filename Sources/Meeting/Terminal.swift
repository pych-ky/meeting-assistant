// Manage keyboard input and the live meeting display.
import Foundation
import Darwin

@MainActor final class Terminal: MeetingDisplay {
    private var original = termios()
    private let interactive = isatty(STDERR_FILENO) != 0 && ProcessInfo.processInfo.environment["TERM"] != "dumb"
    private var activityLine = ""
    private var lastActivity: Activity?
    private var reply: [String] = []
    private var answered = ""
    private var restored = false
    private enum Escape { case prefix, sequence }
    private var escape: Escape?

    private struct Activity: Equatable {
        let second: Int64
        let mic: Bool
        let zoom: Bool
        let preparing: Bool
    }

    // Save terminal settings and enable interactive input.
    init() throws {
        guard isatty(STDIN_FILENO) == 1, tcgetattr(STDIN_FILENO, &original) == 0
        else { throw MeetingError("ターミナルから起動してください") }
        var raw = original
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO)
        raw.c_lflag |= tcflag_t(ISIG)
        // A signal can empty the input queue between poll() and read().
        withUnsafeMutableBytes(of: &raw.c_cc) { controls in
            controls[Int(VMIN)] = 0
            controls[Int(VTIME)] = 0
        }
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else {
            _ = tcsetattr(STDIN_FILENO, TCSANOW, &original)
            throw MeetingError("ターミナルの入力を設定できません")
        }
        signal(SIGINT, SIG_IGN)
    }

    // Reinstate the original terminal mode.
    func restore() {
        guard !restored else { return }
        endRecording()
        _ = tcsetattr(STDIN_FILENO, TCSANOW, &original)
        restored = true
    }

    // Only the floating icon sends discard.
    enum Key { case space, enter, recordAudio, bookmark, discard }

    // Decode pending input into meeting controls.
    func readKeys() -> [Key] {
        var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        guard poll(&input, 1, 0) > 0, input.revents & Int16(POLLIN) != 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: 256)
        let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
        guard count > 0 else { return [] }
        return buffer.prefix(count).compactMap { byte in
            // F3 and keypad Enter can end in R and M, even across separate reads.
            let character = UnicodeScalar(byte)
            switch (escape, character) {
            case (_, "\u{1b}"):
                escape = .prefix
                return nil
            case (.prefix, "["), (.prefix, "O"):
                escape = .sequence
                return nil
            case (.sequence, _):
                if !(0x20...0x3f).contains(byte) { escape = nil }
                return nil
            default: escape = nil
            }
            return switch character {
            case " ": .space
            case "\n", "\r": .enter
            case "r", "R": .recordAudio
            case "m", "M": .bookmark
            default: nil
            }
        }
    }

    // Drop buffered keystrokes before switching modes.
    func discardKeys() {
        escape = nil
        _ = tcflush(STDIN_FILENO, TCIFLUSH)
    }

    // Prepare untrusted text for terminal display.
    static func safe(_ text: String) -> String {
        text.components(separatedBy: CharacterSet.controlCharacters.union(.newlines)).joined(separator: " ")
    }

    // Send display updates to stderr so stdout stays available for file paths.
    private func write(_ s: String) { FileHandle.standardError.write(Data(s.utf8)) }

    private var columns: Int {
        var size = winsize()
        return ioctl(STDERR_FILENO, TIOCGWINSZ, &size) == 0 && size.ws_col > 0 ? Int(size.ws_col) : 80
    }

    // Show recording progress and per-channel activity.
    func activity(frame: Int64, mic: Bool, zoom: Bool, preparing: Bool) {
        guard interactive else { return }
        let current = Activity(second: frame / 48_000, mic: mic, zoom: zoom, preparing: preparing)
        guard current != lastActivity else { return }
        lastActivity = current
        let width = columns
        var line = Utterance.time(at: frame)
        if width >= 36 {
            line += "  自分 " + (mic ? "発声中" : "―") + "  Zoom " + (zoom ? "発声中" : "―")
        } else if width >= 20 {
            line += (mic ? "  M+" : "  M-") + (zoom ? "  Z+" : "  Z-")
        }
        if preparing && width >= 54 { line += "  返答案を作成中" }
        activityLine = String(line.prefix(max(0, width - 1)))
        write("\r\u{1b}[2K" + activityLine + "\r")
    }

    private var erase: String { activityLine.isEmpty && reply.isEmpty ? "" : "\r\u{1b}[0J" }

    // Finish the live recording status line.
    func endRecording() {
        if !erase.isEmpty { write(erase) }
        lastActivity = nil
        activityLine = ""
        reply = []
    }

    // Remove the suggested reply while keeping the activity line.
    func clear() {
        guard !reply.isEmpty else { return }
        write(erase + activityLine + "\r")
        reply = []
    }

    // Print the controls available in the new state.
    func guide(_ phase: MeetingPhase, _ text: String) { status(text) }

    // Write the saved file paths to stdout.
    func saved(_ meeting: SavedMeeting) {
        FileHandle.standardOutput.write(Data((meeting.transcript.path + "\n" + meeting.summary.path + "\n").utf8))
    }

    // Print a status message and redraw the live display below it.
    func status(_ s: String) {
        write(erase + Self.safe(s) + "\n" + display)
    }

    // Keep the cursor on the meter even if a long answer scrolls the terminal.
    private var display: String {
        guard !reply.isEmpty else { return activityLine.isEmpty ? "" : activityLine + "\r" }
        let width = max(2, columns - 1)
        var lines = activityLine.isEmpty ? [] : [activityLine]
        for (index, text) in reply.enumerated() {
            var line = index == 0 ? "\u{1b}[1m" : ""
            var cells = 0
            for character in text {
                let count = character.isASCII ? 1 : 2
                if cells + count > width {
                    lines.append(line)
                    line = ""
                    cells = 0
                }
                line.append(character)
                cells += count
            }
            if index == 0 { line += "\u{1b}[0m" }
            lines.append(line)
        }
        let home = lines.count > 1 ? "\u{1b}[\(lines.count - 1)F" : "\r"
        return lines.joined(separator: "\r\n") + home
    }

    var keepsReplies: Bool { false }

    // Present a proposed reply with its citations.
    func suggestion(_ text: String, citations: [String], to question: String, revising: Bool) {
        let source = citations.isEmpty ? "" : "出典 " + citations.map(Self.safe).joined(separator: "、")
        guard interactive else {
            write(Self.safe(text) + (source.isEmpty ? "" : "　" + source) + "\n")
            return
        }
        let prefix = erase
        reply = ["返答案　" + Self.safe(text)]
        answered = question
        if !source.isEmpty { reply.append(source) }
        write(prefix + display)
    }

    // Add the reason for a reply that is still displayed.
    func explain(_ text: String, to question: String, reason: String) {
        guard interactive, reply == ["返答案　" + Self.safe(text)], answered == question else { return }
        let prefix = erase
        reply.append("理由 " + Self.safe(reason))
        write(prefix + display)
    }
}
