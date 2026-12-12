# Serve controlled responses and check outgoing model requests.
from collections import Counter
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import subprocess
import sys
from threading import Thread

root = Path(sys.argv[1])

class Handler(BaseHTTPRequestHandler):
    # Suppress routine HTTP server output.
    def log_message(self, *args):
        pass

    # Record one model request and send its fixture response.
    def do_POST(self):
        assert self.path == "/v1/responses"
        assert self.headers.get("Authorization") is None
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        body = json.loads(request["input"])
        label = request["text"]["format"]["name"]
        with (root / "wire-requests.jsonl").open("a") as log:
            log.write(json.dumps(request, ensure_ascii=False) + "\n")
        if label == "summary":
            line = body["lines"][0]
            source = "nonexistent" if request["model"] == "fixture-bad-summary" else line["id"]
            result = {"points": [{"text": line["text"], "sourceIDs": [source]}], "actions": [], "decisions": []}
        else:
            question = body["question"]
            sources = body["sources"]
            result = {"action": "reply", "mode": "clarify", "text": "どの資料が該当しますか？",
                      "sourceIDs": [], "supportingQuote": ""}
            if "during-delete" in question and sources:
                (root / "wire-delete-pending.md").unlink()
                result.update({"mode": "grounded", "text": "開始した後に削除される資料です。",
                               "sourceIDs": ["s1"], "supportingQuote": "開始した後に削除される資料です。"})
            if "false-source" in question:
                result.update({"mode": "grounded", "text": "二重送信を防ぐためです。",
                               "sourceIDs": ["s9"], "supportingQuote": "通知の二重送信を防ぐため"})
            elif "reason-not-in-source" in question:
                result.update({"mode": "grounded", "text": "通知の見落としを減らすためです。",
                               "sourceIDs": ["s1"], "supportingQuote": "再試行回数は1回"})
            elif sources and "during-delete" not in question:
                result.update({"mode": "grounded", "text": "二重送信を防ぐためです。",
                               "sourceIDs": ["s1"], "supportingQuote": "通知の二重送信を防ぐため"})
        payload = json.dumps({"status": "completed", "output": [{"content": [{"type": "output_text",
                              "text": json.dumps(result, ensure_ascii=False)}]}]}, ensure_ascii=False).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

# Check the recorded payloads against the expected model scenarios.
def check_requests():
    records = [json.loads(line) for line in (root / "wire-requests.jsonl").read_text().splitlines()]
    tags = Counter()
    for request in records:
        assert request["store"] is False
        assert request["tools"] == []
        assert request["text"]["format"]["strict"]
        body = json.loads(request["input"])
        assert all(x not in request["input"] for x in ("PRIVATE_BYTES_NEVER_SEND", "PRIVATE_TITLE_NEVER_SEND",
                   "wire-private", "wire-approved", '"audio"', ".md", str(root), "通知の再試行資料タイトル",
                   "HIST_1_END", "HIST_2_END", "permission-revoked", "stale-before-send", "mixed-local"))
        if request["text"]["format"]["name"] == "reply":
            assert set(body) == {"question", "history", "sources", "target"}
            assert len(body["history"]) <= 6
            assert all(set(src) == {"id", "excerpt"} for src in body["sources"])
            label = body["question"].split()[-1]
            if label in ("cloud-local", "cloud-cloud"):
                assert [line["text"] for line in body["history"]] == [f"歴史行_HIST_{n}_END" for n in range(3, 9)]
                assert "APPROVED_PUBLIC_EXCERPT" in body["sources"][0]["excerpt"]
            if label == "version-replaced":
                assert not body["sources"]
            tags[(label, "reply")] += 1
        else:
            assert set(body) == {"lines", "priorNotes"}
            assert not body["priorNotes"]
            assert all(set(line) == {"id", "speaker", "time", "text"} for line in body["lines"])
            allowed = request["text"]["format"]["schema"]["properties"]["points"]["items"]["properties"]["sourceIDs"]["items"]["enum"]
            assert sorted({line["id"] for line in body["lines"]}) == allowed
            assert all(source.startswith("u") and source[1:].isdigit() for source in allowed)
            label = ("fraud-id-summary" if request["model"] == "fixture-bad-summary"
                     else body["lines"][0]["text"].split()[-1])
            tags[(label, "summary")] += 1
    assert tags == {
        ("cloud-local", "reply"): 1, ("local-cloud", "summary"): 1,
        ("cloud-cloud", "reply"): 1, ("cloud-cloud", "summary"): 1,
        ("spoken-pr", "reply"): 1,
        ("version-replaced", "reply"): 1, ("during-delete", "reply"): 2,
        ("false-source", "reply"): 1, ("reason-not-in-source", "reply"): 1,
        ("fraud-id-summary", "summary"): 2,
    }, tags
    print(f"PASS {len(records)} requests, all payload checks, zero prohibited document excerpts or metadata")
    for key, count in sorted(tags.items()):
        print(key, count)


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    worker = Thread(target=server.serve_forever, daemon=True)
    worker.start()
    try:
        subprocess.run([sys.argv[2], str(root), str(server.server_address[1])], check=True)
    finally:
        server.shutdown()
    check_requests()
