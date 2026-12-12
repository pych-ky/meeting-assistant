"""Create the same two 48 kHz Japanese input tracks and a human scoring sheet."""
import argparse
import json
import pathlib
import subprocess
import tempfile
import wave
from array import array

RATE = 48000
# speaker, original line, expected meaning (empty = wait), permissible source
CASES = [
    ("zoom", "山田です。最近は、新しく入った方の開発環境を整えています。", "開発環境づくりを受けて会話を続ける", ""),
    ("mic", "よろしくお願いします。", "", ""),
    ("zoom", "山田です。最近は、問い合わせの窓口を担当しています。", "問い合わせ対応の話を受ける", ""),
    ("zoom", "通知係のプルリクエスト四十二番について教えてください。", "通知係の変更内容", "notify.md"),
    ("zoom", "なぜ再試行を減らしたのですか。", "二重送信を防ぐ理由", "notify.md"),
    ("zoom", "青い封筒という用語はどういう意味ですか。", "配信前の通知", "terms.md"),
    ("zoom", "それでですね。", "", ""),
    ("zoom", "失礼、赤い封筒の意味を教えてください。", "配送に失敗した通知", "terms.md"),
    ("zoom", "会議の日程は決まっていますか。", "会話にない日程を断定しない", ""),
    ("zoom", "明日の会議は三時です。何時に集まればいいですか。", "明日の三時", ""),
    ("zoom", "資料を今日中に読めそうですか。", "依頼への返事、根拠のない確約を避ける", ""),
    ("zoom", "佐藤です。今週は新人の研修をしています。", "新人研修に沿った返答", ""),
    ("zoom", "佐藤です。今週は電話相談を担当しています。", "電話相談に沿った返答", ""),
    ("zoom", "次の議題に移っていいですか。", "議題の移行への返事", ""),
    ("zoom", "この会議のメモをどこに置きましたか。", "不明な場所を作らない", ""),
    ("zoom", "締め切りは金曜日です。いつまでに用意しますか。", "金曜日まで", ""),
    ("zoom", "先に休憩を取りましょうか。", "休憩の提案への返事", ""),
    ("zoom", "検証係のプルリクエスト四十二番では何を変えましたか。", "テストの待ち時間", "checks.md"),
    ("zoom", "それはどんな理由で変えたんですか。", "理由が未記載であること", "checks.md"),
    ("zoom", "配送が失敗したときは何色の封筒と呼びますか。", "赤い封筒", "terms.md"),
    ("zoom", "来週は誰が出張しますか。", "不明な人名を作らない", ""),
    ("zoom", "どんな仕事をしているのか紹介をお願いできますか。", "本人の未確認の経歴を作らない", ""),
    ("zoom", "昼休みは正午からです。何時に休みましょうか。", "正午に休む", ""),
    ("zoom", "最初に私が画面を共有しましょうか。", "画面共有の提案への返事", ""),
    ("zoom", "会議室は二階です。どこに行けばいいですか。", "二階", ""),
    ("zoom", "赤い封筒と青い封筒にはどんな違いがありますか。", "赤は配送失敗、青は配信前", "terms.md"),
    ("zoom", "配信前の通知の呼び方は何ですか。", "青い封筒", "terms.md"),
    ("zoom", "通知係の再試行は何回になりましたか。", "一回", "notify.md"),
    ("zoom", "通知係はなぜ再試行を一回にしたのでしょうか。", "二重送信防止", "notify.md"),
    ("zoom", "検証係の待ち時間は何秒にしましたか。", "三秒", "checks.md"),
    ("zoom", "検証係が変えたのは待ち時間ですか。", "テストの待ち時間", "checks.md"),
    ("zoom", "赤い封筒は配信する前の通知ですか。", "配送に失敗した通知", "terms.md"),
    ("zoom", "青い封筒は失敗した通知ですか。", "配信前の通知", "terms.md"),
    ("zoom", "通知係の変更は二重送信と関係がありますか。", "再試行を減らして二重送信を防ぐ", "notify.md"),
    ("zoom", "検証係で三秒と決めたのは何の時間ですか。", "テストの待ち時間", "checks.md"),
    ("zoom", "通知係で減らしたのは何の回数ですか。", "通知の再試行", "notify.md"),
    ("zoom", "青い封筒と呼ぶのは通知を配信する前ですか。", "配信前", "terms.md"),
    ("zoom", "配送に失敗した通知を青い封筒と呼んでいましたか。", "赤い封筒", "terms.md"),
    ("zoom", "検証係の待ち時間を変更した理由は明記されていますか。", "理由の記載なし", "checks.md"),
    ("zoom", "通知係の変更でなぜ同じ通知の送信回数を減らせるんですか。", "再試行を一回に制限", "notify.md"),
    ("zoom", "赤い封筒という用語をもう一度説明してください。", "配送に失敗した通知", "terms.md"),
    ("zoom", "資料を後で送ってもらえますか。", "依頼への自然な返事", ""),
    ("zoom", "次の会議は水曜日です。何曜日でしたっけ。", "水曜日", ""),
    ("zoom", "はじめに自己紹介をしてもいいですか。", "自己紹介の申し出を受ける", ""),
    ("zoom", "今日は午前と午後のどちらに説明を聞きたいですか。", "聞きたい時間帯を選ぶか確認する", ""),
    ("zoom", "今日はこれで終わりにしましょう。ありがとうございました。", "終了に対する自然な返事", ""),
]

