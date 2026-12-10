#!/usr/bin/env python3
"""Offscreen graff-tui integration; the only graff on PATH is a scripted ACP peer."""

import argparse
import base64
import codecs
import errno
import fcntl
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
import unicodedata
import zlib


TIMEOUT = 8.0
ROWS, COLS = 28, 104
MAX_OUTPUT = 2 * 1024 * 1024
WORKSPACE = "sample workspace"
IMAGE = "sample tile.png"
PROMPT = "Catalog the tile"
SESSION = "tile-session"
STREAM_HEADING = "Tile inventory"
STREAM_ITEM = "Blue square"
STREAM_CODE = "solid pigment"
FOREIGN_TEXT = "foreign session text"
IDLE_TEXT = "stale sample text"
OUT_OF_SCOPE = (FOREIGN_TEXT, IDLE_TEXT, "Wrong session permission", "Malformed permission",
                "Overlapping permission", "Idle permission")
PERMISSION_TITLE = "Read the sample tile?"
REPEAT_TITLE = "Read the sample tile again?"
STALE_TITLE = "Read the sample tile later?"
ONCE_LABEL = "Allow this sample read"
REJECT_LABEL = "Reject this sample read"
REPEAT_LABEL = "Reject another sample read"
STALE_LABEL = "Allow a later sample read"
PICKER = "Permission request"
LAUNCHER = '''#!/bin/sh
exec "$PTY_FIXTURE_PYTHON" -I -B "$PTY_FIXTURE_SCRIPT" --fixture-server "$@"
'''
CSI = re.compile(rb"\x1b\[[0-?]*[ -/]*[@-~]")
CSI_TEXT = re.compile(r"\x1b\[([0-?]*)([ -/]*)([@-~])")
CSI_PREFIX = re.compile(r"\x1b(?:\[[0-?]*[ -/]*)?")
TTY_MODES = (
    (b"\x1b[?1049h", b"\x1b[?1049l"),  # alternate screen
    (b"\x1b[?2004h", b"\x1b[?2004l"),  # bracketed paste
    (b"\x1b[?25l", b"\x1b[?25h"),      # cursor visibility
    (b"\x1b[>1u", b"\x1b[<u"),          # Kitty keyboard mode
    (b"\x1b[?25s", b"\x1b[?25r"),      # saved cursor setting
    (b"\x1b[?2004s", b"\x1b[?2004r"),  # saved paste setting
)


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def readable(data):
    return CSI.sub(b"", data).decode("utf-8", errors="replace").replace("\r", "")


def send_json(fd, obj):
    data = json.dumps(obj, separators=(",", ":")).encode("ascii") + b"\n"
    check(os.write(fd, data) == len(data), "short JSON fixture write")


def png():
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))

    header = struct.pack(">IIBBBBB", 1, 1, 8, 6, 0, 0, 0)
    pixels = zlib.compress(b"\0\x00\x66\xcc\xff")
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", pixels) + chunk(b"IEND", b"")


