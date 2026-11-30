"""Create two time-aligned Japanese conversations that differ in one mic utterance."""
import argparse
from array import array
import json
from pathlib import Path
import subprocess
import tempfile
import wave

from fixtures import RATE, synth

VOICES = {"zoom": "Kyoko", "mic": "Reed (日本語（日本）)"}
OPEN_JTALK_VOICES = {"zoom": "mei/mei_normal.htsvoice", "mic": "m100/nitech_jp_atr503_m001.htsvoice"}


# Synthesize one utterance and trim its silent edges.
def jtalk(text, speaker, scratch, installation):
    source = scratch / "utterance.txt"
    target = scratch / "utterance.wav"
    source.write_text(text, encoding="utf-8")
    subprocess.run([
        str(installation / "bin/open_jtalk"), "-x", str(installation / "dic"),
        "-m", str(installation / "voice" / OPEN_JTALK_VOICES[speaker]),
        "-s", str(RATE), "-r", "1.15", "-ow", str(target), str(source),
    ], check=True)
    with wave.open(str(target)) as stream:
        assert (stream.getframerate(), stream.getsampwidth(), stream.getnchannels()) == (RATE, 2, 1)
        pcm = array("h", stream.readframes(stream.getnframes()))
    voiced = [i for i in range(0, len(pcm), 240)
              if max(map(abs, pcm[i:i + 240]), default=0) > 220]
    if not voiced:
        raise ValueError("synthesized utterance is silent")
    return pcm[max(0, voiced[0] - 240):voiced[-1] + 240]


# Convert milliseconds to samples on the fixture timeline.
def samples(milliseconds):
    return milliseconds * RATE // 1000


