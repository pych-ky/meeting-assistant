"""Compare reference and saved Speech text through the same local reply engine."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
from unicodedata import normalize


# Load a saved comparison input.
def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


# Save a comparison result as JSON.
def write_json(path, value):
    temp = path.with_suffix(".tmp")
    temp.write_text(json.dumps(value, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    temp.replace(path)


# Fingerprint a file for the comparison manifest.
def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


# Normalize text for comparing replies.
def normalize_comparison(text):
    return "".join(char for char in normalize("NFKC", text) if char.isalnum())


# Record the source identity of a reference.
def document_identity(entry):
    path = Path(entry["path"]).expanduser()
    identity = {"path": entry["path"]}
    text_suffixes = {".md", ".markdown", ".txt"}
    if entry["kind"] == "git":
        result = subprocess.run(["git", "--no-lazy-fetch", "-C", str(path), "rev-parse", "--verify", "HEAD"],
                                capture_output=True, text=True)
        return {**identity, "head": result.stdout.strip() if result.returncode == 0 else None}
    if path.is_file():
        resolved = path.resolve()
        reserved = {"secrets", "credentials", "keychains", ".ssh", ".gnupg", ".aws", ".azure", ".kube",
                    ".codex", ".claude"}
        if path.suffix.lower() not in text_suffixes or resolved.suffix.lower() not in text_suffixes or any(
            part.lower() in reserved or part.lower().startswith((".env", ".claude.json"))
            for part in (*path.parts, *resolved.parts)
        ):
            return {**identity, "ignored": True}
        return {**identity, "sha256": digest(path)}
    if not path.is_dir():
        return {**identity, "missing": True}

    files = []
    for directory, subdirectories, names in os.walk(path):
        folder = Path(directory)
        subdirectories[:] = sorted(name for name in subdirectories if not name.startswith(".")
                                   and name.lower() not in {"secrets", "credentials", "keychains"}
                                   and not (folder / name).is_symlink())
        for name in sorted(names):
            file = folder / name
            if (name.startswith(".") or file.suffix.lower() not in text_suffixes
                    or file.is_symlink() or not file.is_file()):
                continue
            info = file.stat()
            files.append([str(file.relative_to(path)), info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns])
    return {**identity, "inventorySha256": hashlib.sha256(json.dumps(files).encode()).hexdigest()}


# Prepare a repeatable set of cases from a benchmark run.
def plan_for(benchmark, source, manifest):
    reviewed = benchmark / "ai-scorecard.json"
    scorecard = reviewed if reviewed.is_file() else benchmark / "scorecard.json"
    config = benchmark / "config.json"
    cases = read_json(scorecard)
    (journal,) = (benchmark / "records").glob("*/.state/utterances.jsonl")
    utterances = [json.loads(line) for line in journal.read_text(encoding="utf-8").splitlines()]
    meeting = journal.parent.parent.name
    docs = read_json(config).get("knowledge", [])
    sources = [source / "Sources/Meeting" / file for file in ("Models.swift", "Knowledge.swift")]
    sources += [path for name in ("HostedModels.swift", "ReplyCosts.swift") for path in sources[0].parent.glob(name)]
    source_hashes = {file.name: digest(file) for file in sources}
    if manifest:
        expected = dict((Path(file).name, sha) for sha, file in
                        [line.split(maxsplit=1) for line in manifest.read_text().splitlines()])
        assert all(expected[file] == sha for file, sha in source_hashes.items()), source_hashes

    # Find the shared time range of an utterance and a turn.
    def overlap(turn, line):
        if line["source"] != turn["speaker"]:
            return 0
        return max(0, min(turn["end_ms"] * 48, line["endFrame"]) -
                   max(turn["start_ms"] * 48, line["startFrame"]))

    # Format a line as conversation context.
    def statement(line):
        utterance_id = f"{meeting}:{line['source']}:{line['segment']}:{line['startFrame']}:{line['endFrame']}"
        return {"id": utterance_id, **line}

    # Prepare the input for one comparison case.
    def build(case_id, turn, baseline=False):
        matched = []
        for line in utterances:
            intersection = overlap(turn, line)
            if intersection:
                indices = [i for i, other in enumerate(cases, 1) if overlap(other, line)]
                matched.append({**statement(line), "overlapFrames": intersection, "overlappingCases": indices})
        matched.sort(key=lambda item: item["startFrame"])
        heard = "".join(item["text"] for item in matched) if matched else None
        history_rows = sorted((line for line in utterances if line["endFrame"] <= turn["start_ms"] * 48),
                              key=lambda line: line["startFrame"])[-6:]
        history = [{"speaker": {"zoom": "相手側", "mic": "自分"}[line["source"]], "text": line["text"]}
                   for line in history_rows]
        variants = [{"name": "reference", "text": turn["text"]}, {"name": "speech", "text": heard}]
        if case_id % 2 == 0:
            variants.reverse()
        return {
            "caseID": case_id, "reference": turn["text"], "recognized": heard, "baselineOnly": baseline,
            "mapping": "missing" if not matched else (
                "merged" if any(len(item["overlappingCases"]) > 1 for item in matched) else
                ("split" if len(matched) > 1 else "single")),
            "alignedUtterances": matched, "historyUtterances": [statement(line) for line in history_rows],
            "history": history, "variants": variants,
            "sameText": heard == turn["text"],
            "sameIgnoringPunctuationAndWidth": heard is not None and
                normalize_comparison(heard) == normalize_comparison(turn["text"]),
            "expected": {"meaning": turn["expect"], "source": turn["source"]},
            "originalLive": {"observed": turn["observed"], "appropriate": turn.get("appropriate"),
                             "reviewNote": turn.get("review_note")},
        }

    replies = [(i, turn) for i, turn in enumerate(cases, 1) if turn["expect"] != "wait"]
    if not replies:
        raise ValueError("The scorecard has no expected replies")
    (first_id, first), *remaining = replies
    warmed = [build(i, turn) for i, turn in remaining]
    summary = benchmark / "ai-summary.json"
    if reviewed.is_file() and summary.is_file():
        assert len(warmed) == read_json(summary)["warmed"]["all"], "Reviewed count differs from the fixture"
    # Compare identical model inputs separately from the 43 reference-versus-Speech pairs.
    controls = [
        {**case, "variants": [{"name": "control-a", "text": case["reference"]},
                              {"name": "control-b", "text": case["reference"]}]}
        for case in warmed if case["caseID"] in {3, 5, 10, 21, 31, 41}
    ]
    return {
        "model": "SystemLanguageModel.default, ja-JP, local",
        "host": {"platform": platform.platform(), "macOS": platform.mac_ver()[0]},
        "policy": {"deadlineMs": 6000, "index": "same snapshot per process", "order": "alternating pair order",
                   "observation": "MEETING_COMPARISON build flag",
                   "history": "last six finalized utterances before fixture start, identical for both versions",
                   "alignment": "positive intersection of stored utterance and reference frames on same source; merged text intact"},
        "sourceDigests": source_hashes,
        "inputs": {"scorecard": {"path": str(scorecard), "sha256": digest(scorecard)},
                   "journal": {"path": str(journal), "sha256": digest(journal)},
                   "configuration": {"path": str(config), "sha256": digest(config)},
                   "documents": [document_identity(doc) for doc in docs],
                   "harness": {"python": digest(Path(__file__)),
                               "swift": digest(Path(__file__).with_name("ReplyComparison.swift"))}},
        "knowledge": docs, "warmup": build(first_id, first, True), "cases": warmed, "controls": controls,
    }


# Prepare or execute a comparison in its own output directory.
def run(benchmark, source, destination, manifest, plan_only=False):
    os.umask(0o077)
    destination.mkdir(parents=True, exist_ok=True)
    plan = plan_for(benchmark, source, manifest)
    plan_path = destination / "plan.json"
    if plan_path.exists():
        assert plan == read_json(plan_path), "Inputs or source changed; use a new result directory"
    else:
        write_json(plan_path, plan)
    if plan_only:
        print(plan_path)
        return

    binary = destination / "reply-comparison"
    if not binary.is_file():
        models = source / "Sources/Meeting/Models.swift"
        assert "#if MEETING_COMPARISON" in models.read_text(encoding="utf-8"), "Source must support comparison tracing"
        subprocess.run(["swiftc", "-O", "-target", "arm64-apple-macos26.0", "-swift-version", "6",
                        "-DMEETING_COMPARISON", str(source / "Sources/Meeting/Knowledge.swift"), str(models),
                        *(str(path) for name in ("HostedModels.swift", "ReplyCosts.swift") for path in models.parent.glob(name)),
                        str(Path(__file__).with_name("ReplyComparison.swift")), "-o", str(binary)], check=True)
    subprocess.run([str(binary), str(destination)], check=True)

    # Combine results across comparison runs.
    def combine(items):
        return [
            {**case, "results": [
                read_json(destination / "results" / f"{case['caseID']}-{variant['name']}.json")
                for variant in case["variants"]
            ]} for case in items
        ]

    write_json(destination / "comparison.json",
               {"cases": combine(plan["cases"]), "controls": combine(plan["controls"])})


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("benchmark", type=Path)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--manifest", type=Path)
    parser.add_argument("--plan-only", action="store_true", help="build the input plan without generating replies")
    args = parser.parse_args()
    run(args.benchmark.resolve(), args.source.resolve(), args.output.resolve(), args.manifest, args.plan_only)
