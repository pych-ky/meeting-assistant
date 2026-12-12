"""Align test-only pipeline events to the fixed recording and preserve overlapping stages."""
import argparse
from bisect import bisect_right
from collections import defaultdict
import json
from pathlib import Path


# Read recorded timing events.
def read_trace(path):
    return sorted((json.loads(line) for line in path.read_text().splitlines()), key=lambda event: event["ns"])


# Convert a timestamp to milliseconds from a reference point.
def milliseconds(ns, origin):
    return round((ns - origin) / 1_000_000, 3)


# Pair operation boundaries into timing intervals.
def spans(events, origin):
    pending = {}
    completed = []
    for event in events:
        if event.get("phase") == "begin":
            pending[event["span"]] = event
        elif event.get("phase") == "end":
            start = pending.pop(event["span"])
            assert (start["event"], start["revision"]) == (event["event"], event["revision"])
            completed.append({
                "event": event["event"], "revision": event["revision"], "startMs": milliseconds(start["ns"], origin),
                "endMs": milliseconds(event["ns"], origin), "durationMs": milliseconds(event["ns"], start["ns"]),
                "detail": start.get("detail"), "outcome": event.get("detail"),
            })
    for start in pending.values():
        completed.append({"event": start["event"], "revision": start["revision"],
                          "startMs": milliseconds(start["ns"], origin), "endMs": None,
                          "detail": start.get("detail"), "outcome": "unfinished"})
    return sorted(completed, key=lambda entry: entry["startMs"])


# Measure turn events relative to the end of speech.
def turn_timeline(events, speech_end_ns):
    stages = spans(events, speech_end_ns)
    points = []
    last_voice = max((event.get("fields", {}).get("lastVoiceFrame", -1) for event in events), default=-1)
    availability = []
    for event in events:
        if event.get("phase"):
            continue
        point = {"event": event["event"], "revision": event["revision"],
                 "atMs": milliseconds(event["ns"], speech_end_ns)}
        if "detail" in event:
            point["detail"] = event["detail"]
        if "fields" in event:
            point["fields"] = event["fields"]
        if point["event"] == "availability":
            availability.append(point)
        points.append(point)
    ready = next((point["atMs"] for point in points
                  if point["event"] == "asr_update"
                  and point.get("fields", {}).get("coversVoiceTail") == 1
                  and point["fields"]["lastVoiceFrame"] == last_voice), None)
    if ready is None:
        ready = next((point["atMs"] for point in availability
                      if point["fields"]["asr_ready"] == 1 and point["fields"]["lastVoiceFrame"] == last_voice), None)
    display = next((stage for stage in stages if stage["event"] == "terminal_write"
                    and stage["outcome"] == "displayed"), None)
    for stage in stages:
        if stage["event"] != "generation" or stage["endMs"] is None:
            continue
        start, end = stage["startMs"], stage["endMs"]
        stage["beforeSpeechEndMs"] = round(max(0, min(end, 0) - start), 3)
        stage["beforeAsrTailCoveredMs"] = None if ready is None else round(max(0, min(end, ready) - start), 3)
    return {
        "stream": events[0]["stream"], "turnFrame": events[0]["turnFrame"], "voiceEndFrame": last_voice,
        "asrTailCoveredMs": ready, "firstDisplayMs": None if display is None else display["endMs"],
        "lastAvailability": availability[-1]["fields"] if availability else None,
        "stages": stages, "events": points,
    }


# Save the timing breakdown for the replay.
def write_timeline(fixture, out):
    reference = json.loads((fixture / "expected.json").read_text())
    origin = int((out / "origin").read_text())
    raw = read_trace(out / "timing.jsonl")
    stream_ids = {event["stream"] for event in raw}
    if len(stream_ids) > 1:
        raise ValueError("Timing alignment requires one recording segment; use the raw events for paused playback.")
    groups = defaultdict(list)
    for event in raw:
        groups[(event["stream"], event["turnFrame"])].append(event)
    starts = [entry["start_ms"] for entry in reference]
    assigned = defaultdict(list)
    unmatched = []
    for (_, turn_frame), events in groups.items():
        # The PCM frame containing a fixture onset can start up to one 20 ms block earlier.
        approximate_onset = turn_frame * 1000 / 48_000
        index = bisect_right(starts, approximate_onset + 20) - 1
        if index < 0 or approximate_onset > reference[index]["end_ms"] + 20:
            unmatched.append({"turnFrame": turn_frame, "events": events})
            continue
        speech_end_ns = origin + reference[index]["end_ms"] * 1_000_000
        assigned[index].append(turn_timeline(events, speech_end_ns))
    rows = []
    for index, expected in enumerate(reference):
        turns = assigned[index]
        displays = [turn["firstDisplayMs"] for turn in turns if turn["firstDisplayMs"] is not None]
        rows.append({"case": index + 1, **expected, "firstDisplayMs": min(displays) if displays else None, "turns": turns})
    result = {"clock": "DispatchTime.uptimeNanoseconds", "originNs": origin, "relativeTo": "fixture end_ms",
              "cases": rows, "unmatchedTurns": unmatched, "rawEventCount": len(raw)}
    path = out / "timing.json"
    path.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
    return path


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixture", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    print(write_timeline(args.fixture, args.output))