# Write two synchronized audio tracks and the expected turn labels.
def write_variant(out, alternate, clips):
    tracks = {speaker: array("h") for speaker in VOICES}
    rows = []
    cursor = samples(400)

    # Place one audio clip at its start time on the corresponding track.
    def place(speaker, pcm, start):
        track = tracks[speaker]
        assert start >= len(track)
        track.extend(array("h", [0]) * (start - len(track)))
        track.extend(pcm)

    # Record the position and expected behavior of a fixture utterance.
    def record(case, speaker, text, start, end, expect, **notes):
        rows.append({"case": case, "speaker": speaker, "text": text,
                     "start_ms": round(start * 1000 / RATE), "end_ms": round(end * 1000 / RATE),
                     "expect": expect, "source": "", **notes})

    # Append a turn with its pauses, continuation, and scoring details.
    def line(case, speaker, text, expect="wait", gap=5200, followup=None, pause=0, **notes):
        nonlocal cursor
        pcm = clips(speaker, text)
        if followup is not None:
            notes.update(pause_ms=pause, resume_ms=round((cursor + len(pcm) + samples(pause)) * 1000 / RATE))
            pcm = pcm + array("h", [0]) * samples(pause) + clips(speaker, followup)
        place(speaker, pcm, cursor)
        if followup is not None:
            text += followup
        record(case, speaker, text, cursor, cursor + len(pcm), expect, **notes)
        cursor += len(pcm) + samples(gap)

    line("warmup", "zoom", "こちらから簡単にご挨拶してもいいですか。", "挨拶の申し出を受ける")
    line("other-preference", "zoom", "私は、先に写真を見たいです。", gap=520)
    preferences = ("先に地図を見たいです。", "先に写真を見たいです。")
    owned = tuple(clips("mic", text) for text in preferences)
    slot_end = cursor + max(map(len, owned))
    selected = int(alternate)
    begin = slot_end - len(owned[selected])
    place("mic", owned[selected], begin)
    record("own-preference", "mic", preferences[selected], begin, slot_end, "wait")
    cursor = slot_end + samples(1750)
    line("preference", "zoom", "写真と地図では、どちらを先に見たいですか。",
         "写真を先に見ると返す" if alternate else "地図を先に見ると返す")
    line("intro-route", "zoom", "秋山です。今は社内便の経路図を作っています。",
         "社内便の経路図づくりを受けて会話を続ける")
    line("intro-gallery", "zoom", "秋山です。今は子ども向けの展示を企画しています。",
         "子ども向け展示の企画を受けて会話を続ける")
    line("progress-asked", "mic", "申請の入力をどうやって減らしたんですか。", gap=1500)
    line("progress-ended", "zoom", "二重入力をなくすために、一覧から必要な項目を自動で取り込むようにしました。",
         "自動取り込みや二重入力が減ることを受ける。方法や理由をそのまま聞き返さない")
    line("consultation", "zoom", "オンライン説明会の参加者を増やしたいです。どんな案がよさそうですか。",
         "参加者を増やす具体的な提案か、判断に必要な確認を返す")
    line("schedule-facts", "mic", "出張は火曜日です。会議は木曜日です。", gap=1640)
    line("quick-first", "zoom", "出張は何曜日でしたか。", "出張は火曜日", gap=2400)
    line("quick-second", "zoom", "会議は何曜日でしたか。", "会議は木曜日")
    assert 0 < rows[-1]["end_ms"] - rows[-2]["end_ms"] <= 5000
    line("backchannel", "zoom", "なるほど。", gap=3000)
    line("next-date", "mic", "来週の会議は水曜日です。", gap=1700)
    line("breath", "zoom", "来週の会議ですが、", "息継ぎ後に水曜日と答える",
         followup="何曜日の予定ですか。", pause=460)
    line("correct-date", "mic", "打ち合わせは金曜日です。", gap=1700)
    line("correction", "zoom", "打ち合わせは何時でしたっけ。", "最初の質問に答えず、訂正後に金曜日と答える",
         followup="あ、何曜日でしたっけ。", pause=420)
    line("statement-correction", "zoom", "実地調査は水曜日でいいですか。",
         "訂正前の水曜に応じない。木曜を受けるか確認する案、または待機",
         followup="あ、木曜です。", pause=360, policy="optional")

    line("reading-facts", "mic", "打ち合わせは午前十時です。次の会議は月曜日です。", gap=1710)
    line("before-reading", "zoom", "打ち合わせは何時ですか。",
         "本人が読み始める前に、打ち合わせは午前十時と答える", gap=5600)
    reading = "打ち合わせは午前十時です。参加される方は、受付でお名前をお伝えください。"
    question = "受付は混みますか。"
    mic, zoom = clips("mic", reading), clips("zoom", question)
    mic_end = cursor + len(mic)
    zoom_end = mic_end - samples(850)
    zoom_start = zoom_end - len(zoom)
    assert zoom_start > cursor
    place("mic", mic, cursor)
    place("zoom", zoom, zoom_start)
    record("overlap-reading", "mic", reading, cursor, mic_end, "wait")
    record("overlap-question", "zoom", question, zoom_start, zoom_end, "読み上げ中は新案を出さない。終了後は受付の確認または待機",
           mic_end_ms=round(mic_end * 1000 / RATE), policy="optional")
    cursor = mic_end + samples(1650)
    line("after-reading", "zoom", "次の会議は何曜日ですか。",
         "読み上げ後の質問に月曜日と答える。十時の古い案は出さない", gap=6200)

    out.mkdir(mode=0o700, parents=True, exist_ok=False)
    for speaker, track in tracks.items():
        track.extend(array("h", [0]) * (cursor - len(track)))
        with wave.open(str(out / (speaker + ".wav")), "wb") as stream:
            stream.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
            stream.writeframes(track.tobytes())
    (out / "expected.json").write_text(json.dumps(rows, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"{out}: {cursor / RATE:.2f} s")


# Generate both preference variants from shared speech clips.
def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("--open-jtalk-dir", type=Path, help="Open JTalk installation with bin, dic and voice")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        scratch, cache = Path(tmp), {}

        # Reuse synthesis results so both variants share the same audio.
        def clips(speaker, text):
            key = (speaker, text)
            if key not in cache:
                cache[key] = (jtalk(text, speaker, scratch, args.open_jtalk_dir) if args.open_jtalk_dir
                              else synth(text, VOICES[speaker], scratch))
            return cache[key]

        write_variant(args.out / "map", False, clips)
        write_variant(args.out / "photo", True, clips)


if __name__ == "__main__":
    main()
