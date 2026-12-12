"""Verify storage with synthetic stereo PCM and controlled process interruption."""

import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import selectors
import signal
import stat
import subprocess
import tempfile


# Compile a storage probe with controlled interruption points.
def build_probe(root):
    source = Path(__file__).resolve().parents[1] / 'Sources' / 'Meeting'
    test = Path(__file__).with_name('StorageProbe.swift')
    storage = (source / 'Storage.swift').read_text()
    files = (source / 'StorageFiles.swift').read_text()
    stages = [
        ('        pending.removeFirst(bytes)\n', '        Fault.stop("pcm")\n'),
        ('        try StorageFiles.publish(temporary, as: url, overwrite: artifact != .summary)\n',
         '        Fault.stop(artifact.rawValue)\n'),
    ]
    for marker, hook in stages:
        assert storage.count(marker) == 1, marker
        storage = storage.replace(marker, marker + hook)
    marker = '        let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)'
    assert files.count(marker) == 1, marker
    files = files.replace(marker, '''        if temporary.lastPathComponent.contains(".pcm-"),
           ProcessInfo.processInfo.environment["TEST_DISK"] == "full" {
            throw failure("録音を書き込めません", temporary, code: ENOSPC)
        }
''' + marker)
    marker = '        try file.write(contentsOf: data)'
    start = files.index('    static func append(')
    files = files[:start] + files[start:].replace(marker, '''        if url.lastPathComponent == "utterances.jsonl", Fault.matches("journal") {
            try file.write(contentsOf: data.prefix(data.count / 2))
            try file.synchronize()
            Fault.stop("journal")
        }
''' + marker, 1)
    fault = '''import Darwin
import Foundation

enum Fault {
    static func matches(_ point: String) -> Bool {
        ProcessInfo.processInfo.environment["TEST_KILL_AT"] == point
    }
    static func stop(_ point: String) {
        guard matches(point) else { return }
        FileHandle.standardError.write(Data(("stop:" + point + "\\n").utf8))
        raise(SIGSTOP)
    }
}
'''
    for name, text in [('Storage.swift', storage), ('StorageFiles.swift', files), ('Fault.swift', fault)]:
        (root / name).write_text(text)
    sources = [test, root / 'Fault.swift', *sorted(source.glob('Capture*.swift')), *sorted(root.glob('Storage*.swift'))]
    binary = root / 'probe'
    subprocess.run(['swiftc', '-O', '-DMEETING_TESTING', '-swift-version', '6', '-target', 'arm64-apple-macos26.0',
                    '-o', str(binary), *map(str, sources)], check=True)
    return binary


# Run a single storage operation and capture its outcome.
def run(mode, name, *args, ok=True, env=None):
    result = subprocess.run([probe, mode, str(cases / name), *map(str, args)], capture_output=True, text=True,
                            env={**os.environ, **(env or {})}, timeout=30)
    assert (result.returncode == 0) is ok, (mode, name, result)
    return result


# List the artifacts left by a recording.
def files(name):
    record, = (cases / name / 'records').glob('20*')
    return record, record / '.state', record / 'audio.m4a', record / 'transcript.md', (cases / name / 'summaries' / (record.name + '.md'))


# Check that the expected final files are present.
def all_final(name, frames, count):
    record, state, audio, transcript, summary = files(name)
    assert transcript.read_text().startswith('[元の音声](audio.m4a)\n')
    assert transcript.read_text().count('] ') == count
    assert summary.read_text().startswith('<!-- meeting: ')
    result = subprocess.run([probe, 'inspect', str(audio)], capture_output=True, check=True, text=True)
    length, rate, channels, left, right = result.stdout.split()
    assert int(length) == frames and float(rate) == 48000 and int(channels) == 2
    assert (float(left) > float(right) > 0) if count else (float(left) == float(right) == 0)
    assert not list(state.glob('*.pcm'))
    for f in [record, state, audio, transcript, summary, state / 'manifest.json']:
        assert stat.S_IMODE(f.stat().st_mode) == (0o700 if f.is_dir() else 0o600), (f, f.stat())
    return {str(f): hashlib.sha256(f.read_bytes()).hexdigest() for f in [audio, transcript, summary]}


