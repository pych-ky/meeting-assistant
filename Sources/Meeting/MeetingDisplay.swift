// Define how a meeting session shows its state and receives controls.
import Foundation

enum MeetingPhase { case idle, preparing, recording, paused, saving }

@MainActor protocol MeetingDisplay: AnyObject, Sendable {
    // Whether replies stay readable after the conversation moves on.
    var keepsReplies: Bool { get }
    // Return the controls used since the last read.
    func readKeys() -> [Terminal.Key]
    // Drop controls used before the session changed state.
    func discardKeys()
    // Show the new state and its controls.
    func guide(_ phase: MeetingPhase, _ text: String)
    // Show a message.
    func status(_ text: String)
    // Show recording time and speech activity.
    func activity(frame: Int64, mic: Bool, zoom: Bool, preparing: Bool)
    // Show a proposed reply, replacing the previous one when it revises it.
    func suggestion(_ text: String, citations: [String], to question: String, revising: Bool)
    // Add the reason for a reply that is still displayed.
    func explain(_ text: String, to question: String, reason: String)
    // Remove a reply that no longer applies.
    func clear()
    // Return to a silent state when capture stops.
    func endRecording()
    // Present the saved files.
    func saved(_ meeting: SavedMeeting)
}
