// Draw the floating icon, its controls and the card beside it.
import SwiftUI

@MainActor @Observable final class FloatingIconModel {
    struct Message: Identifiable, Equatable {
        let id = UUID()
        let text: String
    }
    struct Reply: Identifiable, Equatable {
        let id = UUID()
        let question: String
        let text: String
        var source: String
    }
    var phase = MeetingPhase.idle
    var progress = ""
    var elapsed = ""
    var mic = false
    var zoom = false
    var preparingReply = false
    var hovering = false
    var replies: [Reply] = []
    var messages: [Message] = []
    var saved: SavedMeeting?
    var confirmsDiscard = false
    var opensDown = false
    var meetings: [StoredMeeting]?
    var selection: Set<String> = []
}

enum FloatingIconStyle {
    static let diameter: CGFloat = 44
    // Leave transparent space for the shadow inside each panel.
    static let margin: CGFloat = 14
    static let live = Color(red: 1, green: 0.33, blue: 0.27)
    static let hold = Color(red: 1, green: 0.76, blue: 0.35)
    static let voice = Color(red: 0.47, green: 0.85, blue: 1)
    static let surface = LinearGradient(
        colors: [Color(red: 0.19, green: 0.20, blue: 0.24), Color(red: 0.07, green: 0.07, blue: 0.09)],
        startPoint: .top, endPoint: .bottom
    )
    static let rim = LinearGradient(colors: [.white.opacity(0.38), .white.opacity(0.08)], startPoint: .top, endPoint: .bottom)
}

private extension View {
    // Apply the shared dark surface, rim and shadow.
    func floatingSurface(_ shape: some InsettableShape) -> some View {
        background(FloatingIconStyle.surface, in: shape)
            .overlay(shape.strokeBorder(FloatingIconStyle.rim, lineWidth: 0.75))
            .shadow(color: .black.opacity(0.35), radius: 6, y: 3)
            .padding(FloatingIconStyle.margin)
            .environment(\.colorScheme, .dark)
    }
}

struct FloatingIconFace: View {
    let model: FloatingIconModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var busy: Bool { model.phase == .preparing || model.phase == .saving || model.preparingReply }
    private var speaking: Bool { model.phase == .recording && (model.mic || model.zoom) }

    var body: some View {
        ZStack {
            if let ring { Circle().inset(by: 3.5).stroke(ring, lineWidth: 2) }
            if busy {
                TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { context in
                    Circle().inset(by: 3.5).trim(from: 0, to: 0.3)
                        .stroke(model.preparingReply ? FloatingIconStyle.voice : .white,
                                style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(context.date.timeIntervalSinceReferenceDate * 300))
                }
            }
            glyph
        }
        .frame(width: FloatingIconStyle.diameter, height: FloatingIconStyle.diameter)
        .floatingSurface(Circle())
        .animation(.snappy(duration: 0.2), value: model.hovering)
        .animation(.snappy(duration: 0.2), value: model.phase)
    }

    private var ring: Color? {
        switch model.phase {
        case .recording: FloatingIconStyle.live
        case .paused: FloatingIconStyle.hold
        default: nil
        }
    }

    // Preview the click action under the pointer and show the meeting state otherwise.
    @ViewBuilder private var glyph: some View {
        switch (model.phase, model.hovering) {
        case (.idle, true), (.paused, true):
            Circle().fill(FloatingIconStyle.live).frame(width: 15, height: 15).transition(.scale.combined(with: .opacity))
        case (.recording, true): pauseBars(.white)
        case (.paused, false): pauseBars(FloatingIconStyle.hold)
        default: waveform
        }
    }

    // Draw the pause symbol in the current state color.
    private func pauseBars(_ color: Color) -> some View {
        HStack(spacing: 4) {
            ForEach(0..<2, id: \.self) { _ in Capsule().fill(color).frame(width: 4, height: 14) }
        }
        .transition(.scale.combined(with: .opacity))
    }

    // Move the bars while someone speaks and flatten them during silence.
    private var waveform: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !speaking || reduceMotion)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2.5) {
                ForEach(0..<5, id: \.self) { index in
                    Capsule()
                        .fill(speaking && model.zoom ? FloatingIconStyle.voice : .white.opacity(speaking ? 1 : 0.85))
                        .frame(width: 2.5, height: barHeight(index, at: time))
                }
            }
        }
    }

    // Shape each waveform bar for the current state.
    private func barHeight(_ index: Int, at time: TimeInterval) -> CGFloat {
        let shape: [CGFloat] = [0.4, 0.72, 1, 0.72, 0.4]
        if model.phase == .recording && !speaking { return 3 }
        guard speaking && !reduceMotion else { return 17 * shape[index] }
        let wave = 0.5 + 0.5 * sin(time * 9 + Double(index) * 1.7)
        return 4 + 15 * shape[index] * wave
    }
}

struct FloatingIconControls: View {
    let model: FloatingIconModel
    let press: (Terminal.Key) -> Void
    let menu: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            switch model.phase {
            case .idle:
                action("録音を始める", "record.circle", .space)
            case .preparing, .saving:
                Text(model.progress).padding(.horizontal, 8)
            case .recording, .paused:
                Text(model.elapsed.isEmpty ? "00:00:00" : model.elapsed)
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(.horizontal, 8)
                action("しおり", "bookmark", .bookmark)
                action("保存", "checkmark", .enter)
            }
            Button(action: menu) { Image(systemName: "ellipsis").frame(width: 14, height: 16) }
                .accessibilityLabel("メニュー")
        }
        .buttonStyle(FloatingButtonStyle())
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 3)
        .floatingSurface(Capsule())
        .fixedSize()
    }

    // Send the same control as the matching terminal key.
    private func action(_ title: String, _ symbol: String, _ key: Terminal.Key) -> some View {
        Button { press(key) } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                Text(title)
            }
        }
    }
}

