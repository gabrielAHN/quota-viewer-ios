#!/usr/bin/env bash
# Provider quotas for the menu-bar, through the Hermes Desktop app's own gateway
# session. Works with whatever gateway the Desktop is bound to — a LOCAL backend
# or any REMOTE gateway (OAuth/Authelia) — exactly like Hermes Desktop's own
# Provider Quotas page (/api/plugins/provider-quota/quotas).
#
# Portable: uses only the system python3 + openssl + security (no Hermes venv,
# httpx, or cryptography), so it runs on a client Mac that has Hermes Desktop but
# no local gateway install. Prints the QuotaPayload JSON to stdout on success;
# on any failure prints a one-line reason to stderr and exits non-zero.
set -euo pipefail
exec /usr/bin/env python3 - "$@" <<'PY'
import base64, hashlib, json, os, subprocess, sys, time, urllib.parse, urllib.request, urllib.error
from pathlib import Path

SUPPORT = Path.home() / "Library/Application Support/Hermes"


def _hermes_root():
    home = (os.environ.get("PROVIDER_QUOTAS_HERMES_HOME") or os.environ.get("HERMES_HOME") or "").strip()
    if not home:
        return Path.home() / ".hermes"
    path = Path(os.path.abspath(os.path.expanduser(home)))
    return path.parent.parent if path.parent.name.lower() == "profiles" else path


STORE = _hermes_root()
REGISTRY = STORE / "gateway-connections.json"
TOKENS = STORE / "gateway-connection-tokens.json"
MIGRATED = REGISTRY.exists()
# Optional args: $1 = gateway endpoint path (default: the quotas endpoint),
# $2 = output file for binary bodies (e.g. a pet spritesheet); otherwise the
# body is written to stdout.
ENDPOINT = sys.argv[1] if len(sys.argv) > 1 else "/api/plugins/provider-quota/quotas"
OUT = sys.argv[2] if len(sys.argv) > 2 else None
ACTIVITY = ENDPOINT == "--activity"
TIMEOUT = 2 if ACTIVITY else 5


def fail(msg, code=1):
    # In --activity mode a broken PRIMARY connection (signed out, expired token,
    # unreachable) must NOT kill the whole scan — the local Desktop-spawned backend
    # is read separately and still has live sessions. Raise a catchable error there;
    # only quota/single-endpoint mode exits hard.
    if ACTIVITY:
        raise _PrimaryUnavailable(msg)
    sys.stderr.write(msg.rstrip() + "\n")
    sys.exit(code)


class _PrimaryUnavailable(Exception):
    pass


def emit(data):
    if OUT:
        with open(OUT, "wb") as fh:
            fh.write(data)
    else:
        sys.stdout.buffer.write(data)


def read_json(path):
    for delay in (0, 0.05, 0.1, 0.2):
        if delay:
            time.sleep(delay)
        try:
            return json.loads(path.read_text().lstrip("\ufeff"))
        except (OSError, ValueError):
            continue
    return None


def url_key(value):
    parts = urllib.parse.urlsplit(str(value or "").strip())
    return "%s://%s%s" % (parts.scheme.lower(), parts.netloc.rpartition("@")[2].lower(), parts.path.rstrip("/"))


def saved_session(store, conn_id, url):
    key = url_key(url)
    if not MIGRATED:
        return next((v for k, v in store.items() if url_key(k) == key), None)
    bound = store.get("tokens") or {}
    for entry in [bound.get(conn_id)] + list(bound.values()):
        if isinstance(entry, dict) and url_key(entry.get("baseUrl")) == key:
            return entry
    for section in ("unbound", "undecrypted"):
        found = next((v for k, v in (store.get(section) or {}).items() if url_key(k) == key), None)
        if found:
            return found
    return None


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None  # surface 3xx as an error instead of following to a login page


_opener = urllib.request.build_opener(_NoRedirect)

# Gateways are often fronted by Cloudflare, which 403s the default
# "Python-urllib/x.y" agent. Send a browser-like UA so the request is allowed.
_USER_AGENT = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
               "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15")


