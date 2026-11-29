import Foundation
import Darwin

@MainActor final class Terminal {
    private var original = termios()
    private let interactive = isatty(STDERR_FILENO) != 0
    private var rendered = false
    private var restored = false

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

    func restore() {
        guard !restored else { return }
        clear()
        _ = tcsetattr(STDIN_FILENO, TCSANOW, &original)
        restored = true
    }

    func readKeys() -> [UInt8] {
        var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        guard poll(&input, 1, 0) > 0, input.revents & Int16(POLLIN) != 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: 256)
        let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
        return count > 0 ? Array(buffer.prefix(count)) : []
    }

    func discardKeys() { _ = tcflush(STDIN_FILENO, TCIFLUSH) }

    static func safe(_ text: String) -> String {
        String(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined())
    }
    private func write(_ s: String) { FileHandle.standardError.write(Data(s.utf8)) }
    func clear() {
        if rendered && interactive { write("\u{1b}[1G\u{1b}[0J") }
        rendered = false
    }
    func status(_ s: String) { clear(); write(Self.safe(s) + "\n") }
    func suggestion(_ text: String, citations: [String]) {
        clear()
        let source = citations.isEmpty ? "" : "　出典 " + citations.map(Self.safe).joined(separator: "、")
        if interactive {
            // Save the cursor at the beginning so wrapped text is cleared as well.
            write("\u{1b}7" + Self.safe(text) + source + "\u{1b}8")
        } else {
            write(Self.safe(text) + source + "\n")
        }
        rendered = true
    }
}