struct FloatingButtonStyle: ButtonStyle {
    var resting = 0.0

    // Highlight a compact control under the pointer.
    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
        Face(configuration: configuration, resting: resting)
    }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let resting: Double
        // The @State macro is missing from the Command Line Tools.
        private let hovering = State(initialValue: false)

        var body: some View {
            configuration.label
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(.white.opacity(configuration.isPressed ? 0.3 : hovering.wrappedValue ? 0.2 : resting), in: Capsule())
                // Accept clicks up to the edge of the surrounding controls.
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .onHover { hovering.wrappedValue = $0 }
        }
    }
}

struct FloatingIconCard: View {
    let model: FloatingIconModel
    let open: (URL) -> Void
    let discard: () -> Void
    let trash: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Grow away from the icon so new messages never move the buttons.
            if !model.opensDown { messages }
            ForEach(model.replies) { reply in
                let latest = reply == model.replies.first
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("返答案").font(.system(size: 11, weight: .semibold)).foregroundStyle(FloatingIconStyle.voice)
                        // Show the end of a long turn, where its question usually is.
                        Text(reply.question).font(.system(size: 11)).foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1).truncationMode(.head)
                    }
                    Text(reply.text).font(.system(size: latest ? 16 : 13, weight: .medium)).lineSpacing(latest ? 4 : 2)
                    if !reply.source.isEmpty {
                        Text(reply.source).font(.system(size: 11)).foregroundStyle(.white.opacity(0.6)).lineLimit(2)
                    }
                }
                .opacity(latest ? 1 : 0.6)
            }
            if model.confirmsDiscard {
                VStack(alignment: .leading, spacing: 4) {
                    Text("この会議を保存せずに終了しますか？").font(.system(size: 13, weight: .semibold))
                    Text("録音はゴミ箱に入ります。").font(.system(size: 12)).foregroundStyle(.white.opacity(0.7))
                    HStack(spacing: 6) {
                        Button("保存せずに終了", action: discard).foregroundStyle(FloatingIconStyle.live)
                        Button("キャンセル") { model.confirmsDiscard = false }
                    }
                    .buttonStyle(FloatingButtonStyle(resting: 0.1))
                    .font(.system(size: 12, weight: .medium))
                }
            }
            if let meetings = model.meetings { cleanup(meetings) }
            if let saved = model.saved {
                VStack(alignment: .leading, spacing: 4) {
                    Text("会議を保存しました").font(.system(size: 13, weight: .semibold))
                    HStack(spacing: 6) {
                        Button("要約を開く") { open(saved.summary) }
                        Button("文字起こしを開く") { open(saved.transcript) }
                    }
                    .buttonStyle(FloatingButtonStyle(resting: 0.1))
                    .font(.system(size: 12, weight: .medium))
                }
            }
            if model.opensDown { messages }
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 272, alignment: .leading)
        .padding(14)
        .floatingSurface(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // Show recent messages.
    private var messages: some View {
        ForEach(model.messages) { Text($0.text).font(.system(size: 12)).lineSpacing(2).lineLimit(5) }
    }

    // Choose stored meetings to move to the Trash.
    private func cleanup(_ meetings: [StoredMeeting]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("録音・文字起こし・要約の整理").font(.system(size: 13, weight: .semibold))
            ScrollView {
                VStack(spacing: 0) { ForEach(meetings) { row($0) } }
            }
            .frame(height: Self.rowHeight * min(CGFloat(meetings.count), 5.5))
            HStack(spacing: 6) {
                Button("1分未満を選ぶ") { model.selection = Set(meetings.filter { $0.frames < 60 * 48_000 }.map(\.id)) }
                Button("閉じる") { model.meetings = nil }
            }
            Button("選んだ\(model.selection.count)件をゴミ箱に入れる", action: trash)
                .foregroundStyle(FloatingIconStyle.live)
                .disabled(model.selection.isEmpty)
                .opacity(model.selection.isEmpty ? 0.4 : 1)
        }
        .buttonStyle(FloatingButtonStyle(resting: 0.1))
        .font(.system(size: 12, weight: .medium))
    }

    private static let rowHeight: CGFloat = 40

    // Identify a meeting by its start time, length and first words.
    private func row(_ meeting: StoredMeeting) -> some View {
        let selected = model.selection.contains(meeting.id)
        return Button {
            if selected { model.selection.remove(meeting.id) } else { model.selection.insert(meeting.id) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15))
                    .foregroundStyle(selected ? FloatingIconStyle.voice : .white.opacity(0.4))
                VStack(alignment: .leading, spacing: 1) {
                    Text(meeting.startedAt.formatted(.dateTime.month().day().hour().minute().locale(Locale(identifier: "ja_JP")))
                         + "　" + Utterance.time(at: meeting.frames)).monospacedDigit()
                    Text(meeting.excerpt).font(.system(size: 11)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .frame(height: Self.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
