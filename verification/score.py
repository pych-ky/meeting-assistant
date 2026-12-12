"""Count every expected reply, including a wrong first answer or no display."""
import json
import math
from pathlib import Path
import statistics
import sys


# Summarize the scores from a replay.
def summarize(rows):
    correct = [r["observed"][0]["delay_ms"] for r in rows if r["appropriate"] is True and r["observed"]]
    n = len(rows)
    in_two = sum(0 <= t <= 2000 for t in correct)
    in_four = sum(0 <= t <= 4000 for t in correct)
    unreviewed = sum(r["appropriate"] is None for r in rows)
    return {
        "all": n, "appropriate": len(correct),
        "wrong": sum(bool(r["observed"]) and r["appropriate"] is False for r in rows),
        "missing": sum(not r["observed"] for r in rows), "awaiting_review": unreviewed,
        "within_2s": in_two, "within_4s": in_four,
        "median_ms": statistics.median(correct) if correct else None,
        "p95_ms": sorted(correct)[math.ceil(len(correct) * .95) - 1] if correct else None,
        "target_met": (in_two / n >= .50 and in_four / n >= .95) if n and not unreviewed else None,
    }


if __name__ == "__main__":
    rows = json.loads(Path(sys.argv[1]).read_text())
    replies = [r for r in rows if r["expect"] != "wait" and r.get("policy") != "optional"]
    result = {
        "first": summarize(replies[:1]), "warmed": summarize(replies[1:]),
        "warmed_with_sources": summarize([r for r in replies[1:] if r["source"]]),
        "warmed_without_sources": summarize([r for r in replies[1:] if not r["source"]]),
        "incorrect_displays_while_waiting": sum(len(r["observed"]) for r in rows if r["expect"] == "wait"),
    }
    optional = [r for r in rows if r.get("policy") == "optional"]
    if optional:
        result["optional"] = {
            "waited": sum(not r["observed"] for r in optional),
            "appropriate": sum(bool(r["observed"]) and r["appropriate"] is True for r in optional),
            "wrong": sum(bool(r["observed"]) and r["appropriate"] is False for r in optional),
            "awaiting_review": sum(bool(r["observed"]) and r["appropriate"] is None for r in optional),
        }
        result["incorrect_displays_while_waiting"] += sum(
            event["elapsed_ms"] < r["mic_end_ms"]
            for r in optional if "mic_end_ms" in r for event in r["observed"]
        )
    print(json.dumps(result, ensure_ascii=False, indent=2))