# Wait for a storage process at a known checkpoint.
@contextmanager
def paused_probe(command, name, point, frames=240_001):
    env = {**os.environ, 'TEST_KILL_AT': point}
    with subprocess.Popen([probe, command, str(cases / name), str(frames)], stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, env=env, bufsize=0) as process:
        try:
            with selectors.DefaultSelector() as sel:
                sel.register(process.stderr, selectors.EVENT_READ)
                captured = b''
                expected = b'stop:' + point.encode() + b'\n'
                while expected not in captured:
                    assert sel.select(20), captured
                    data = os.read(process.stderr.fileno(), 4096)
                    assert data, captured
                    captured += data
            yield
        finally:
            if process.poll() is None:
                process.kill()
            stdout, stderr = process.communicate(timeout=10)
        assert stdout == b'' and process.returncode == -signal.SIGKILL, (stdout, stderr)


# Interrupt the probe at the requested save step.
def kill_at(name, point, command='normal', frames=240_001):
    with paused_probe(command, name, point, frames):
        pass


# Check that repeated recovery preserves completed output.
def recover_twice(name, frames, count, expect_calls=None):
    result = run('recover', name)
    assert result.stdout == ''
    if expect_calls is not None:
        assert result.stderr.count("recognize ") == expect_calls, result.stderr
    hashes = all_final(name, frames, count)
    second = run('recover', name)
    assert second.stdout == '' and second.stderr == ''
    assert hashes == all_final(name, frames, count)


# Verify the stored result after capture stops unexpectedly.
def check_interrupted_capture(mode, expected, frames, *, crash=False):
    if crash:
        kill_at(mode, 'interior-gap', command=mode)
        result = run('recover', mode, ok=False)
    else:
        result = run(mode, mode, ok=False)
    _, state, audio, transcript, summary = files(mode)
    assert result.stdout == '' and '要約は未作成' in result.stderr
    assert 'summarize ' not in result.stderr and not summary.exists()
    assert not list(state.glob('*.pcm'))
    manifest = json.loads((state / 'manifest.json').read_text())
    actual = [(g['range']['source'], g['range']['startFrame'], g['range']['endFrame'])
              for g in manifest['captureGaps']]
    assert actual == expected, actual
    sound, text = audio.read_bytes(), transcript.read_bytes()
    assert '> 録音の一部が欠けています' in text.decode()
    check_audio = subprocess.run([probe, 'inspect', audio], capture_output=True, check=True, text=True)
    assert check_audio.stdout.split()[:3] == [str(frames), '48000.0', '2']
    again = run('recover', mode, ok=False)
    assert again.stdout == '' and '要約は未作成' in again.stderr
    assert 'recognize ' not in again.stderr and 'summarize ' not in again.stderr
    assert audio.read_bytes() == sound and transcript.read_bytes() == text
    print(f"PASS {mode}: gaps={expected}, saved frames={frames}")


