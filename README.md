# Zoom Meeting Assistant

This macOS command-line tool records other participants' audio from Zoom and
your microphone on separate channels. As others speak, it displays suggested
replies in Japanese in your terminal for you to read aloud. It uses Apple Speech
to transcribe Japanese and, by default, Apple Intelligence to draft replies
and summarize meetings.

## Getting started

You'll need a Mac with Apple silicon running macOS 26 or later, Swift 6.2 or
later with the macOS 26 SDK or newer, and Zoom Workplace for Mac.

```sh
./scripts/build.sh
./meeting --help
./meeting
```

Join a Zoom meeting using computer audio, then press **Space** in the terminal.
The first time you record, allow access to your microphone and system audio.
If the Japanese speech model isn't installed, the tool downloads it when you
press **Space** to start recording. If the tool can't capture Zoom audio, open
**Settings → Audio** in Zoom, start the speaker test, and try recording again
while the test sound plays.

- **Space** starts, pauses, or resumes recording. Muting yourself in Zoom
  does **not** stop the tool from recording your microphone.
- **Enter** saves the meeting and leaves the tool ready for the next one.
  The tool ignores **Space** and **Enter** while preparing or saving a recording.
- **Ctrl+C** exits the tool. If you interrupt recording or saving, the next
  time you start the tool with the same recording directory, it uses the
  on-device model to recover the meeting from the audio already saved.

The tool writes suggested replies and their sources to standard error. When
you press **Enter**, it writes two absolute paths to standard output, one per
line, only if it saves both files successfully. The transcript path comes
first, followed by the summary path. Use the **元の音声** (original audio)
link at the top of the transcript to open the stereo recording. Your microphone
is on the left channel and Zoom is on the right.

To record audio now and transcribe it later, press **R** while the tool is
idle. Press **Enter** to save the audio and print its path to standard error.
The next time you start the tool with the same recording directory, it tries
to transcribe and summarize the recording on your Mac.

## Reference material and external models

The default configuration file is `~/.config/meeting/config.json`. Without
a configuration file, the tool skips reference searches and saves recordings
and transcripts in `~/Meetings/records` and summaries in `~/Meetings/summaries`.

```json
{
  "recordsDir": "~/Meetings/records",
  "summariesDir": "~/Meetings/summaries",
  "replyModel": "local",
  "summaryModel": "local",
  "profiles": {
    "cloud-fast": {"provider": "openai", "model": "gpt-5-mini"}
  },
  "knowledge": [
    {"kind": "text", "path": "~/Meetings/knowledge"},
    {"kind": "git", "path": "~/src/example"},
    {"kind": "text", "path": "~/Meetings/knowledge/pr.md", "allowCloud": true}
  ]
}
```

For `text`, specify a UTF-8 Markdown or plain text file, or a directory of
such files. When describing a pull request, include its URL or a reference
such as `owner/repo#42`. For `git`, specify the root of a local repository.
The tool searches the commit history reachable from `HEAD`.

```sh
./meeting --reply-model cloud-fast --summary-model local
```

You can choose an external model for replies, summaries, or both. The tool
uses the OpenAI Responses API for each task you assign to an external model.
Set the model ID in your configuration and make `OPENAI_API_KEY` available
in the environment where you start the tool.

- **Replies.** The tool sends the other participant's current utterance and
  up to six preceding utterances. It can send excerpts directly from reference
  material only if you set `allowCloud: true` on an individual file. If a
  reply needs an excerpt that can't be sent, the tool drafts it on your Mac.
- **Summaries.** The tool sends the spoken content of the entire meeting
  transcript. This includes anything you read aloud from reference material.
- **Audio.** Recordings stay on your Mac. If the conversation must stay on
  your Mac too, choose `local` for both replies and summaries.