def http_get(url, headers):
    hdrs = dict(headers)
    hdrs.setdefault("User-Agent", _USER_AGENT)
    req = urllib.request.Request(url, headers=hdrs)
    try:
        with _opener.open(req, timeout=TIMEOUT) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, b""
    except Exception as exc:
        fail("Cannot reach Hermes gateway: %s" % exc)


def _spawned_local_backend():
    """(base_url, headers) for the LOCAL `hermes serve` backend the Desktop spawned,
    or None. Its REST token is not on disk — Electron mints it in memory and hands
    it to `serve` as HERMES_DASHBOARD_SESSION_TOKEN — so resolve everything live:
    backend pid (from backend-ownership.json) -> its listening loopback port (lsof;
    serve runs with --port 0) -> the token from that process's OWN environment.
    This is the macOS path (ps eww / lsof over our own uid)."""
    import re
    own = read_json(SUPPORT / "backend-ownership.json") or {}
    for backend in own.get("backends") or []:
        pid = backend.get("pid")
        base = (backend.get("url") or backend.get("baseUrl") or "").rstrip("/")
        if not base:
            port = backend.get("port")
            if not port and isinstance(pid, int) and pid > 0:
                try:
                    listing = subprocess.run(
                        ["/usr/sbin/lsof", "-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", str(pid)],
                        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=3,
                    ).stdout.decode("utf-8", "replace")
                    m = re.search(r"127\.0\.0\.1:(\d+)", listing)
                    port = m.group(1) if m else None
                except Exception:
                    port = None
            if not port:
                continue
            base = "http://127.0.0.1:%s" % port
        headers = {"Accept": "*/*"}
        if isinstance(pid, int) and pid > 0:
            try:
                env = subprocess.run(
                    ["ps", "eww", "-p", str(pid)],
                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=3,
                ).stdout.decode("utf-8", "replace")
                m = re.search(r"HERMES_DASHBOARD_SESSION_TOKEN=(\S+)", env)
                if m:
                    headers["X-Hermes-Session-Token"] = m.group(1)
            except Exception:
                pass
        return base, headers
    return None


def gateway_connection(conns):
    entries = [c for c in (conns.get("connections") or []) if isinstance(c, dict)]
    by_id = {c.get("id"): c for c in entries}
    ordered = [c for c in (by_id.get(conns.get("lastUsed")), by_id.get(conns.get("primary"))) if c] + entries
    remote = next((c for c in ordered if c.get("kind") != "local" and c.get("url")), None)
    return remote or (ordered[0] if ordered else None)