class Peer:
    def __init__(self, root):
        self.root = root
        self.buffer = b""

    def receive(self, eof_ok=False):
        deadline = time.monotonic() + TIMEOUT
        while b"\n" not in self.buffer:
            left = max(0, deadline - time.monotonic())
            check(select.select([0], [], [], left)[0], "timed out waiting for an ACP message")
            data = os.read(0, 65536)
            if not data:
                check(eof_ok and not self.buffer, "ACP input closed before a complete message")
                return None
            self.buffer += data
            check(len(self.buffer) <= MAX_OUTPUT, "oversized ACP input")
        line, self.buffer = self.buffer.split(b"\n", 1)
        message = json.loads(line)
        check(isinstance(message, dict) and message.get("jsonrpc") == "2.0", "expected JSON-RPC 2.0")
        return message

    def request(self, method):
        msg = self.receive()
        check(msg.get("method") == method and type(msg.get("id")) in (int, str), f"expected {method}, got {msg!r}")
        return msg

    def result(self, request, result):
        send_json(1, {"jsonrpc": "2.0", "id": request["id"], "result": result})

    def gate(self, name):
        """No request is allowed before its corresponding terminal observation or action."""
        gate = self.root / name
        deadline = time.monotonic() + TIMEOUT
        while not gate.exists():
            check(time.monotonic() < deadline, f"timed out at {name}")
            if self.buffer or select.select([0], [], [], 0.02)[0]:
                check(gate.exists(), f"ACP input arrived before {name}")

    def update(self, session, kind, **fields):
        send_json(1, {"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": session, "update": {"sessionUpdate": kind, **fields},
        }})

    def permission(self, request_id, session, title, options):
        send_json(1, {"jsonrpc": "2.0", "id": request_id, "method": "session/request_permission", "params": {
            "sessionId": session, "toolCall": {"toolCallId": f"tile-{request_id}", "title": title},
            "options": [{"optionId": key, "name": label, "kind": kind} for key, label, kind in options],
        }})

    def expect_permission(self, request_id, option=None):
        outcome = ({"outcome": "cancelled"} if option is None else
                   {"outcome": "selected", "optionId": option})
        expected = {"jsonrpc": "2.0", "id": request_id, "result": {"outcome": outcome}}
        actual = self.receive()
        check(actual == expected, f"expected permission response {expected!r}, got {actual!r}")

    def expect_invalid_permission(self, request_id):
        msg = self.receive()
        check(msg.get("id") == request_id and "result" not in msg and msg.get("error", {}).get("code") == -32602,
              f"permission request {request_id} did not fail closed: {msg!r}")


def fixture_server(root, argv):
    (root / "peer-launched").touch()
    check(argv == ["acp", "--safe"], f"expected exact graff acp --safe argv, got {argv!r}")
    peer = Peer(root)
    initialize = peer.request("initialize")
    check(initialize["params"]["protocolVersion"] == 1, "expected ACP protocol version 1")
    caps = initialize["params"]["clientCapabilities"]
    check(not caps.get("terminal") and not any(caps.get("fs", {}).values()), "unexpected host-side tool capability")
    peer.result(initialize, {"protocolVersion": 1, "agentInfo": {"name": "tile fixture", "version": "1"},
                             "agentCapabilities": {"promptCapabilities": {"image": True}}})
    new = peer.request("session/new")
    cwd = new["params"]["cwd"]
    check(os.path.isabs(cwd) and Path(cwd) == root / WORKSPACE, f"wrong session cwd: {cwd!r}")
    check(new["params"]["mcpServers"] == [], "fixture expected no MCP servers")
    peer.result(new, {"sessionId": SESSION})
    peer.gate("draft-visible")
    prompt = peer.request("session/prompt")
    check(prompt["params"]["sessionId"] == SESSION, "prompt must use the opened session")
    blocks = prompt["params"]["prompt"]
    check([item["type"] for item in blocks] == ["text", "image"], f"expected text and PNG: {blocks!r}")
    check(blocks[0]["text"] == PROMPT, f"wrong editor contents: {blocks[0]!r}")
    check(blocks[1]["mimeType"] == "image/png" and base64.b64decode(blocks[1]["data"], validate=True) == png(),
          "attached PNG changed en route")

    peer.update("foreign-session", "agent_message_chunk", content={"type": "text", "text": FOREIGN_TEXT})
    peer.update(SESSION, "agent_message_chunk", content={"type": "text", "text": f"## {STREAM_HEADING}\n\n- **Blue"})
    peer.update(SESSION, "agent_message_chunk", content={"type": "text", "text": f" square**\n\n```text\n{STREAM_CODE}\n```\n"})
    # Do not send the prompt result until the parent has seen the streamed frame.
    peer.gate("stream-visible")
    once = ("one", ONCE_LABEL, "allow_once")
    refuse = ("no", REJECT_LABEL, "reject_once")
    peer.permission(101, "foreign-session", "Wrong session permission", [once])
    peer.expect_invalid_permission(101)
    peer.permission(102, SESSION, "Malformed permission", [("maybe", "Not a decision", "invalid_kind")])
    peer.expect_invalid_permission(102)
    peer.permission("read-tile", SESSION, PERMISSION_TITLE, [once, refuse])
    peer.permission(103, SESSION, "Overlapping permission", [once])
    peer.expect_permission(103)
    peer.gate("explicit-allow")
    peer.expect_permission("read-tile", "one")
    peer.permission(104, SESSION, REPEAT_TITLE, [once, ("no", REPEAT_LABEL, "reject_once")])
    peer.gate("explicit-reject")
    peer.expect_permission(104, "no")
    peer.permission(105, SESSION, STALE_TITLE, [("one", STALE_LABEL, "allow_once"), refuse])
    peer.gate("pending-at-turn-end")
    peer.result(prompt, {"stopReason": "end_turn"})
    peer.expect_permission(105)
    peer.update(SESSION, "agent_message_chunk", content={"type": "text", "text": IDLE_TEXT})
    peer.permission(106, SESSION, "Idle permission", [once])
    peer.expect_invalid_permission(106)
    (root / "peer-complete").touch()
    check(peer.receive(eof_ok=True) is None, "unexpected request after the turn ended")