# Run storage and recovery checks in temporary directories.
def main():
    global cases, probe
    parser = argparse.ArgumentParser()
    parser.add_argument("--evidence", type=Path)
    arguments = parser.parse_args()
    evidence = arguments.evidence or Path(tempfile.mkdtemp(prefix="meeting-storage-"))
    evidence = evidence.resolve()
    evidence.mkdir(parents=True, exist_ok=True)
    probe = build_probe(Path(tempfile.mkdtemp(prefix='build-', dir=evidence)))
    cases = Path(tempfile.mkdtemp(prefix="cases-", dir=evidence))
    print(f"EVIDENCE {cases}", flush=True)

    run('echo', 'echo')
    print("PASS echo suppression retains simultaneous independent microphone speech at 40% RMS")

    mic_gap = [('mic', 1920, 5760)]
    check_interrupted_capture('capture-interior-mic', mic_gap, 7680)
    check_interrupted_capture('capture-interior-zoom', [('zoom', 1920, 5760)], 7680)
    check_interrupted_capture('capture-interior-multiple', mic_gap + [('mic', 6720, 13440)], 15360)
    check_interrupted_capture('capture-interior-cut', [('mic', 1920, 2400)], 2400)
    check_interrupted_capture('capture-interior-tail', mic_gap + [('mic', 6720, 7680)], 7680)
    check_interrupted_capture('capture-interior-quiet', mic_gap, 7680)
    check_interrupted_capture('capture-interior-crash', mic_gap, 7680, crash=True)

    result = run('capture-interior-silent', 'capture-interior-silent')
    assert len(result.stdout.splitlines()) == 2 and 'summarize ' not in result.stderr
    _, _, _, _, summary = files('capture-interior-silent')
    assert '発言なし' in summary.read_text()
    all_final('capture-interior-silent', 7680, 0)
    print("PASS received silent samples are not missing data")

    result = run('capture-interior-jitter', 'capture-interior-jitter')
    assert len(result.stdout.splitlines()) == 2
    all_final('capture-interior-jitter', 7680, 2)
    print("PASS eight-frame timestamp deviations within the drift tolerance preserve continuous data")

    result = run('capture-interior-normal-tail', 'capture-interior-normal-tail')
    assert len(result.stdout.splitlines()) == 2
    all_final('capture-interior-normal-tail', 7680, 2)
    print("PASS a final packet difference at normal stop is not classified as a dropout")

    for mode in ("capture-loss", "capture-loss-quiet"):
        result = run(mode, mode, ok=False)
        _, state, audio, transcript, summary = files(mode)
        assert result.stdout == '' and '相手側 00:00:00.040〜00:00:00.049' in result.stderr
        assert '要約は未作成' in result.stderr and 'summarize ' not in result.stderr
        assert audio.exists() and transcript.exists() and not summary.exists()
        assert not list(state.glob('*.pcm'))
        assert '> 録音の一部が欠けています' in transcript.read_text()
        if mode == "capture-loss":
            assert '相手側が切れた後の発言' in transcript.read_text()
        check_audio = subprocess.run([probe, 'inspect', audio], capture_output=True, check=True, text=True)
        assert check_audio.stdout.split()[0] == '2390'
        sound, text = audio.read_bytes(), transcript.read_bytes()
        result = run('recover', mode, ok=False)
        assert result.stdout == '' and '要約は未作成' in result.stderr
        assert 'recognize ' not in result.stderr and 'summarize ' not in result.stderr
        assert audio.read_bytes() == sound and transcript.read_bytes() == text
    print("PASS interrupted Zoom preserves the microphone tail and records loss even when the surviving track is silent")

    result = run('capture-loss-resume', 'capture-loss-resume')
    assert len(result.stdout.splitlines()) == 2
    _, _, _, transcript, _ = files('capture-loss-resume')
    assert '録音の一部が欠けています' not in transcript.read_text()
    all_final('capture-loss-resume', 2520, 4)
    print("PASS a gap outside committed audio does not mark innocent frames of a later segment missing")

    result = run('keep-live', 'short', 500)
    assert len(result.stdout.splitlines()) == 2 and 'recognize ' not in result.stderr
    all_final('short', 500, 2)
    print("PASS short 500-frame stereo AAC, channel order and privacy, timestamp ordering, duplicate JSONL and stdout contract")

    _, _, _, transcript, _ = files('short')
    timestamps = transcript.stat()
    os.utime(transcript, ns=(timestamps.st_atime_ns, timestamps.st_mtime_ns + 1_000_000_000))
    result = run('recover', 'short')
    assert result.stdout == '' and ' true' in result.stderr
    assert 'recognize ' not in result.stderr and 'summarize ' not in result.stderr
    result = run('recover', 'short')
    assert result.stdout == '' and result.stderr == ''
    print("PASS changed metadata causes a one-time content check and unchanged completed records are skipped")

    result = run('keep-two', 'pause', 4800)
    assert len(result.stdout.splitlines()) == 2 and result.stderr.count('recognize ') == 3
    all_final('pause', 7110, 4)
    print("PASS adjacent playback frames after pause, saved speech from both segments")

    result = run('keep-live', 'silent', 500, 'silent', env={"TEST_SUMMARIZE": "fail"})
    assert len(result.stdout.splitlines()) == 2 and 'summarize ' not in result.stderr and 'recognize ' not in result.stderr
    _, _, _, _, summary = files('silent')
    assert '発言なし' in summary.read_text()
    all_final('silent', 500, 0)
    print("PASS confirmed silent recording creates summary without calling model")

    for point in ('pcm', 'journal', 'audio', 'transcript', 'summary'):
        kill_at(point, point)
        frames = 240_000 if point in ('pcm', 'journal') else 240_001
        recover_twice(point, frames, 2, expect_calls=2 if point in ('pcm', 'journal', 'audio') else 0)
        print(f"PASS kill -9 at {point}, replay in same ID twice, no duplicate artifacts/stdout")

    kill_at('no-commit', 'empty-crash', command='empty-crash', frames=1000)
    result = run('recover', 'no-commit', ok=False)
    assert result.stdout == '' and '確定済みの録音区間がありません' in result.stderr
    print("PASS interrupted recording with zero committed PCM reports capture failure")

    kill_at('corrupt', 'journal')
    _, state, audio, transcript, summary = files('corrupt')
    chunk, = state.glob('*.pcm')
    data = bytearray(chunk.read_bytes())
    data[500] ^= 1
    chunk.write_bytes(data)
    result = run('recover', 'corrupt', ok=False)
    assert not audio.exists() and not summary.exists() and '録音区間の内容が一致しません' in result.stderr
    assert result.stdout == ''
    print("PASS same-length PCM corruption preserves data and leaves meeting incomplete")

    kill_at('gap', 'journal', frames=480_001)
    _, state, audio, transcript, summary = files('gap')
    early, late = sorted(state.glob('*.pcm'), key=lambda f: int(f.name.split('-')[1]))
    early.unlink()
    result = run('recover', 'gap', ok=False)
    assert result.stdout == '' and '録音に欠損か重複があります' in result.stderr and late.exists()
    assert not audio.exists() and not summary.exists()
    print("PASS missing PCM earlier than surviving chunk does not join across gap")

    kill_at('bad-journal', 'pcm')
    _, state, _, _, summary = files('bad-journal')
    (state / 'utterances.jsonl').write_bytes(b'invalid full line\n')
    result = run('recover', 'bad-journal', ok=False)
    assert result.stdout == '' and '発言記録の途中に読み取れない行があります' in result.stderr
    assert list(state.glob('*.pcm')) and not summary.exists()
    print("PASS malformed complete journal line keeps evidence and blocks finalization")

    result = run('normal', 'failed-speech', 7777, ok=False, env={"TEST_RECOGNIZE": "fail-zoom"})
    assert result.stdout == '' and '相手側 0〜7777 フレーム' in result.stderr
    _, state, audio, transcript, summary = files('failed-speech')
    assert audio.exists() and transcript.exists() and list(state.glob('*.pcm')) and not summary.exists()
    recover_twice('failed-speech', 7777, 2, expect_calls=1)
    print("PASS failed recognizer retains audio/text/PCM, retries incomplete stream only")

    result = run('normal', 'empty-speech', 7777, ok=False, env={"TEST_RECOGNIZE": "empty"})
    assert result.stdout == '' and '発声を文字にできませんでした' in result.stderr
    recover_twice('empty-speech', 7777, 2, expect_calls=2)
    print("PASS voiced but empty recognition remains incomplete")

    result = run('normal', 'failed-summary', 7777, ok=False, env={"TEST_SUMMARIZE": "fail"})
    _, state, audio, transcript, summary = files('failed-summary')
    assert result.stdout == '' and str(transcript.resolve()) in result.stderr and '要約は未作成' in result.stderr
    assert audio.exists() and transcript.exists() and not list(state.glob('*.pcm')) and not summary.exists()
    result = run('recover', 'failed-summary', 'moved-summaries')
    assert result.stdout == '' and 'recognize ' not in result.stderr and summary.exists()
    assert not list((cases / 'failed-summary' / 'moved-summaries').iterdir())
    recover_twice('failed-summary', 7777, 2, expect_calls=0)
    print("PASS failed summary recovery uses original summary dir and needs no PCM")

    result = run('collision', 'collision', 7777, ok=False)
    _, _, audio, transcript, summary = files('collision')
    assert result.stdout == '' and '別の要約があります' in result.stderr and audio.exists() and transcript.exists()
    assert summary.read_text() == '他の会議\n'
    result = run('recover', 'collision', ok=False)
    assert result.stdout == '' and '別の要約があります' in result.stderr and summary.read_text() == '他の会議\n'
    print("PASS never overwrites another meeting's summary even during recovery")

    result = run('keep-live', 'modified-artifact', 7777)
    _, _, audio, transcript, summary = files('modified-artifact')
    saved_text = transcript.read_bytes()
    saved_summary = summary.read_bytes()
    modified = bytearray(audio.read_bytes())
    modified[-1] ^= 1
    audio.write_bytes(modified)
    result = run('recover', 'modified-artifact', ok=False)
    assert result.stdout == '' and '音声と文字起こしを照合できず' in result.stderr
    assert audio.read_bytes() == modified
    assert transcript.read_bytes() == saved_text and summary.read_bytes() == saved_summary
    print("PASS changed finalized audio is identified and existing artifacts are preserved")

    result = run('disk', 'disk', 7777, env={"TEST_DISK": "full"})
    assert 'No space left on device' in result.stderr and len(result.stdout.splitlines()) == 2
    all_final('disk', 7777, 2)
    print("PASS injected PCM ENOSPC drops uncommitted data and retains valid recording after retry")

    with paused_probe('lock', 'lock', 'lock'):
        result = run('recover', 'lock', ok=False)
        assert 'すでに動いています' in result.stderr
    result = run('recover', 'lock', ok=False)
    assert '確定済みの録音区間がありません' in result.stderr
    print("PASS interprocess collision rejected and lock released by process death")


if __name__ == "__main__":
    main()
