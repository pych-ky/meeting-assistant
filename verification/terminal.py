"""Exercise the meeting command with a terminal and two silent fixed audio tracks."""

import argparse
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import selectors
import signal
import subprocess
import sys
import tempfile
import termios
import time
import wave


# XNU sets FWASWRITTEN on the shared open file description after any successful write.
DARWIN_FWASWRITTEN = 0x00010000


def supervise(status, release, command):
    # Keep the terminal session alive while the parent checks the final termios settings.
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    child = subprocess.Popen(command)
    os.close(1)
    os.close(2)
    os.write(status, f"{child.pid}\n".encode())
    os.write(status, f"{child.wait()}\n".encode())
    os.read(release, 1)


class Session:
    # Prepare a pseudo-terminal and a controlled meeting process.
    def __init__(self, command, config, fixture, log, extra_env=None, terminal_output=False):
        self.terminal_output = terminal_output
        self.master, self.slave = pty.openpty()
        self.original = termios.tcgetattr(self.slave)
        self.original_file_flags = fcntl.fcntl(self.slave, fcntl.F_GETFL)
        self.streams = {"stdout": bytearray(), "stderr": bytearray()}
        self.log = log

        # Connect the child to its controlling terminal.
        def attach_terminal():
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)

        environment = {
            **{name: value for name, value in os.environ.items() if not name.startswith("MEETING_TEST_")},
            **(extra_env or {}),
            "MEETING_TEST_INPUT": str(fixture),
            "MEETING_TEST_CACHE": str(log.parent / "cache"),
        }
        status_read, status_write = os.pipe()
        release_read, self.release = os.pipe()
        self.supervisor = subprocess.Popen(
            [sys.executable, str(Path(__file__).absolute()), "--supervise", str(status_write), str(release_read),
             "./" + command.name, "--config", str(config)],
            cwd=command.parent,
            stdin=self.slave,
            stdout=subprocess.PIPE,
            stderr=self.slave if terminal_output else subprocess.PIPE,
            preexec_fn=attach_terminal,
            env=environment,
            pass_fds=(status_write, release_read),
        )
        os.close(status_write)
        os.close(release_read)
        self.status = os.fdopen(status_read, "rb", buffering=0)
        self.child = self.read_status(5)
        self.returncode = None
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.supervisor.stdout, selectors.EVENT_READ, "stdout")
        self.selector.register(self.master if terminal_output else self.supervisor.stderr, selectors.EVENT_READ, "stderr")

    # Expose the running terminal to a verification case.
    def __enter__(self):
        return self

    # Close the session and release its descriptors.
    def __exit__(self, *_):
        if self.returncode is None:
            if not select.select([self.status], [], [], 0)[0]:
                try:
                    os.kill(self.child, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            self.returncode = self.read_status(5)
        while self.selector.get_map():
            self.read(1)
        for name, output in self.streams.items():
            self.log.with_suffix("." + name).write_bytes(output)
        self.selector.close()
        self.supervisor.stdout.close()
        if self.supervisor.stderr is not None:
            self.supervisor.stderr.close()
        os.close(self.release)
        self.status.close()
        self.supervisor.wait(timeout=5)
        os.close(self.master)
        os.close(self.slave)

    # Collect available terminal output within a timeout.
    def read(self, timeout):
        if self.terminal_output and self.returncode is not None and self.master in self.selector.get_map():
            # The parent retains the slave to check termios after the program exits.
            if not select.select([self.master], [], [], 0)[0]:
                self.selector.unregister(self.master)
        if not self.selector.get_map():
            return
        for key, _ in self.selector.select(timeout):
            chunk = os.read(key.fd, 65_536)
            if chunk:
                self.streams[key.data].extend(chunk)
            else:
                self.selector.unregister(key.fileobj)

    # Wait for the expected number of display updates.
    def wait_for(self, message, count=1, timeout=80):
        deadline = time.monotonic() + timeout
        expected = message.encode()
        while self.streams["stderr"].count(expected) < count:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not self.selector.get_map():
                raise AssertionError(self.streams["stderr"].decode(errors="replace"))
            self.read(min(remaining, 0.25))

    # Send simulated keystrokes.
    def keys(self, data):
        os.write(self.master, data)

    # Read the supervised process status.
    def read_status(self, timeout):
        assert select.select([self.status], [], [], timeout)[0], "Child status timed out"
        return int(self.status.readline())

    # Interrupt the running session.
    def interrupt(self):
        self.keys(b"\x03")
        self.exit(130)
        self.assert_restored()

    # Check the terminal attributes after exit.
    def assert_restored(self):
        actual = termios.tcgetattr(self.slave)
        # Darwin sets PENDIN when ICANON is reinstated with TCSANOW.
        actual[3] &= ~termios.PENDIN
        assert actual == self.original, (self.original, actual)
        self.assert_file_flags()

    # Check the file flags retained by the parent.
    def assert_file_flags(self):
        actual = fcntl.fcntl(self.slave, fcntl.F_GETFL)
        mask = ~DARWIN_FWASWRITTEN if self.terminal_output else -1
        assert actual & mask == self.original_file_flags & mask, (actual, self.original_file_flags)

    # Wait for the expected process exit code.
    def exit(self, code):
        self.returncode = self.read_status(10)
        assert self.returncode == code
        while self.selector.get_map():
            self.read(1)

    # Collect paths printed by the meeting command.
    def stdout_paths(self):
        return [Path(line) for line in self.streams["stdout"].decode().splitlines()]


# Prepare isolated settings for one terminal scenario.
def case_settings(evidence, name):
    directory = evidence / name
    directory.mkdir()
    config = directory / "config.json"
    config.write_text(json.dumps({
        "recordsDir": str(directory / "records"),
        "summariesDir": str(directory / "summaries"),
    }))
    return config


# Find the saved recording from the reported paths.
def saved_meeting(paths):
    transcript, summary = paths
    assert transcript.is_absolute() and summary.is_absolute()
    assert transcript.name == "transcript.md"
    assert transcript.parent.name == summary.stem
    assert transcript.read_text().startswith("[元の音声](audio.m4a)\n")
    assert "発言なし" in summary.read_text()
    assert (transcript.parent / "audio.m4a").stat().st_size > 0
    assert not list((transcript.parent / ".state").glob("*.pcm"))
    return transcript.parent


# Exercise the controls while the session is waiting.
def run_waiting_terminal(command, evidence):
    for name, terminal_output in (("shared-tty", True), ("piped-stderr", False)):
        config = case_settings(evidence, name)
        with Session(command, config, evidence, evidence / (name + ".log"),
                     terminal_output=terminal_output) as session:
            session.wait_for("待機中")
            active = termios.tcgetattr(session.slave)[3]
            assert active & termios.ISIG and not active & (termios.ECHO | termios.ICANON)
            session.assert_file_flags()
            session.interrupt()
            assert not session.stdout_paths()
    print("PASS idle and Ctrl+C preserve file status flags with shared terminal and redirected stderr")


# Verify terminal controls, meeting output, and recovery after interruption.
def run(command, evidence):
    run_waiting_terminal(command, evidence)
    fixture = evidence / "input"
    fixture.mkdir()
    for name in ("mic.wav", "zoom.wav"):
        with wave.open(str(fixture / name), "wb") as audio:
            audio.setparams((1, 2, 48000, 0, "NONE", "not compressed"))
            audio.writeframes(bytes(2 * 48000 * 7))

    config = case_settings(evidence, "keys")
    with Session(command, config, fixture, evidence / "keys.log") as session:
        session.wait_for("待機中")
        active = termios.tcgetattr(session.slave)[3]
        assert active & termios.ISIG and not active & (termios.ECHO | termios.ICANON)
        session.keys(b"\r")
        session.read(0.1)
        assert b"audio.m4a" not in session.streams["stdout"]
        session.keys(b" \r \r ")
        session.wait_for("録音中　")
        time.sleep(0.35)
        session.keys(b" ")
        session.wait_for("一時停止中　")
        time.sleep(0.25)
        session.keys(b" ")
        session.wait_for("録音中　", 2)
        time.sleep(0.35)
        session.keys(b"\r \r \r " * 32)
        session.wait_for("待機中", 2)
        first = saved_meeting(session.stdout_paths())
        manifest = json.loads((first / ".state" / "manifest.json").read_text())
        for source in ("mic", "zoom"):
            progress = sorted((p for p in manifest["recognition"] if p["source"] == source), key=lambda p: p["segment"])
            assert [p["segment"] for p in progress] == [1, 2]
            assert 0 < progress[0]["throughFrame"] < progress[1]["throughFrame"]

        session.keys(b" ")
        session.wait_for("録音中　", 3)
        time.sleep(0.35)
        session.keys(b"\r \r " * 32)
        session.wait_for("待機中", 3)
        session.interrupt()
        paths = session.stdout_paths()
        assert len(paths) == 4
        second = saved_meeting(paths[2:])
        assert first != second
        assert set(first.parent.glob("20*")) == {first, second}
        assert session.streams["stderr"].count("録音中　".encode()) == 3
    print("PASS Space/Enter, pause/resume, key bursts, two distinct meetings, stdout, Ctrl+C and termios restore")

    config = case_settings(evidence, "ctrl-c")
    with Session(command, config, fixture, evidence / "ctrl-c.log") as session:
        session.wait_for("待機中")
        session.keys(b" ")
        session.wait_for("録音中　")
        session.interrupt()
        assert not session.stdout_paths()
        assert not list((config.parent / "summaries").iterdir())
    print("PASS Ctrl+C during recording exits with 130 and skips publication")

    config = case_settings(evidence, "crash")
    with Session(command, config, fixture, evidence / "interrupted.log") as session:
        session.wait_for("待機中")
        with Session(command, config, fixture, evidence / "locked.log") as conflict:
            conflict.wait_for("すでに動いています")
            conflict.exit(2)
            assert not conflict.stdout_paths()
            conflict.assert_restored()
        session.keys(b" ")
        session.wait_for("録音中　")
        deadline = time.monotonic() + 8
        while not list(config.parent.glob("records/20*/.state/[0-9]*.pcm")):
            assert time.monotonic() < deadline
            time.sleep(0.025)
        os.kill(session.child, signal.SIGKILL)
        session.exit(-signal.SIGKILL)
        assert not session.stdout_paths()
        record, = (config.parent / "records").glob("20*")

    with Session(command, config, fixture, evidence / "recovery.log") as session:
        session.wait_for("待機中")
        session.wait_for("復旧しました")
        assert not session.stdout_paths()
        summary = config.parent / "summaries" / (record.name + ".md")
        assert saved_meeting([record / "transcript.md", summary]) == record
        recovered = json.loads((record / ".state" / "manifest.json").read_text())
        assert recovered["committedThrough"] == 240_000
        session.keys(b" ")
        session.wait_for("録音中　")
        time.sleep(0.3)
        session.keys(b"\r")
        session.wait_for("待機中", 2)
        session.interrupt()
        assert saved_meeting(session.stdout_paths()) != record

    with Session(command, config, fixture, evidence / "restart.log") as session:
        session.wait_for("待機中")
        session.read(0.4)
        session.interrupt()
        assert "復旧しました".encode() not in session.streams["stderr"]
        assert not session.stdout_paths()
    print("PASS second process lock, real SIGKILL, same-ID recovery, next meeting, no repeated publication")


# Exercise a session with one speech analyzer.
def run_one_analyzer(command, evidence):
    fixture = evidence / "spoken"
    subprocess.run(
        [sys.executable, str(Path(__file__).with_name("fixtures.py")), str(fixture), "--short"],
        check=True,
    )
    config = case_settings(evidence, "one-analyzer")
    clock = evidence / "fixed-clock"
    expected = json.loads((fixture / "expected.json").read_text())
    controls = {"MEETING_TEST_ONE_ANALYZER": "1", "MEETING_TEST_CLOCK": str(clock)}
    with Session(command, config, fixture, evidence / "one-analyzer.log", extra_env=controls) as session:
        session.wait_for("待機中")
        session.keys(b" ")
        session.wait_for("試験で2本目の認識器を休止")
        session.wait_for("録音中　")
        playback_start = int(clock.read_text()) / 1_000_000_000
        end = playback_start + expected[-1]["end_ms"] / 1000
        while time.monotonic() < end + 0.2:
            session.read(0.05)
        session.keys(b"\r")
        session.wait_for("待機中", 2)
        session.interrupt()
        record, = (config.parent / "records").glob("20*")
        paths = session.stdout_paths()
        if paths:
            transcript, summary = paths
            assert transcript == record / "transcript.md" and summary.stem == record.name and summary.is_file()
        else:
            assert "要約は未作成".encode() in session.streams["stderr"]
            print("Summary failed and no success paths were printed. See one-analyzer.stderr.")
        assert (record / "audio.m4a").stat().st_size > 0
        assert (record / "transcript.md").is_file()
        state = record / ".state"
        utterances = [json.loads(line) for line in (state / "utterances.jsonl").read_text().splitlines()]
        assert "よろしく" in [item["text"] for item in utterances if item["source"] == "mic"][-1]
        assert "窓口" in [item["text"] for item in utterances if item["source"] == "zoom"][-1]
        assert not list(state.glob("*.pcm"))
    print("PASS second analyzer unavailable during recording and both final utterances saved")


if __name__ == "__main__":
    if sys.argv[1:2] == ["--supervise"]:
        supervise(int(sys.argv[2]), int(sys.argv[3]), sys.argv[4:])
        raise SystemExit
    parser = argparse.ArgumentParser()
    parser.add_argument("meeting", type=Path, help="The ./meeting wrapper from the MEETING_TESTING build")
    parser.add_argument("--evidence", type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--one-analyzer", action="store_true")
    mode.add_argument("--waiting-only", action="store_true")
    arguments = parser.parse_args()
    evidence = arguments.evidence or Path(tempfile.mkdtemp(prefix="meeting-terminal-"))
    evidence = evidence.resolve()
    evidence.mkdir(parents=True, exist_ok=True)
    command = arguments.meeting.absolute()
    assert command.name == "meeting" and command.is_file(), command
    print(f"EVIDENCE {evidence}", flush=True)
    if arguments.waiting_only:
        run_waiting_terminal(command, evidence)
    else:
        (run_one_analyzer if arguments.one_analyzer else run)(command, evidence)
