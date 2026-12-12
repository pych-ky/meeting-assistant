"""Check the four CLI model settings with real Speech, fixed audio and a loopback API."""
import argparse
from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import re
import tempfile
from threading import Thread
import time
import unicodedata
import wave

from fixtures import RATE, synth
from terminal import Session

PROFILES = (
    ("local-local", "local", "local"),
    ("cloud-local", "cloud", "local"),
    ("local-cloud", "local", "cloud"),
    ("cloud-cloud", "cloud", "cloud"),
)
REASON = "二重送信を防ぐため"
APPROVED = "APPROVED_EXCERPT_MARKER"
FORBIDDEN = (
    "LOCAL_ONLY_EXCERPT_MARKER",
    "LOCAL_ONLY_HEADING_MARKER",
    "local-only-filename.md",
    "allowlisted-filename.md",
    "LOCAL_APPROVED_HEADING_MARKER",
)
FILLER = "それでですね。"
QUESTION = "通知係のプルリクエスト四十二番で、再試行を一回にしたのはなぜですか。"


# Write a fixture as JSON.
def json_file(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n")


# Read the event records for a profile run.
def records(path):
    return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []


# Normalize text before comparing recognition results.
def normalized(text):
    return "".join(char for char in text if char.isalnum())


# Create a controlled recording and settings for the profile checks.
def make_fixture(root):
    input_dir = root / "audio"
    input_dir.mkdir()
    with tempfile.TemporaryDirectory(dir=root) as scratch:
        filler = synth(FILLER, "Kyoko", Path(scratch))
        question = synth(QUESTION, "Kyoko", Path(scratch))
    lead_frames = RATE // 2
    pause_frames = RATE
    tail_frames = RATE * 6
    question_start = lead_frames + len(filler) + pause_frames
    question_end = question_start + len(question)
    tracks = {
        "mic": bytes(2 * (question_end + tail_frames)),
        "zoom": bytes(2 * lead_frames) + filler.tobytes() + bytes(2 * pause_frames)
                + question.tobytes() + bytes(2 * tail_frames),
    }
    for channel, pcm in tracks.items():
        with wave.open(str(input_dir / (channel + ".wav")), "wb") as file:
            file.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
            file.writeframes(pcm)
    timing = {
        "fillerEndMs": round((lead_frames + len(filler)) * 1000 / RATE),
        "questionStartMs": round(question_start * 1000 / RATE),
        "questionEndMs": round(question_end * 1000 / RATE),
        "durationMs": round((question_end + tail_frames) * 1000 / RATE),
    }
    json_file(input_dir / "expected.json", {"filler": FILLER, "question": QUESTION, **timing})
    return input_dir, timing


class Handler(BaseHTTPRequestHandler):
    # Suppress routine request logging.
    def log_message(self, *_):
        pass

    # Return the simulated response for a model profile.
    def do_POST(self):
        received = time.monotonic_ns()
        data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        purpose = data["text"]["format"]["name"]
        body = json.loads(data["input"])
        event = {
            "receivedNs": received,
            "path": self.path,
            "contentType": self.headers.get("Content-Type"),
            "hasAuthorization": self.headers.get("Authorization") is not None,
            "purpose": purpose,
            "request": data,
        }
        with self.server.wire_log.open("a") as log:
            log.write(json.dumps(event, ensure_ascii=False) + "\n")

        if purpose == "reply":
            matches = [item for item in body["sources"] if APPROVED in item["excerpt"]]
            if matches:
                result = {"action": "reply", "mode": "grounded", "text": REASON + "です。",
                          "sourceIDs": [matches[0]["id"]], "supportingQuote": REASON}
            else:
                result = {"action": "wait", "mode": "conversation", "text": "", "sourceIDs": [],
                          "supportingQuote": ""}
        else:
            cited = body["lines"][-1]["id"]
            result = {"points": [{"text": "再試行の理由を尋ねた。", "sourceIDs": [cited]}],
                      "actions": [], "decisions": []}

        envelope = {"status": "completed", "output": [{"content": [{
            "type": "output_text", "text": json.dumps(result, ensure_ascii=False),
        }]}]}
        content = json.dumps(envelope, ensure_ascii=False).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        try:
            self.wfile.write(content)
        except (BrokenPipeError, ConnectionResetError):
            pass


# Compare recorded activity and output with the selected profile.
def verify_profile(events, counts, transcript, timing, origin, save_at, output_dir):
    assert (counts["reply"] > 0) == output_dir.name.startswith("cloud-"), counts
    assert counts["summary"] == int(output_dir.name.endswith("-cloud")), counts
    sent_approved = False
    preliminary = 0
    filler_requests = 0
    for event in events:
        request = event["request"]
        body = json.loads(request["input"])
        receive_ms = (event["receivedNs"] - origin) / 1e6
        event["sinceAudioStartMs"] = round(receive_ms)
        event["sinceQuestionEndMs"] = round(receive_ms - timing["questionEndMs"])
        assert event["path"] == "/v1/responses"
        assert event["contentType"] == "application/json" and not event["hasAuthorization"]
        assert set(request) == {"model", "instructions", "input", "store", "tools", "max_output_tokens", "text"}
        assert request["store"] is False and request["tools"] == []
        assert request["text"]["format"]["strict"] is True
        assert all(marker not in request["input"] for marker in (*FORBIDDEN, str(output_dir.parent), output_dir.parent.parent.name))
        if event["purpose"] == "reply":
            assert set(body) == {"history", "question", "sources", "target"}
            assert len(body["history"]) <= 6
            assert all(set(line) == {"speaker", "text"} for line in body["history"])
            assert all(set(item) == {"id", "excerpt"} for item in body["sources"])
            assert all(APPROVED in item["excerpt"] for item in body["sources"])
            sent_approved |= bool(body["sources"])
            question = normalized(body["question"])
            if question and normalized(FILLER).startswith(question):
                filler_requests += 1
                assert receive_ms < timing["questionStartMs"] + 20, event
            else:
                assert receive_ms >= timing["questionStartMs"] - 20, event
            preliminary += int(receive_ms < timing["questionEndMs"])
            assert event["receivedNs"] < save_at
        else:
            assert event["purpose"] == "summary"
            assert event["receivedNs"] >= save_at
            assert set(body) == {"lines", "priorNotes"} and body["priorNotes"] == []
            assert all(set(line) == {"id", "speaker", "time", "text"} for line in body["lines"])
            assert sorted(line["text"] for line in body["lines"]) == sorted(line["text"] for line in transcript)
    assert counts["reply"] == 0 or sent_approved
    json_file(output_dir / "received.json", events)
    return {"reply": counts["reply"], "summary": counts["summary"], "approvedExcerpt": sent_approved,
            "beforeQuestionEnd": preliminary, "fillerOnly": filler_requests}


# Replay one combination of reply and summary settings.
def run_profile(command, input_dir, timing, root, name, reply, summary, server):
    output = root / name
    output.mkdir()
    approved = root / "allowlisted-filename.md"
    private = root / "local-only-filename.md"
    config = output / "config.json"
    json_file(config, {
        "recordsDir": str(output / "records"), "summariesDir": str(output / "summaries"),
        "replyModel": reply, "summaryModel": summary,
        "profiles": {"cloud": {"provider": "openai", "model": "loopback-model"}},
        "knowledge": [{"kind": "text", "path": str(approved), "allowCloud": True},
                      {"kind": "text", "path": str(private), "allowCloud": False}],
    })
    clock = output / "origin"
    displays = output / "displays.jsonl"
    server.wire_log = output / "wire.jsonl"
    endpoint = "http://127.0.0.1:" + str(server.server_address[1]) + "/v1/responses"
    env = {"MEETING_TEST_CLOCK": str(clock), "MEETING_TEST_DISPLAYS": str(displays),
           "MEETING_TEST_ENDPOINT": endpoint}
    with Session(command, config, input_dir, output / "cli", extra_env=env) as session:
        session.wait_for("待機中")
        deadline = time.monotonic() + 10
        while not list((output / "cache").glob("*.sqlite3")):
            assert time.monotonic() < deadline, "Knowledge index was not published"
            session.read(0.1)
        session.read(0.2)
        session.keys(b" ")
        session.wait_for("録音中　")
        origin = int(clock.read_text())
        finish = origin + round(timing["durationMs"] * 1e6)
        while time.monotonic_ns() < finish:
            session.read(0.15)
        save_at = time.monotonic_ns()
        session.keys(b"\r")
        session.wait_for("待機中", 2, timeout=90)
        session.interrupt()
        paths = session.stdout_paths()
        if len(paths) == 2:
            transcript, summary_file = paths
            assert transcript.is_file() and summary_file.is_file()
            summary_saved = True
        else:
            assert summary == "local" and not paths
            assert "要約は未作成です".encode() in session.streams["stderr"]
            (transcript,) = (output / "records").glob("*/transcript.md")
            summary_saved = False
    spoken = records(transcript.parent / ".state" / "utterances.jsonl")
    recognized = "".join(line["text"] for line in spoken if line["source"] == "zoom")
    question = unicodedata.normalize("NFKC", recognized)
    assert re.search(r"(?:プルリクエスト|プルリク|PR)\s*(?:42|四十二)\s*番", question, re.IGNORECASE), spoken
    assert re.search(r"(?:1|一)\s*回", question) and any(
        cue in question for cue in ("なぜ", "理由", "どうして")
    ), spoken
    events = records(server.wire_log)
    counts = Counter(event["purpose"] for event in events)
    result = verify_profile(events, counts, spoken, timing, origin, save_at, output)
    displayed = records(displays)
    assert all((event["ns"] - origin) / 1e6 >= timing["questionStartMs"] for event in displayed)
    if reply == "cloud":
        assert any(event["text"] == REASON + "です。" for event in displayed), displayed
    json_file(output / "key-timing.json", {"audioStartNs": origin, "enterPressedNs": save_at})
    result["displays"] = len(displayed)
    result["summarySaved"] = summary_saved
    result["recognizedQuestion"] = recognized
    result["exactRetryTerm"] = "再試行" in recognized
    return result


# Exercise the configured model profiles.
def run(command, root):
    root.mkdir(mode=0o700, parents=True, exist_ok=False)
    (root / "allowlisted-filename.md").write_text(
        "# LOCAL_APPROVED_HEADING_MARKER 通知係 notify/service#42\n"
        f"{APPROVED} 通知の再試行を一回にしたのは、通知の{REASON}です。\n"
    )
    (root / "local-only-filename.md").write_text(
        "# LOCAL_ONLY_HEADING_MARKER 通知係 notify/service#99\n"
        "LOCAL_ONLY_EXCERPT_MARKER 通知の再試行を変更した別の記録です。\n"
    )
    input_dir, timing = make_fixture(root)
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        worker = Thread(target=server.serve_forever, daemon=True)
        worker.start()
        results = {}
        try:
            for name, reply, summary in PROFILES:
                results[name] = run_profile(command, input_dir, timing, root, name, reply, summary, server)
                print(name, results[name], flush=True)
        finally:
            server.shutdown()
            worker.join()
            json_file(root / "results.json", results)
    print(f"PASS {len(results)} profiles; no prohibited excerpts, names, paths, or audio payloads")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("meeting", type=Path, help="the signed test wrapper from verification/build.sh")
    parser.add_argument("output", type=Path, help="a new directory for evidence")
    arguments = parser.parse_args()
    run(arguments.meeting.resolve(), arguments.output.resolve())