def run_peer():
    root = Path(os.environ["PTY_FIXTURE_ROOT"])

    def expired(*_):
        raise TimeoutError("ACP fixture exceeded its wall-clock limit")

    # graff runs in a separate group. It has no descendants and cannot outlive
    # closed stdio indefinitely, even if the TUI fails before stopping it.
    signal.signal(signal.SIGALRM, expired)
    signal.setitimer(signal.ITIMER_REAL, TIMEOUT * 8)
    try:
        fixture_server(root, sys.argv[2:])
    except Exception as exc:
        error_file = root / "peer-error.tmp"
        error_file.write_text(f"{type(exc).__name__}: {exc}\n", encoding="utf-8")
        error_file.replace(root / "peer-error")
        return 1
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
    return 0


def supervise(status, launch, slave, original, command, root, env):
    """Own the controlling tty through the post-exit termios observation."""
    try:
        os.setsid()
        fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
        os.tcsetpgrp(slave, os.getpgrp())
        send_json(status, {"ready": True})
        if os.read(launch, 1) != b"!":
            os._exit(1)
        os.close(launch)
        child = os.fork()
        if child == 0:
            try:
                os.close(status)
                for fd in (0, 1, 2):
                    os.dup2(slave, fd)
                os.close(slave)
                os.chdir(root)
                os.execve(command[0], command, env)
            except Exception as exc:
                os.write(2, f"could not exec fixture binary: {exc}\n".encode())
                os._exit(126)
        _, exited = os.waitpid(child, 0)
        # Darwin marks input for reprocessing (PENDIN) on raw-to-canonical
        # transition. FIONREAD lets the tty finish that before we compare all
        # flags and control characters. ENOTTY at either ioctl fails the test.
        fcntl.ioctl(slave, termios.FIONREAD, struct.pack("i", 0))
        send_json(status, {"exit": exited, "restored": termios.tcgetattr(slave) == original})
    except Exception as exc:
        send_json(status, {"error": f"{type(exc).__name__}: {exc}"})
    # Keep the foreground process group and tty alive while the reader drains.
    while True:
        signal.pause()