# --- Which gateway does the Hermes source read? A configured GATEWAY connection
# (remote/cloud with a URL) wins over "This device" — the connection the Desktop is
# on (`lastUsed`), then its `primary`, then any other — because the Desktop flips
# `lastUsed` to the local backend whenever a window uses it, and that must not turn
# the gateway's quotas into a local-instance check. Only a registry with no gateway
# reads the local backend; the legacy connection.json is the last fallback. Wrapped
# so that in --activity mode a broken/absent connection doesn't abort — fetch stays
# None and the scan proceeds with the local Desktop-spawned backend only. ---
fetch = None
EXPIRED_MSG = "Hermes gateway returned HTTP %s."
try:
    active = gateway_connection(read_json(REGISTRY if MIGRATED else SUPPORT / "connections.json") or {})

    if isinstance(active, dict):
        kind = active.get("kind")
        url = (active.get("url") or "").rstrip("/")
    else:
        legacy = read_json(SUPPORT / "connection.json") or {}
        kind = legacy.get("mode")
        url = ""
        if kind and kind != "local":
            url = ((legacy.get(kind) or legacy.get("remote") or {}).get("url") or "").rstrip("/")

    if not kind:
        fail("Hermes Desktop is not set up.")

    # --- Build a `fetch(path) -> (status, body)` bound to the gateway the Desktop is
    # bound to: the Desktop-spawned local backend (local mode) authenticates with its
    # session token; a remote gateway uses the Desktop's OAuth session. Resolving
    # this once lets one process serve several endpoints (see --activity) with a
    # single Keychain read / token decrypt. ---
    if kind == "local":
        local = _spawned_local_backend()
        if not local:
            fail("Hermes Desktop is in local mode but no local gateway is running.")
        local_url, local_headers = local

        def fetch(path):
            return http_get(local_url + path, local_headers)

        EXPIRED_MSG = "Local Hermes gateway returned HTTP %s."
    else:
        if not url:
            fail("Hermes Desktop has no gateway configured.")
        _ss_key = None

        def desktop_access_token():
            global _ss_key
            store_file = TOKENS if MIGRATED else SUPPORT / "native-oauth-tokens.json"
            tokens = read_json(store_file)
            if tokens is None:
                if not store_file.exists():
                    fail("Sign in to Hermes Desktop.", 2)
                fail("Cannot read Hermes Desktop session — retrying.")
            entry = saved_session(tokens, active.get("id") if isinstance(active, dict) else None, url)
            if not isinstance(entry, dict):
                fail("Sign in to Hermes Desktop (%s)." % url, 2)
            value = entry.get("value") or ""
            try:
                if "encoding" not in entry:
                    session = entry
                elif entry.get("encoding") == "safeStorage":
                    if _ss_key is None:
                        secret = subprocess.check_output(
                            ["security", "find-generic-password", "-s", "Hermes Safe Storage", "-w"],
                            stderr=subprocess.DEVNULL, timeout=3,
                        ).decode().strip()
                        _ss_key = hashlib.pbkdf2_hmac("sha1", secret.encode(), b"saltysalt", 1003, dklen=16)
                    raw = base64.b64decode(value)
                    if raw[:3] != b"v10":
                        fail("Unexpected Hermes Desktop token format.")
                    proc = subprocess.run(
                        ["openssl", "enc", "-d", "-aes-128-cbc", "-K", _ss_key.hex(),
                         "-iv", "20" * 16, "-nopad"],
                        input=raw[3:], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=3,
                    )
                    plaintext = proc.stdout
                    if proc.returncode or not plaintext:
                        fail("Cannot decrypt Hermes Desktop session token.")
                    pad = plaintext[-1]
                    if not 1 <= pad <= 16 or plaintext[-pad:] != bytes([pad]) * pad:
                        fail("Cannot decrypt Hermes Desktop session token.")
                    session = json.loads(plaintext[:-pad].decode())
                else:
                    session = json.loads(value)
            except (ValueError, OSError, subprocess.SubprocessError):
                fail("Cannot read Hermes Desktop session — retrying.")
            token = session.get("accessToken") or ""
            if not token:
                fail("Sign in to Hermes Desktop.", 2)
            return token

        access_token = desktop_access_token()

        def fetch(path):
            global access_token
            status, body = http_get(url + path, {"Authorization": "Bearer " + access_token, "Accept": "*/*"})
            if status != 401:
                return status, body
            for delay in (0.1, 0.3, 0.6):
                time.sleep(delay)
                current = desktop_access_token()
                if current != access_token:
                    access_token = current
                    return http_get(url + path, {"Authorization": "Bearer " + access_token, "Accept": "*/*"})
            return status, body

        EXPIRED_MSG = "Hermes gateway returned HTTP %s."
except _PrimaryUnavailable:
    # --activity only: the gateway is signed out / unreachable, so it has no sessions.
    fetch = None


def get_json(path):
    global fetch
    if fetch is None:
        return None
    try:
        status, body = fetch(path)
    except _PrimaryUnavailable:
        fetch = None
        return None
    if status != 200:
        if status not in (400, 404, 422):
            fetch = None
        return None
    try:
        return json.loads(body)
    except (ValueError, UnicodeError):
        fetch = None
        return None


