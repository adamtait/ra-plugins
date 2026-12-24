#!/bin/bash
# Claude plugin — install `claude-login-web`, a one-off login page.
#
# `claude auth login` needs a code pasted into the terminal, which is not
# possible in some clients (e.g. the web IDE's terminal in a phone browser).
# This command serves a page with the sign-in link and a box for the code, and
# hands the code to `claude auth login`. It is run by hand and exits after the
# login; nothing listens on a port otherwise.
#
# Embedded here because plugins ship only *.sh hooks into the image build.
# Installed straight into /usr/local/bin per ADR 0002.
set -euo pipefail

if ! command -v python3 >/dev/null; then
    apt-get update
    apt-get install -y --no-install-recommends python3
    rm -rf /var/lib/apt/lists/*
fi

DEST="/usr/local/bin/claude-login-web"

cat > "${DEST}" <<'PY_EOF'
#!/usr/bin/env python3
"""Log in to Claude Code from a web page: no terminal copy or paste.

Serves a page with the sign-in link and a box for the code, and passes the code
to `claude auth login`. Stops after a successful login or after 60 minutes.
Extra arguments (e.g. --console, --sso) go to `claude auth login`.
Port: CLAUDE_LOGIN_PORT (default 8765).

Listens on all interfaces because the Cloud Workstations gateway needs it; the
gateway requires the owner's Google sign-in.
"""
import fcntl, html, os, pty, re, secrets, signal, struct, subprocess, sys, termios, threading, time
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs

PORT = int(os.environ.get("CLAUDE_LOGIN_PORT", "8765"))
HOST = os.environ.get("WEB_HOST")
CSRF = secrets.token_urlsafe(24)
# These outrank a stored login, so shells that have them keep ignoring it.
OVERRIDES = [v for v in ("CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN")
             if os.environ.get(v)]
ANSI = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[@-Z=>]")


class Attempt:
    """One `claude auth login` running on a pseudo-terminal."""

    def __init__(self):
        master, slave = pty.openpty()
        # Very wide, so the URL never wraps.
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 50, 2000, 0, 0))
        env = {k: v for k, v in os.environ.items() if k not in OVERRIDES and k != "CLAUDECODE"}
        # No browser: the only sign-in page, and so the only code, is ours.
        env.update(BROWSER="/bin/true", TERM="xterm-256color")
        self.master, self.raw = master, b""
        try:
            self.proc = subprocess.Popen(["claude", "auth", "login", *sys.argv[1:]], env=env, stdin=slave,
                                         stdout=slave, stderr=slave, start_new_session=True)
        finally:
            os.close(slave)
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()
        self.wait_for(lambda: "Paste code" in self.text(), 30)
        m = re.search(r"https://\S+", self.text())
        self.url = m.group(0) if m else None

    def _read(self):
        try:
            while chunk := os.read(self.master, 65536):
                self.raw += chunk
        except OSError:  # the pty closes when the login exits
            pass

    def text(self):
        return ANSI.sub("", self.raw.decode("utf-8", "replace")).replace("\r", "\n")

    def wait_for(self, ready, seconds):
        end = time.time() + seconds
        while time.time() < end and self.proc.poll() is None and not ready():
            time.sleep(0.2)

    def submit(self, code):
        """Pass the code to the waiting login. Returns (ok, message)."""
        seen = len(self.text())
        os.write(self.master, code.encode())
        time.sleep(1)  # Enter in the same burst can be taken as pasted text
        os.write(self.master, b"\r")
        self.wait_for(lambda: False, 45)
        if self.proc.poll() is None:
            return False, "The login did not finish in time."
        self.reader.join(2)
        lines = (l.strip() for l in self.text()[seen:].splitlines())
        return self.proc.returncode == 0, " ".join(l for l in lines if l and code not in l)

    def stop(self):
        if self.proc.poll() is None:
            os.killpg(self.proc.pid, signal.SIGKILL)
            self.proc.wait()
        self.reader.join(2)
        os.close(self.master)


attempt = None  # kept across page reloads; replaced once its code has been used


def end_attempt():
    global attempt
    if attempt:
        attempt.stop()
    attempt = None


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def page(self, body, status=200):
        data = f"""<!doctype html><html lang=en><meta charset=utf-8>
<meta name=viewport content="width=device-width,initial-scale=1"><title>Claude login</title>
<style>:root{{color-scheme:light dark}}body{{font:18px/1.5 system-ui;max-width:34rem;margin:auto;padding:1.2rem}}
a.b,button{{display:block;box-sizing:border-box;width:100%;padding:.9rem;font:inherit;font-weight:600;text-align:center;
background:#1f5fbf;color:#fff;border:0;border-radius:.6rem;text-decoration:none}}
textarea{{box-sizing:border-box;width:100%;font:16px monospace;padding:.7rem;margin:.4rem 0 .8rem}}
.e{{border-left:4px solid #c33;padding-left:.8rem}}</style>
<h1>Claude login</h1>{body}""".encode()
        self.send_response(status)
        for k, v in (("Content-Type", "text/html; charset=utf-8"), ("Content-Length", str(len(data))),
                     ("Cache-Control", "no-store"), ("Referrer-Policy", "no-referrer"),
                     ("X-Frame-Options", "DENY")):
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def form(self, error=""):
        global attempt
        if attempt and attempt.proc.poll() is not None:
            end_attempt()
        attempt = attempt or Attempt()
        if not attempt.url:
            out = attempt.text().strip()
            end_attempt()
            return self.page(f"<p class=e>Could not start a login.</p><pre>{html.escape(out)}</pre>", 500)
        note = f"<p class=e>{html.escape(error)}</p><p>Start again from step 1; the old code won't work.</p>" if error else ""
        self.page(f"""{note}<h2>1. Sign in</h2>
<a class=b target=_blank rel="noopener noreferrer" href="{html.escape(attempt.url)}">Open Claude sign-in</a>
<h2>2. Paste the code</h2><p>Copy the whole code it shows, come back to this tab and paste it.</p>
<form method=post action="/"><input type=hidden name=csrf value="{CSRF}">
<textarea name=code rows=4 required autocapitalize=off autocorrect=off autocomplete=off spellcheck=false aria-label="Code"></textarea>
<button>Log in</button></form>""")

    def do_GET(self):
        if self.path.split("?")[0] != "/":
            return self.page("<p>Not found.</p>", 404)
        self.form()

    def do_POST(self):
        size = int(self.headers.get("Content-Length") or 0)
        if size > 20000:
            return self.page("<p>Too large.</p>", 413)
        q = parse_qs(self.rfile.read(size).decode("utf-8", "replace"))
        if not secrets.compare_digest(q.get("csrf", [""])[0].encode(), CSRF.encode()):
            return self.page('<p class=e>This page is out of date. <a href="/">Reload it</a>.</p>', 403)
        code = re.sub(r"\s+", "", q.get("code", [""])[0])
        if not re.fullmatch(r"[\x21-\x7e]+#[\x21-\x7e]+", code):
            return self.page('<p class=e>That is not the whole code: it should have a # in the middle. '
                             '<a href="/">Go back</a> and paste it again.</p>', 400)
        if not attempt or attempt.proc.poll() is not None:
            return self.form("That sign-in attempt has already ended.")
        ok, msg = attempt.submit(code)
        end_attempt()
        if not ok:
            return self.form(msg or "The login failed.")
        names = ", ".join(OVERRIDES)
        warn = (f"<p class=e>{names} is set in the terminal this was started from, and Claude Code uses it "
                "instead of this login. Unset it there before starting claude.</p>") if names else ""
        self.page(f"<p><strong>Logged in.</strong> You can close this tab.</p>{warn}")
        print("Logged in.", flush=True)
        if names:
            print(f"Claude Code will ignore this login while {names} is set. Run: unset {' '.join(OVERRIDES)}", flush=True)
        threading.Thread(target=self.server.shutdown).start()


try:
    server = HTTPServer(("0.0.0.0", PORT), Handler)
except OSError as e:
    sys.exit(f"claude-login-web: cannot listen on port {PORT} ({e.strerror}). "
             "Is it already running? Set CLAUDE_LOGIN_PORT to use another port.")
timer = threading.Timer(3600, server.shutdown)
timer.daemon = True
timer.start()
print("Open:", f"https://{PORT}-{HOST}/" if HOST else f"http://localhost:{PORT}/", flush=True)
try:
    server.serve_forever()
except KeyboardInterrupt:
    pass
finally:
    end_attempt()
PY_EOF
chmod 0755 "${DEST}"