class Screen:
    """Replay the frame renderer's full and incremental writes on a fixed grid."""

    def __init__(self):
        self.decode = codecs.getincrementaldecoder("utf-8")()
        self.pending = ""
        self.clear()

    def clear(self):
        self.cells = [[" "] * COLS for _ in range(ROWS)]
        self.x = self.y = 0

    def text(self):
        return "\n".join("".join(row).rstrip() for row in self.cells)

    def linefeed(self):
        if self.y == ROWS - 1:
            self.cells.pop(0)
            self.cells.append([" "] * COLS)
        else:
            self.y += 1

    def feed(self, data):
        text = self.pending + self.decode.decode(data)
        i = 0
        while i < len(text):
            ch = text[i]
            if ch == "\x1b":
                match = CSI_TEXT.match(text, i)
                if match is None:
                    check(CSI_PREFIX.fullmatch(text[i:]), f"unsupported terminal sequence: {text[i:i + 24]!r}")
                    break  # The next read can contain the remainder of the CSI.
                args, intermediate, op = match.groups()
                if op == "H" and not intermediate:
                    row, col = (args or "1;1").split(";")
                    self.y, self.x = int(row) - 1, int(col) - 1
                    check(0 <= self.y < ROWS and 0 <= self.x < COLS, "cursor outside fixture grid")
                elif (args, op) == ("2", "J"):
                    self.clear()
                elif op not in ("m", "h", "l", "r", "s", "u"):
                    raise AssertionError(f"unsupported terminal sequence: {match[0]!r}")
                i = match.end()
                continue
            if ch == "\r":
                self.x = 0
            elif ch == "\n":
                self.linefeed()
            elif unicodedata.combining(ch):
                if self.x:
                    self.cells[self.y][self.x - 1] += ch
            elif ch >= " " and ch != "\x7f":
                if self.x == COLS:
                    self.linefeed()
                    self.x = 0
                width = 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
                check(self.x + width <= COLS, "wide glyph outside fixture grid")
                self.cells[self.y][self.x:self.x + width] = [ch] + [""] * (width - 1)
                self.x += width
            i += 1
        self.pending = text[i:]


