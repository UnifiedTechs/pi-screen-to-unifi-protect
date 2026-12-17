#!/usr/bin/env python3
"""Configure and launch a full-screen Chrome or Chromium kiosk on Raspberry Pi OS."""

import argparse
import json
import os
import select
import shutil
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path
from urllib.parse import urlsplit


def xdg_path(variable, default):
    return Path(os.environ.get(variable) or Path.home() / default)


CONFIG_DIR = xdg_path("XDG_CONFIG_HOME", ".config")
KIOSK_DIR = CONFIG_DIR / "pi-screen-kiosk"
SETTINGS = KIOSK_DIR / "settings.json"
PROFILE = KIOSK_DIR / "browser-profile"
AUTOSTART = CONFIG_DIR / "autostart" / "pi-screen-kiosk.desktop"
INSTALLED_SCRIPT = xdg_path("XDG_DATA_HOME", ".local/share") / "pi-screen-kiosk" / "setup-pi-screen-kiosk.py"
BROWSERS = ("google-chrome", "google-chrome-stable", "chromium", "chromium-browser")


def browser_path():
    for name in BROWSERS:
        if path := shutil.which(name):
            return path
    raise ValueError("Install Chromium with sudo apt install chromium, then run this script again.")


def web_url(value):
    try:
        parts = urlsplit(value)
        if (
            parts.scheme in ("http", "https")
            and parts.hostname
            and parts.username is None
            and parts.password is None
            and not any(character.isspace() or ord(character) < 32 for character in value)
        ):
            return value
    except ValueError:
        pass
    raise ValueError("Enter a full http:// or https:// URL without spaces or embedded credentials.")


def ask_yes(prompt, default):
    choices = "[Y/n]" if default else "[y/N]"
    while True:
        reply = input(f"{prompt} {choices} ").strip().lower()
        if not reply:
            return default
        if reply in ("y", "yes", "n", "no"):
            return reply.startswith("y")
        print("Enter y or n.")


def configure():
    browser_path()
    urls = []
    prompt = "First webpage URL: "
    while True:
        value = input(prompt).strip()
        if not value and urls:
            break
        try:
            urls.append(web_url(value))
        except ValueError as error:
            print(error)
            continue
        prompt = "Next webpage URL (Enter to finish): "

    interval = None
    if len(urls) > 1:
        while True:
            duration = input("Seconds per page [60]: ").strip() or "60"
            if duration.isascii() and duration.isdecimal() and 1 <= int(duration) <= 86400:
                interval = int(duration)
                break
            print("Enter a whole number from 1 to 86400.")

    print("Skipping the keyring uses Chromium’s basic password store for this kiosk profile.")
    print("Choose that only if you can avoid saving website passwords in the kiosk browser.")
    skip_keyring = ask_yes("Skip the keyring for this kiosk profile?", False)
    autostart = ask_yes("Start the kiosk automatically when this user logs in?", True)
    launch = ask_yes("Open the kiosk now?", True)
    return {"urls": urls, "interval": interval, "skip_keyring": skip_keyring}, autostart, launch


