"""Replay two fixed Japanese tracks in real time and keep every expected turn for scoring."""
import argparse
import json
from pathlib import Path
import time
import wave

from terminal import Session
from timeline import write_timeline


class TimedSession(Session):
    # Record the arrival time and bytes of new terminal output.
    def read(self, timeout):
        stream = self.streams["stderr"]
        start = len(stream)
        super().read(timeout)
        if len(stream) != start:
            event = {"ns": time.monotonic_ns(), "bytes": stream[start:].hex()}
            with (self.log.parent / "terminal.jsonl").open("a") as log:
                log.write(json.dumps(event) + "\n")


# Replay a fixture and write its scoring and timing records.
def run(command, fixture, out, cloud=None, trace=False):
    out.mkdir(mode=0o700, parents=True, exist_ok=False)
    config = {
        "recordsDir": str(out / "records"), "summariesDir": str(out / "summaries"),
        "knowledge": [{"kind": "text", "path": str(path), "allowCloud": True}
                      for path in sorted((fixture / "knowledge").glob("*.md"))],
    }
    if cloud:
        config.update(profiles={"external": {"provider": "openai", "model": cloud}}, replyModel="external")
    (out / "config.json").write_text(json.dumps(config))
    with wave.open(str(fixture / "mic.wav")) as stream:
        duration = stream.getnframes() / stream.getframerate()
    clock = out / "origin"
    displays = out / "displays.jsonl"
    env = dict(MEETING_TEST_CLOCK=str(clock), MEETING_TEST_DISPLAYS=str(displays))
    if trace:
        env["MEETING_TEST_TRACE"] = str(out / "timing.jsonl")
    session = TimedSession if trace else Session
    with session(command, out / "config.json", fixture, out / "run", extra_env=env, terminal_output=True) as s:
        s.wait_for("待機中")
        # Let the small knowledge index finish before testing the warmed path.
        time.sleep(1)
        s.keys(b" ")
        s.wait_for("録音中　")
        origin = int(clock.read_text()) / 1e9
        while time.monotonic() < origin + duration + 0.2:
            s.read(0.15)
        s.keys(b"\r")
        s.wait_for("待機中", count=2, timeout=240)
        s.interrupt()
    result = scorecard(fixture, out)
    if trace:
        write_timeline(fixture, out)
    return result


# Collect the replay results for scoring.
def scorecard(fixture, out):
    clock = out / "origin"
    displays = out / "displays.jsonl"
    events = [json.loads(line) for line in displays.read_text().splitlines()] if displays.exists() else []
    origin_ns = int(clock.read_text())
    for event in events:
        event["elapsed_ms"] = (event["ns"] - origin_ns) / 1e6
    cases = json.loads((fixture / "expected.json").read_text())
    for i, case in enumerate(cases):
        low = case["start_ms"]
        high = cases[i+1]["start_ms"] if i+1 < len(cases) else float("inf")
        case["observed"] = [{**event, "delay_ms": round(event["elapsed_ms"] - case["end_ms"])}
                            for event in events if low <= event["elapsed_ms"] < high]
        case["appropriate"] = None if case["observed"] else False
    (out / "scorecard.json").write_text(json.dumps(cases, ensure_ascii=False, indent=2) + "\n")
    return out / "scorecard.json"


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("command", type=Path)
    p.add_argument("fixture", type=Path)
    p.add_argument("output", type=Path)
    p.add_argument("--openai-model")
    p.add_argument("--trace", action="store_true", help="save pipeline timings for a separate diagnostic run")
    a = p.parse_args()
    print(run(a.command.resolve(), a.fixture.resolve(), a.output.resolve(), a.openai_model, a.trace))