class Terminal:
    def __init__(self, command, root, env):
        self.command, self.root, self.env = command, root, env
        self.ready = self.group = False
        self.status = None
        self.output = bytearray()
        self.reports = b""
        self.grid = Screen()

    def __enter__(self):
        master, slave = os.openpty()
        status_r, status_w = os.pipe()
        launch_r, launch_w = os.pipe()
        self.master, self.status_r = master, status_r
        try:
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLS, 0, 0))
            original = termios.tcgetattr(slave)
            self.pid = os.fork()
        except BaseException:
            for fd in (master, slave, status_r, status_w, launch_r, launch_w):
                os.close(fd)
            raise
        if self.pid == 0:
            for fd in (master, status_r, launch_w):
                os.close(fd)
            supervise(status_w, launch_r, slave, original, self.command, self.root, self.env)
            os._exit(1)
        for fd in (slave, status_w, launch_r):
            os.close(fd)
        try:
            self.until("controlling tty", lambda: self.ready)
            self.group = True
            os.write(launch_w, b"!")
            return self
        except BaseException:
            self.__exit__(None, None, None)
            raise
        finally:
            os.close(launch_w)

    def __exit__(self, *_):
        # The start gate prevents descendants before we know the private PGID.
        try:
            if self.group:
                os.killpg(self.pid, signal.SIGKILL)
            else:
                os.kill(self.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        finally:
            os.close(self.master)
            os.close(self.status_r)
            os.waitpid(self.pid, 0)

    def screen(self):
        return self.grid.text()

    def diagnostic(self):
        return f"last output={readable(bytes(self.output[-5000:])).strip()!r}"

    def peer_ok(self):
        failure = self.root / "peer-error"
        if failure.exists():
            raise AssertionError(failure.read_text(encoding="utf-8").strip())

    def pump(self, delay):
        fds = select.select([self.master, self.status_r], [], [], max(0, delay))[0]
        for fd in fds:
            try:
                data = os.read(fd, 65536)
            except OSError as exc:
                if exc.errno == errno.EIO and fd == self.master:
                    raise AssertionError("PTY hung up before the supervisor released it") from exc
                raise
            check(data, "fixture supervisor or PTY closed unexpectedly")
            if fd == self.master:
                self.output.extend(data)
                check(len(self.output) <= MAX_OUTPUT, "excessive terminal output")
                self.grid.feed(data)
                screen = self.screen()
                check(not any(text in screen for text in OUT_OF_SCOPE), "out-of-scope content was shown")
            else:
                self.reports += data
                while b"\n" in self.reports:
                    line, self.reports = self.reports.split(b"\n", 1)
                    report = json.loads(line)
                    check("error" not in report, f"terminal supervisor: {report.get('error')}")
                    if "ready" in report:
                        self.ready = True
                    else:
                        self.status = report
        return bool(fds)

    def until(self, description, condition, *, exiting=False):
        deadline = time.monotonic() + TIMEOUT
        while True:
            self.peer_ok()
            if condition():
                return
            check(exiting or self.status is None, f"app exited before {description}: {self.status}; {self.diagnostic()}")
            remaining = deadline - time.monotonic()
            check(remaining > 0, f"timed out waiting for {description}; {self.diagnostic()}")
            self.pump(min(0.1, remaining))

    def frame(self, *items):
        def matches():
            screen = self.screen()
            return all(item in screen for item in items)

        self.until(f"frame with {items!r}", matches)

    def key(self, data):
        if isinstance(data, str):
            data = data.encode("utf-8")
        _, writable, _ = select.select([], [self.master], [], TIMEOUT)
        check(writable and os.write(self.master, data) == len(data), "short PTY input write")

    def mark(self, name):
        (self.root / name).touch()

    def quiet(self):
        # Finish draining the frame that satisfied the preceding assertion.
        deadline = time.monotonic() + TIMEOUT
        while self.pump(0.05):
            check(time.monotonic() < deadline, "terminal never stopped drawing")
        previous = len(self.output)
        deadline = time.monotonic() + 0.40
        while time.monotonic() < deadline:
            self.pump(min(0.05, deadline - time.monotonic()))
            self.peer_ok()
            check(self.status is None and len(self.output) == previous, "unexpected output or exit while idle")

    def restored(self):
        def finished():
            if self.status is None:
                return False
            check(self.status == {"exit": 0, "restored": True}, f"terminal not restored after a clean exit: {self.status}")
            return all(reset in self.output for _, reset in TTY_MODES)

        self.until("normal exit and terminal mode reset", finished, exiting=True)
        for enabled, disabled in TTY_MODES:
            check(0 <= self.output.rfind(enabled) < self.output.rfind(disabled), f"unbalanced tty mode {enabled!r}")


def run_capture(binary, args, root, env):
    with subprocess.Popen([binary, *args], cwd=root, env=env, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True) as child:
        try:
            out, err = child.communicate(timeout=TIMEOUT)
        except BaseException:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            raise
        check(child.returncode == 0, f"{args!r} failed: {err[:2000]!r}")
        check(not err, f"{args!r} wrote to stderr: {err[:2000]!r}")
        return out


def run_live(binary, root, env):
    with Terminal([binary, "--cwd", WORKSPACE], root, env) as tty:
        tty.frame("Graff", "Ready", "Ctrl+P commands")
        tty.quiet()
        tty.key(b"\x10")  # Ctrl+P opens the command picker.
        tty.frame("Commands & shortcuts", "/attach PATH")
        tty.key(b"\x10")
        tty.key(f"/attach {IMAGE}\r")
        tty.frame(IMAGE, "Optional caption")
        tty.key(b"\x1b[15~")  # F5 opens the local PNG preview.
        tty.frame("Staged PNG", "1×1", "Not sent", "▀")
        tty.key(b"\x1b")
        tty.until("preview closed", lambda: "Not sent" not in tty.screen())
        tty.key(PROMPT + "z\x7f")  # Type and edit a real draft before submitting it.
        tty.until("edited draft", lambda: PROMPT in tty.screen() and PROMPT + "z" not in tty.screen())
        tty.mark("draft-visible")
        tty.key(b"\r")
        tty.frame("Responding", STREAM_HEADING, "• " + STREAM_ITEM, "CODE  text", STREAM_CODE)
        frame = tty.screen()
        check(not any(raw in frame for raw in ("## " + STREAM_HEADING, "**", "```")), "Markdown leaked into rendered text")
        tty.mark("stream-visible")
        tty.frame(PICKER, ONCE_LABEL, REJECT_LABEL)
        tty.key(b"\x1b[200~1\r\x1b[201~\r")  # Pasted keys and bare Enter must not approve.
        tty.frame("Choose an option first", ONCE_LABEL)
        tty.key(b"1")  # A digit chooses a row, but must not answer the ACP request.
        tty.frame("Enter confirm", ONCE_LABEL)
        tty.quiet()
        tty.mark("explicit-allow")
        tty.key(b"\r")
        tty.frame(PICKER, REPEAT_LABEL)
        tty.key(b"2")
        tty.mark("explicit-reject")
        tty.key(b"\r")
        tty.frame(PICKER, STALE_LABEL)
        tty.mark("pending-at-turn-end")
        tty.until("the finished ACP turn", lambda: (root / "peer-complete").exists())
        tty.until("idle frame with the permission picker cleared",
                  lambda: all(text in tty.screen() for text in (STREAM_ITEM, "Turn complete"))
                  and STALE_LABEL not in tty.screen() and PICKER not in tty.screen()
                  and "Responding" not in tty.screen())
        tty.quiet()
        tty.key(b"\x04")  # Ctrl+D on an empty composer.
        tty.restored()


def setup(root):
    bin_dir, home, tmp, workspace = (root / name for name in ("bin", "home", "tmp", WORKSPACE))
    for directory in (bin_dir, home, tmp, workspace):
        directory.mkdir()
    (workspace / IMAGE).write_bytes(png())
    server = root / "peer.py"
    shutil.copyfile(Path(__file__).resolve(), server)
    launcher = bin_dir / "graff"
    launcher.write_text(LAUNCHER, encoding="utf-8")
    launcher.chmod(0o700)
    return {
        "HOME": str(home), "PATH": str(bin_dir), "TMPDIR": str(tmp), "TERM": "xterm-256color", "LC_ALL": "C",
        **{f"XDG_{kind}_HOME": str(home / kind.lower()) for kind in ("CONFIG", "DATA", "CACHE", "STATE")},
        "PTY_FIXTURE_PYTHON": sys.executable, "PTY_FIXTURE_SCRIPT": str(server), "PTY_FIXTURE_ROOT": str(root),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    binary = str(parser.parse_args().binary.resolve(strict=True))
    with tempfile.TemporaryDirectory(prefix="graff-tui-test-") as temp:
        root = Path(temp).resolve()
        env = setup(root)
        check(run_capture(binary, ["--version"], root, env) == b"graff-tui 0.1.0-rebuild.1\n", "wrong CLI version")
        ansi = run_capture(binary, ["--demo"], root, env)
        plain = run_capture(binary, ["--demo", "--plain"], root, env)
        check(CSI.search(ansi) and b"\x1b" not in plain, "demo styling must be optional")
        check(readable(ansi) == plain.decode("utf-8"), "ANSI and plain demos must show the same frame")
        check(all(text in plain for text in (b"Ctrl+P commands", b"Workspace brief", b"ready to review",
                                              b"status: ready", b"What should we look at next?")),
              "plain demo lacks the sample workspace")
        check(not (root / "peer-launched").exists(), "version or demo launched graff")
        run_live(binary, root, env)
    print("graff-tui: CLI, demo and ACP PTY fixture passed")
    return 0


if __name__ == "__main__":
    sys.exit(run_peer() if sys.argv[1:2] == ["--fixture-server"] else main())