def write_private(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as handle:
        temporary = Path(handle.name)
        try:
            handle.write(content)
            handle.close()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def desktop_argument(argument):
    """Escape an argument in a freedesktop Desktop Entry Exec field."""
    escaped = "".join("\\" + char if char in '"`$\\' else char for char in str(argument))
    return '"' + escaped.replace("\\", "\\\\").replace("%", "%%") + '"'


def save_setup(settings, autostart):
    source = Path(__file__).resolve()
    if source != INSTALLED_SCRIPT:
        write_private(INSTALLED_SCRIPT, source.read_bytes())
    if autostart:
        command = " ".join(
            (desktop_argument(sys.executable), desktop_argument(INSTALLED_SCRIPT), "--launch")
        )
        entry = (
            "[Desktop Entry]\n"
            "Type=Application\n"
            "Name=Pi screen kiosk\n"
            f"Exec={command}\n"
            "Terminal=false\n"
        )
        write_private(AUTOSTART, entry.encode())
    else:
        AUTOSTART.unlink(missing_ok=True)
    write_private(SETTINGS, (json.dumps(settings, indent=2) + "\n").encode())
    print(f"Saved kiosk settings to {SETTINGS}.")


@contextmanager
def kiosk_lock():
    import fcntl

    KIOSK_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
    with (KIOSK_DIR / "kiosk.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise ValueError("The kiosk is already running. Close it with Alt+F4 and try again.") from error
        yield


class BrowserPipe:
    """Send navigation and tab commands through Chromium's private DevTools pipe."""

    def __init__(self, reader, writer):
        self.reader = reader
        self.writer = writer
        self.sequence = 0
        self.buffer = bytearray()

    def call(self, method, **params):
        self.sequence += 1
        message = {"id": self.sequence, "method": method, "params": params}
        self.writer.write(json.dumps(message).encode() + b"\0")
        self.writer.flush()
        deadline = time.monotonic() + 20
        while True:
            end = self.buffer.find(b"\0")
            if end >= 0:
                reply = json.loads(self.buffer[:end])
                del self.buffer[:end + 1]
                if reply.get("id") != self.sequence:
                    continue
                if "error" in reply:
                    raise ValueError(f"Chromium could not complete {method}.")
                return reply["result"]
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([self.reader], [], [], remaining)[0]:
                raise ValueError(f"Chromium timed out during {method}.")
            chunk = os.read(self.reader.fileno(), 65536)
            if not chunk:
                raise EOFError("Chromium closed its control pipe.")
            self.buffer.extend(chunk)


@contextmanager
def browser_pipe(command):
    import fcntl

    command_read, command_write = os.pipe()
    response_read, response_write = os.pipe()
    with os.fdopen(command_read, "rb") as commands, os.fdopen(response_write, "wb") as responses:
        with os.fdopen(command_write, "wb") as writer, os.fdopen(response_read, "rb") as reader:
            # Duplicate the child ends above FD 4 before mapping Chrome's fixed FDs.
            child_in = fcntl.fcntl(commands, fcntl.F_DUPFD_CLOEXEC, 10)
            try:
                child_out = fcntl.fcntl(responses, fcntl.F_DUPFD_CLOEXEC, 10)
                try:
                    process = subprocess.Popen(
                        [
                            "/bin/bash", "-c",
                            'read_fd=$1; write_fd=$2; exec 3<&"$read_fd" 4>&"$write_fd"; '
                            'exec {read_fd}<&- {write_fd}>&-; shift 2; exec "$@"',
                            "chrome-pipe", str(child_in), str(child_out), *command,
                        ],
                        pass_fds=(child_in, child_out),
                    )
                finally:
                    os.close(child_out)
            finally:
                os.close(child_in)
            commands.close()
            responses.close()
            try:
                yield process, BrowserPipe(reader, writer)
            finally:
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()


def rotate_tabs(process, pipe, urls, interval):
    deadline = time.monotonic() + 10
    while True:
        targets = pipe.call("Target.getTargets")["targetInfos"]
        first_page = next((target for target in targets if target["type"] == "page"), None)
        if first_page is not None:
            break
        if time.monotonic() >= deadline:
            raise ValueError("Chromium opened without a kiosk tab.")
        time.sleep(0.25)
    tabs = [first_page["targetId"]]
    for url in urls[1:]:
        tabs.append(pipe.call("Target.createTarget", url=url, background=True)["targetId"])
    current = 0
    while True:
        pipe.call("Target.activateTarget", targetId=tabs[current])
        try:
            return process.wait(timeout=interval)
        except subprocess.TimeoutExpired:
            current = (current + 1) % len(tabs)


def launch_kiosk(settings):
    urls = [web_url(value) for value in settings["urls"]]
    if not urls:
        raise ValueError("Configure at least one webpage.")
    PROFILE.mkdir(parents=True, exist_ok=True, mode=0o700)
    command = [
        browser_path(), f"--user-data-dir={PROFILE}", "--kiosk",
        "--no-first-run", "--no-default-browser-check",
    ]
    if os.environ.get("WAYLAND_DISPLAY"):
        command.append("--ozone-platform=wayland")
    if settings["skip_keyring"]:
        command.append("--password-store=basic")
    if len(urls) == 1:
        return subprocess.call([*command, urls[0]])

    interval = settings["interval"]
    if type(interval) is not int or not 1 <= interval <= 86400:
        raise ValueError("Set a rotation interval between 1 and 86400 seconds.")
    with browser_pipe([*command, "--remote-debugging-pipe", urls[0]]) as (process, pipe):
        try:
            return rotate_tabs(process, pipe, urls, interval)
        except (BrokenPipeError, EOFError):
            return process.wait(timeout=5)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--launch", action="store_true", help="open the kiosk with the saved settings")
    args = parser.parse_args()

    if sys.platform != "linux" or os.geteuid() == 0:
        parser.exit(1, "Run as the regular desktop user on Raspberry Pi OS.\n")
    if not (os.environ.get("WAYLAND_DISPLAY") or os.environ.get("DISPLAY")):
        parser.exit(1, "Open a terminal in the Pi’s graphical desktop session.\n")
    os.umask(0o077)
    try:
        with kiosk_lock():
            if args.launch:
                if not SETTINGS.is_file():
                    raise ValueError("Run the setup script without --launch to configure the kiosk.")
                return launch_kiosk(json.loads(SETTINGS.read_text()))
            settings, autostart, launch = configure()
            save_setup(settings, autostart)
            return launch_kiosk(settings) if launch else 0
    except KeyboardInterrupt:
        return 130
    except (OSError, ValueError, EOFError, KeyError, subprocess.TimeoutExpired) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    raise SystemExit(main())
