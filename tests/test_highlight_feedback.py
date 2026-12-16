"""Runs the real scripts in a temporary HOME. Commands that would change the Mac itself (launchd, preferences, privacy
settings, notifications, the clipboard) are replaced with stand-ins that log their arguments."""

import json
import os
import plistlib
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
PBS = "/System/Library/CoreServices/pbs"
FAKES = {
    "launchctl": 'case "$1" in bootstrap) [ -z "$GRANTED" ] || echo "2026-01-01T00:00:00Z started" '
                 '> "$HOME/Library/Application Support/Highlight Feedback/helper.log" ;; esac',
    "defaults": "", "tccutil": "", "pbs": "",
    "pbcopy": 'cat > "$HOME/clipboard"',
    "lsappinfo": """case "$*" in
  front) echo ASN:0x0-0x1: ;;
  *name*) echo "\\"LSDisplayName\\"=\\"${APP:-Claude}\\"" ;;
  *) echo "\\"CFBundleIdentifier\\"=\\"${BUNDLE:-com.example.app}\\"" ;;
esac""",
    "osascript": 'case "$*" in *"tell application id"*) printf "https://example.com/a\\nA page, with a comma\\n" ;; esac',
}


class Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir="/tmp")   # a short path: Unix socket paths are limited to 104 bytes
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name) / "a home"
        self.bin = Path(tmp.name) / "bin"
        self.home.mkdir()
        self.bin.mkdir()
        for name, body in FAKES.items():
            path = self.bin / name
            path.write_text(f'#!/bin/sh\necho "{name} $*" >> "$HOME/commands"\n{body}\n')
            path.chmod(0o755)
        self.support = self.home / "Library/Application Support/Highlight Feedback"
        self.data = self.home / ".highlight-feedback/ratings.jsonl"
        self.env = {"HOME": str(self.home), "PATH": f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": tmp.name,
                    "PYTHONDONTWRITEBYTECODE": "1"}

    def run_ok(self, args, stdin="", **env):
        done = subprocess.run([str(a) for a in args], input=stdin.encode(), capture_output=True,
                              env={**self.env, **env}, timeout=300)
        self.assertEqual(done.returncode, 0, done.stderr.decode())
        return done.stdout.decode()

    def ratings(self, *args, stdin="", **env):
        return self.run_ok([sys.executable, REPO / "ratings.py", *args], stdin, **env)

    def rows(self):
        return [json.loads(line) for line in self.data.read_text(encoding="utf-8").splitlines()]

    def commands(self):
        return (self.home / "commands").read_text(encoding="utf-8")