# --- Activity mode: the connected gateway's live sessions — every profile's rows from
# its session store, joined with the provider-quota plugin's /activity — as a compact
# summary the menu-bar uses to light the Hermes pet and its provider dots. ONLY that
# gateway is read, so a session always runs on one of the providers the Hermes source
# lists. Never fails: a signed-out gateway just yields an empty summary so the pet
# quietly stays idle. ---
if ENDPOINT == "--activity":
    import re
    import time

    def _get(path):
        # A gateway that's down must not fail the scan (http_get exits hard on one).
        try:
            data = get_json(path)
        except (SystemExit, Exception):
            data = None
        return data if isinstance(data, dict) else {}

    def _dicts(items):
        return [i for i in items if isinstance(i, dict)] if isinstance(items, list) else []

    def _time(value):
        return float(value) if isinstance(value, (int, float)) else 0.0

    def _id(sess):
        return str(sess.get("session_id") or sess.get("id") or "")

    def _vendor(model):
        # OpenRouter serves "vendor/model" slugs (qwen/…, deepseek/…, anthropic/…,
        # openai/…), so ANY "/" means OpenRouter.
        model = str(model or "").lower()
        if "/" in model:
            return "openrouter"
        if model.startswith("claude"):
            return "anthropic"
        if model.startswith(("gpt", "o1", "o3", "o4")) or "codex" in model:
            return "openai-codex"
        return ""

    # The plugin follows the gateway's logs: which sessions are mid-turn, and the
    # provider of each one's latest call. The session store has every profile's rows and
    # what each is doing. Older gateways lack the all-profiles route, or its ordering.
    activity = _get("/api/plugins/provider-quota/activity")
    mid_turn = [s for s in _dicts(activity.get("sessions")) if s.get("is_active")]
    plugin = {_id(s): s for s in mid_turn}
    last_provider = activity.get("last_provider") if isinstance(activity.get("last_provider"), dict) else {}
    rows = _dicts((_get("/api/profiles/sessions?order=recent&limit=30") or _get("/api/sessions?order=recent")
                   or _get("/api/sessions")).get("sessions"))

    # Hermes labels a tool "executing tool: <name>" when it starts and, every 30 s until it
    # returns, "tool running: <name>". So a tool at work is just that, however long it
    # takes, unless it's one that asks YOU something: that waits for as long as it runs.
    # A wait on you, for an answer or an APPROVAL, has a label of its own, but it can come a
    # minute late. The plugin reports an approval at once.
    _TOOL = re.compile(r"(?:executing tool|tool running(?: \(\d+s\))?): *(\S+)")
    _INPUT_TOOLS = ("clarify", "ask_user", "askuser", "ask_followup", "ask_question",
                    "request_input", "user_input", "get_input", "elicit", "prompt_user")
    _INPUT_PHRASES = ("waiting for input", "awaiting input", "needs input", "input needed",
                      "awaiting your response", "waiting for you", "waiting for user", "awaiting user",
                      "waiting for a one-time code")
    _PERM_PHRASES = ("permission", "approval", "awaiting approval", "needs approval",
                     "awaiting your approval", "permission required", "waiting for approval")

    def _attention(sess):
        seen = plugin.get(_id(sess), {})

        def flagged(*flags):
            return any(source.get(flag) is True for source in (sess, seen) for flag in flags)

        # Explicit flags win: the plugin's, or the gateway's own if it ever reports them.
        if flagged("needs_permission", "awaiting_approval", "permission_required"):
            return "permission"
        if flagged("needs_input", "awaiting_input", "input_required"):
            return "input"
        st = str(sess.get("state") or sess.get("status") or "").lower()
        if st in ("permission", "awaiting_approval", "approval", "needs_permission"):
            return "permission"
        if st in ("waiting", "awaiting_input", "needs_input", "input_required"):
            return "input"
        # Else derive from the activity description. It's saved at most once a minute, and a
        # session logs nothing while it waits for you: one that has logged since has moved on.
        if _time(seen.get("last_log_at")) > _time(sess.get("last_activity_at")) + 1:
            return ""
        d = str(sess.get("last_activity_description") or "").lower()
        if any(p in d for p in _PERM_PHRASES):
            return "permission"
        tool = _TOOL.search(d)
        if any(p in d for p in _INPUT_PHRASES) or (tool and tool.group(1).startswith(_INPUT_TOOLS)):
            return "input"
        return ""

    _FRESH = 120.0
    now = time.time()

    def _last_activity(sess):
        for k in ("last_active", "last_activity_at", "started_at"):
            v = sess.get(k)
            if isinstance(v, (int, float)) and v > 0:
                return float(v)
        return 0.0

    def _live(row):
        # Mid-turn, not merely open. The gateway empties the activity description the
        # moment a turn completes or is stopped, while is_active only means "touched in
        # the last 5 minutes" and outlasts it. But a turn that runs is touched every minute
        # or so, even in a long tool call or while it waits for you: one that isn't died
        # with its gateway, whatever its description or the plugin still says.
        doing, turn = row.get("last_activity_description"), plugin.get(_id(row), {})
        if row.get("ended_at") is not None:
            return False
        if doing == "":
            # It's saved at most once a minute, so it can't speak for a turn begun since
            # (a quick reply to the last one). The log can, and the webchat for its bots;
            # a desktop lease can't: it only says the chat is open. Some turns end without
            # a line in the log, but one that runs shows in the store every minute or so.
            began = _time(turn.get("started_at"))
            return turn.get("surface") == "webchat" or (
                turn.get("surface") in ("agent", "tui")
                and began > _time(row.get("last_activity_at"))
                and now - max(began, _last_activity(row)) <= _FRESH)
        if isinstance(row.get("is_active"), bool):
            return row["is_active"]
        # is_active absent (older gateways): plain recency, which never resurrects a
        # session leaked open for days.
        return now - _last_activity(row) <= _FRESH

    def _named(provider):
        # What Hermes writes when it has no provider's name, or the session mixes models.
        return "" if provider in (None, "unknown", "none", "moa") else str(provider)

    def _provider(row):
        # The provider the session is on NOW. The store keeps the first one it was billed
        # to, so after a fallback or switch only the plugin is right — except for webchat
        # bots, whose provider an older plugin guesses from the bot's name.
        seen, billed = plugin.get(_id(row), {}), _named(row.get("billing_provider"))
        named = _named(seen.get("provider")) or _named(last_provider.get(_id(row))) or _named(row.get("provider"))
        return billed or named if seen.get("surface") == "webchat" else named or billed

    def _entry(sess, provider, att=""):
        vendor = _vendor(sess.get("model") or plugin.get(_id(sess), {}).get("model"))
        return {
            "is_active": True,
            "ended_at": None,
            # The plugin already drops a turn that went silent; a row has its own clock.
            "last_active": now if _id(sess) in plugin else _last_activity(sess) or now,
            "provider": provider,
            # The model's vendor: colours a session whose provider isn't known yet.
            "providers": [vendor] if vendor else [],
            "needs_input": att == "input",
            "needs_permission": att == "permission",
        }

    # A chat that moved to a new id when it was compacted still covers its older ones.
    known = {_id(r) for r in rows}.union(*(r.get("_lineage_ids") or () for r in rows))
    subagents = [r for r in rows if r.get("source") == "subagent"]
    live = [r for r in rows if r not in subagents and _live(r)] + [s for s in mid_turn if _id(s) not in known]
    out = [_entry(s, _provider(s), _attention(s)) for s in live]
    # Work behind a session (a subagent, a review beside its turn) isn't a session of its
    # own, but it goes on after the session's turn ends and may use another provider. That
    # provider is in use too, so it's shown unless a session already shows it.
    for s in _dicts(activity.get("background")) + [r for r in subagents if _live(r)]:
        provider = _named(s.get("provider")) or _named(s.get("billing_provider"))
        if provider and provider not in [o["provider"] for o in out]:
            out.append(_entry(s, provider))
    # A session waiting for YOU counts as ATTENTION, not "busy" (the pet should wave,
    # not read as working).
    busy = any(not (o["needs_input"] or o["needs_permission"]) for o in out)
    emit(json.dumps({"agents": 0, "status_busy": busy, "sessions": out}).encode())
    sys.exit(0)

# --- Normal single-endpoint mode. ---
status, body = fetch(ENDPOINT)
if kind != "local" and status == 401:
    fail("Hermes Desktop session expired — open Hermes Desktop to refresh.", 2)
if status != 200:
    fail(EXPIRED_MSG % status)
emit(body)
PY