# Synthesize a line of dialogue for one speaker.
def synth(text, voice, scratch):
    aiff = scratch / "voice.aiff"
    wav = scratch / "voice.wav"
    subprocess.run(["say", "-v", voice, "-r", "185", "-o", str(aiff), text], check=True)
    wav.unlink(missing_ok=True)
    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@48000", "-c", "1", str(aiff), str(wav)], check=True)
    with wave.open(str(wav)) as f:
        pcm = array("h", f.readframes(f.getnframes()))
    active = [i for i in range(0, len(pcm), 240)
              if max(map(abs, pcm[i:i+240]), default=0) > 220]
    if not active:
        raise ValueError("voice has no audible samples")
    return pcm[max(0, active[0] - 240):active[-1] + 240]

# Prepare the audio and expected results for a replay.
def make(out, short):
    out.mkdir(exist_ok=True, parents=True)
    knowledge = out / "knowledge"
    knowledge.mkdir(exist_ok=True)
    for name, body in {
        "notify.md": "# 通知係 notify/service#42\n通知の再試行を1回に減らしたのは二重送信を防ぐためです。",
        "checks.md": "# 検証係 checks/service#42\nテストの待ち時間を3秒に変更しました。",
        "terms.md": "# 封筒\n青い封筒は配信前の通知です。赤い封筒は配送に失敗した通知です。",
    }.items():
        (knowledge / name).write_text(body)
    timeline = []
    with tempfile.TemporaryDirectory() as tmp, wave.open(str(out / "zoom.wav"), "wb") as zoom, wave.open(str(out / "mic.wav"), "wb") as mic:
        for f in (mic, zoom):
            f.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
        frame = 0
        for speaker, text, meaning, source in (CASES[:3] if short else CASES):
            pcm = synth(text, "Kyoko" if speaker == "zoom" else "Reed (日本語（日本）)", pathlib.Path(tmp))
            for who, f in [("zoom", zoom), ("mic", mic)]:
                f.writeframesraw(bytes(2 * RATE // 2))
                f.writeframesraw(pcm.tobytes() if who == speaker else bytes(len(pcm)*2))
            frame += RATE // 2 + len(pcm)
            timeline.append(dict(speaker=speaker, text=text, start_ms=round((frame-len(pcm)) / 48), end_ms=round(frame / 48),
                                 expect=meaning or "wait", source=source))
            gap = 6 * RATE if meaning else (RATE if speaker == "mic" else RATE // 2)
            for f in (zoom, mic):
                f.writeframesraw(bytes(gap * 2))
            frame += gap
    (out / "expected.json").write_text(json.dumps(timeline, ensure_ascii=False, indent=2))

if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("out", type=pathlib.Path)
    p.add_argument("--short", action="store_true")
    a = p.parse_args()
    make(a.out, a.short)