class Ratings(Base):
    def helper(self, reply):
        """Answers one request on helper.sock, as helper.swift does."""
        self.support.mkdir(parents=True, exist_ok=True)
        server = socket.socket(socket.AF_UNIX)
        self.addCleanup(server.close)
        server.bind(str(self.support / "helper.sock"))
        server.listen()

        def answer():
            client, _ = server.accept()
            client.recv(4096)
            client.sendall(b"HTTP/1.0 200 OK\r\n\r\n" + json.dumps(reply).encode())
            client.close()
        threading.Thread(target=answer, daemon=True).start()

    def test_saves_the_text_and_the_text_around_it(self):
        self.helper({"text": "It's  a “test”\n", "before": "Earlier. ", "after": " Later."})
        self.ratings("rate", "up", stdin="It's a “test”\n")
        row, = self.rows()
        self.assertEqual((row["rating"], row["text"], row["app"], row["before"], row["after"]),
                         ("up", "It's a “test”", "Claude", "Earlier. ", " Later."))
        self.assertNotIn("url", row)
        self.assertEqual(self.data.stat().st_mode & 0o777, 0o600)
        self.assertIn("👍 Saved It's a “test”", self.commands())

    def test_ignores_surroundings_of_a_different_selection(self):
        self.helper({"text": "Something else", "before": "x", "after": "y"})
        self.ratings("rate", "down", stdin="This one")
        self.assertNotIn("before", self.rows()[0])

    def test_saves_without_the_helper_and_with_the_browser_page(self):
        self.ratings("rate", "down", stdin="Some text", BUNDLE="com.google.Chrome", APP="Google Chrome")
        row, = self.rows()
        self.assertEqual((row["url"], row["title"]), ("https://example.com/a", "A page, with a comma"))

    def test_empty_selection_saves_nothing(self):
        self.ratings("rate", "up", stdin=" \n")
        self.assertFalse(self.data.exists())
        self.assertIn("nothing was saved", self.commands())

    def test_simultaneous_ratings_are_all_saved(self):
        texts = [f"{i} " + "x" * 50000 for i in range(8)]
        with ThreadPoolExecutor(8) as pool:
            list(pool.map(lambda t: self.ratings("rate", "up", stdin=t), texts))
        self.assertCountEqual([r["text"] for r in self.rows()], texts)

    def test_prompt_list_and_copy(self):
        self.ratings("rate", "up", stdin="First passage")
        self.ratings("rate", "down", stdin="Second passage")
        with open(self.data, "a") as f:
            f.write("\nnot json\n")
        out = self.ratings("prompt")
        self.assertLess(out.index("First"), out.index("Second passage"))
        self.assertIn("👎 from Claude", out)
        self.assertNotIn("First", self.ratings("prompt", "--last", "1"))
        self.assertIn("First", self.ratings("list"))
        self.ratings("copy")
        self.assertEqual((self.home / "clipboard").read_text(encoding="utf-8").strip(), out.strip())

    def test_no_highlights_yet(self):
        done = subprocess.run([sys.executable, REPO / "ratings.py", "prompt"], env=self.env, capture_output=True)
        self.assertEqual(done.returncode, 1)
        self.assertIn(b"No highlights saved yet", done.stderr)

    def test_data_folder(self):
        self.ratings("rate", "up", stdin="x", HIGHLIGHT_FEEDBACK_HOME=str(self.home / "other"))
        self.assertTrue((self.home / "other/ratings.jsonl").exists())
        self.support.mkdir(parents=True)
        (self.support / "data-folder").write_text(f"{self.home}/saved\n")
        self.ratings("rate", "up", stdin="x")
        self.assertTrue((self.home / "saved/ratings.jsonl").exists())


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "needs macOS and the Command Line Tools")
class Install(Base):
    def setUp(self):
        super().setUp()
        self.repo = self.home / "highlight-feedback"
        shutil.copytree(REPO, self.repo, ignore=shutil.ignore_patterns(".git", "__pycache__"))
        for name in ("install.sh", "uninstall.sh"):   # pbs is called by its full path, so the stand-in needs swapping in
            path = self.repo / name
            path.write_text(path.read_text(encoding="utf-8").replace(PBS, "pbs"), encoding="utf-8")
        self.app = self.home / "Applications/Highlight Feedback.app"

    def install(self, *args, **env):
        return self.run_ok(["/bin/sh", self.repo / "install.sh", *args], GRANTED="1", **env)

    def test_install_reinstall_and_uninstall(self):
        before = {p for p in self.home.rglob("*") if self.repo not in p.parents}
        self.assertIn("Installed.", self.install("--claude-code", HIGHLIGHT_FEEDBACK_HOME=str(self.home / "my data")))
        subprocess.run(["codesign", "--verify", "--strict", self.app], check=True)
        agent = plistlib.loads((self.home / "Library/LaunchAgents/local.highlight-feedback.plist").read_bytes())
        self.assertEqual(agent["ProgramArguments"], [f"{self.app}/Contents/MacOS/helper"])
        self.assertTrue(os.access(agent["ProgramArguments"][0], os.X_OK))
        info = plistlib.loads((self.app / "Contents/Info.plist").read_bytes())
        self.assertEqual(info["CFBundleIdentifier"], agent["Label"])
        self.assertTrue((self.home / ".claude/skills/highlight-feedback/SKILL.md").exists())

        keys = {"up": ("Rate 👍", "@^~\\UF700"), "down": ("Rate 👎", "@^~\\UF701")}
        for rating, (name, key) in keys.items():
            contents = self.home / f"Library/Services/{name}.workflow/Contents"
            service, = plistlib.loads((contents / "Info.plist").read_bytes())["NSServices"]
            self.assertEqual(service["NSMenuItem"]["default"], name)
            action = plistlib.loads((contents / "document.wflow").read_bytes())["actions"][0]["action"]
            # Runs the Quick Action's own command the way Automator does.
            self.run_ok(["/bin/zsh", "-c", action["ActionParameters"]["COMMAND_STRING"]], f"rated {rating}")
            self.assertIn(f"(null) - {name} - runWorkflowAsService", self.commands())
            self.assertIn(f'key_equivalent = "{key}"', self.commands())
        self.data = self.home / "my data/ratings.jsonl"
        self.assertEqual([r["rating"] for r in self.rows()], ["up", "down"])

        binary = self.app / "Contents/MacOS/helper"
        built = binary.stat().st_mtime_ns
        self.install()
        self.assertEqual(binary.stat().st_mtime_ns, built, "an unchanged helper keeps its build and its permission")
        self.assertEqual(self.commands().count("tccutil"), 1)
        self.assertEqual((self.support / "data-folder").read_text().strip(), str(self.home / "my data"))
        with open(self.repo / "helper.swift", "a") as f:
            f.write("// changed\n")
        self.install()
        self.assertEqual(self.commands().count("tccutil"), 2)

        out = self.run_ok(["/bin/sh", self.repo / "uninstall.sh"])
        self.assertIn(str(self.home / "my data"), out)
        after = {p for p in self.home.rglob("*") if p.is_file() and self.repo not in p.parents} - before
        self.assertEqual({p.relative_to(self.home).as_posix() for p in after}, {"commands", "my data/ratings.jsonl"})

    def test_explains_the_permission_and_returns_without_a_terminal(self):
        out = self.run_ok(["/bin/sh", self.repo / "install.sh"])
        self.assertIn("Turn on \"Highlight Feedback\"", out)

    def test_unknown_option_installs_nothing(self):
        done = subprocess.run(["/bin/sh", self.repo / "install.sh", "--nope"], env=self.env, capture_output=True)
        self.assertEqual(done.returncode, 2)
        self.assertFalse((self.home / "Library").exists())


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "needs macOS and the Command Line Tools")
class Helper(unittest.TestCase):
    """Compiles single functions from helper.swift. The helper itself is never started."""

    def swift(self, function, checks):
        source = (REPO / "helper.swift").read_text(encoding="utf-8")
        body = re.search(rf"^func {function}\(.*?^\}}", source, re.M | re.S).group()
        with tempfile.TemporaryDirectory() as tmp:
            main = Path(tmp) / "main.swift"
            main.write_text(f"import Cocoa\n{body}\n{checks}", encoding="utf-8")
            built = subprocess.run(["swiftc", str(main), "-o", f"{tmp}/check"], capture_output=True, text=True)
            self.assertEqual(built.returncode, 0, built.stderr)
            ran = subprocess.run([f"{tmp}/check"], capture_output=True, text=True)
        self.assertEqual(ran.returncode, 0, ran.stderr)

    def test_panel_stays_on_the_clicked_screen(self):
        self.swift("panelOrigin", """
let size = NSSize(width: 92, height: 34)
for frame in [NSRect(x: 0, y: 60, width: 1440, height: 810), NSRect(x: -1200, y: -380, width: 1150, height: 1000)] {
    for x in [frame.minX, frame.minX + 4, frame.midX, frame.maxX - 1] {
        for y in [frame.minY - 1, frame.minY + 2, frame.midY, frame.maxY - 1, frame.maxY + 2] {
            let panel = NSRect(origin: panelOrigin(at: NSPoint(x: x, y: y), size: size, within: frame), size: size)
            precondition(frame.contains(panel))
            if x == frame.midX { precondition(panel.maxX < x) }
        }
    }
}
""")

    def test_a_closed_socket_does_not_kill_the_helper(self):
        self.swift("suppressBrokenPipe", """
var sockets: [Int32] = [0, 0]
precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
signal(SIGPIPE, SIG_DFL)
precondition(suppressBrokenPipe(sockets[0]))
close(sockets[1])
var byte: UInt8 = 1
precondition(write(sockets[0], &byte, 1) == -1 && errno == EPIPE)
""")


if __name__ == "__main__":
    unittest.main()
