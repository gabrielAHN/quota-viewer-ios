from __future__ import annotations

import json
import os
import re
import socket
import time
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path
from threading import Lock
from typing import Annotated, Any

from fastapi import APIRouter, Query, Response

router = APIRouter()

# Nice labels for the providers the quota plugin reports. Any other slug still
# works — it just gets a title-cased label. Order here is the menu order.
_KNOWN_LABELS = {
    "openrouter": "OpenRouter",
    "anthropic": "Claude",
    "openai-codex": "Codex",
    "copilot": "Copilot",
    "nous": "Nous",
    "gemini": "Gemini",
    "antigravity": "Antigravity",
    "grok": "Grok",
    "deepseek": "DeepSeek",
    "kimi": "Kimi",
    "minimax": "MiniMax",
    "zai": "Z.ai",
    "opencode-go": "OpenCode Go",
    "cursor": "Cursor",
    "commandcode": "Command Code",
}
_DEFAULT_PROVIDERS = "openrouter,anthropic,openai-codex"


def _label_for(slug: str) -> str:
    return _KNOWN_LABELS.get(slug, slug.replace("-", " ").replace("_", " ").title())


def _hermes_providers(cache: dict[str, Any]) -> str:
    records = cache.get("providers") if isinstance(cache, dict) else None
    if not isinstance(records, dict):
        return ""
    hidden = set(cache.get("hide") or ())
    slugs = [
        slug for slug, rec in records.items()
        if slug not in hidden and isinstance(rec, dict) and (
            rec.get("unavailable_reason") not in _AUTH_REASONS or _fresh_last_good(slug) is not None)
    ]
    order = list(_KNOWN_LABELS)

    def rank(slug: str) -> tuple[int, int, str]:
        # A named account (one row per Claude subscription) sorts where its vendor sits,
        # in the gateway config's order, right after the built-in row if both are shown.
        rec = records[slug]
        family = rec.get("family") if rec.get("account") else slug
        position = order.index(family) if family in order else len(order)
        return (position, 1 if rec.get("account") else 0, "" if rec.get("account") else slug)
    slugs.sort(key=rank)
    return ",".join(slugs)


def _configured_providers(cache: dict[str, Any] | None = None) -> tuple[tuple[str, str], ...]:
    """Which providers this gateway's dashboard reports on.

    By default, the providers Hermes on this gateway actually has credentials
    for — every provider in the quota plugin's cache that is not reported as
    no-credentials / not-logged-in / opt-in-disabled (or still has a recent good
    reading). ``PROVIDER_QUOTA_PROVIDERS`` (comma-separated ``slug`` or
    ``slug=Label`` items) overrides that set explicitly. Every quota is read
    through this gateway's own credentials, so the plugin stays linked to the
    gateway it's installed in.
    """
    raw = os.environ.get("PROVIDER_QUOTA_PROVIDERS", "").strip()
    cache = _read_quota_cache() if cache is None else cache
    records = cache.get("providers") if isinstance(cache, dict) else None
    names = {slug: str(rec["label"]) for slug, rec in (records or {}).items()
             if isinstance(rec, dict) and rec.get("account") and rec.get("label")}
    if not raw:
        raw = _hermes_providers(cache) or _DEFAULT_PROVIDERS
    providers: list[tuple[str, str]] = []
    seen: set[str] = set()
    for item in raw.split(","):
        item = item.strip()
        if not item:
            continue
        slug, sep, label = item.partition("=")
        slug = slug.strip()
        if not slug or slug in seen:
            continue
        seen.add(slug)
        providers.append((slug, label.strip() if sep and label.strip() else names.get(slug) or _label_for(slug)))
    return tuple(providers)


CACHE_SECONDS = 60
# The shortest interval a forced ?refresh=true is allowed to trigger a real re-fetch.
# The menu-bar reader asks for a refresh on every poll (a few seconds apart); each
# real refresh makes a live usage call per provider, and Anthropic's usage endpoint
# 429s under that cadence. Keep forced refreshes from out-pacing upstream.
_MIN_REFRESH_SECONDS = 30
_cache: dict[str, Any] | None = None
_cache_at = 0.0
_lock = Lock()

# Per-provider last-good snapshot: a successful reading kept so a TRANSIENT blip
# (rate limit, 5xx, a momentary token-refresh gap) doesn't blank a provider that
# actually has quota. Keyed by slug; also stamped with a monotonic time so a very
# stale reading eventually gives way to the real error.
_last_good: dict[str, dict[str, Any]] = {}
_last_good_at: dict[str, float] = {}
# Wall-clock stamp for each in-process reading, kept ALONGSIDE the monotonic
# _last_good_at so an in-process reading can be age-compared against the on-disk
# mirror (which is wall-clock stamped by whatever process wrote it). Monotonic
# clocks are per-process and can't be compared across the refresher and the
# dashboard, so the cross-source "which is newer" decision uses wall time.
_last_good_wall: dict[str, float] = {}
# How long a last-good reading is trusted after a failure. The gateway process can
# get into a state where a provider's live usage read fails for a while (an
# in-process credential/rate-limit condition that a fresh process doesn't hit),
# so keep the last good reading long enough to ride that out instead of blanking
# the menu back to "sign in".
_LAST_GOOD_TTL = 6 * 60 * 60  # seconds
# Last-good is also mirrored to disk so it survives a gateway restart AND lets a
# fresh short-lived reader (which succeeds) hand a good reading to the long-lived
# dashboard process that is currently failing in-process.
_LAST_GOOD_PATH = os.path.join(
    os.environ.get("TMPDIR", "/tmp").rstrip("/"), "provider-quota-lastgood.json"
)


def _iso(value: datetime | None) -> str | None:
    if value is None:
        return None
    return value.astimezone(timezone.utc).isoformat()


# --- Quota source: the official `quota` plugin (github.com/rarf/hermes-quota-plugin) ---
# This plugin no longer fetches provider usage itself. The reviewed catalog plugin
# owns the fetchers and writes `$HERMES_HOME/quota_cache.json`; we adapt that cache
# to the QuotaPayload shape the menu-bar app already speaks, keeping the last-good
# masking so a transient fetch failure never blanks a provider that has quota.

# Official-cache unavailable_reason → our status. Reasons that mean "the gateway has
# no credential" map to authentication_required (the menu renders a sign-in row);
# everything else (fetch-error, timeout, no-data) is a transient unavailable that
# last-good masking absorbs.
_AUTH_REASONS = {"no-credentials", "not-logged-in", "opt-in-disabled"}


def _read_official_cache() -> dict[str, Any]:
    """Read the official plugin's quota_cache.json directly (schema documented in
    the plugin: {fetched_at, providers: {slug: {label, plan, unavailable_reason,
    details, windows: [{label, used_percent, reset_at}]}}})."""
    try:
        with open(_hermes_home() / "quota_cache.json", encoding="utf-8") as fh:
            data = json.load(fh)
        if isinstance(data, dict) and isinstance(data.get("providers"), dict):
            return data
    except Exception:
        pass
    return {"fetched_at": None, "providers": {}}


_ACCOUNTS_CACHE = "provider_quota_accounts.json"


def _read_accounts_cache() -> dict[str, Any]:
    """Named Claude accounts (claude_accounts.py), written by the same fresh refresh:
    {fetched_at, hide: [built-in slug], providers: {slug: official-shape record + fetched_at}}."""
    try:
        with open(_hermes_home() / _ACCOUNTS_CACHE, encoding="utf-8") as fh:
            data = json.load(fh)
        if isinstance(data, dict) and isinstance(data.get("providers"), dict):
            return data
    except Exception:
        pass
    return {"fetched_at": None, "hide": [], "providers": {}}


def _read_quota_cache() -> dict[str, Any]:
    """The official cache with the named Claude accounts merged in (each account keeps
    its own fetched_at) and the built-in rows those accounts replace marked hidden."""
    official = _read_official_cache()
    accounts = _read_accounts_cache()
    providers = dict(official.get("providers") or {})
    providers.update({slug: rec for slug, rec in accounts["providers"].items() if isinstance(rec, dict)})
    hide = [slug for slug in accounts.get("hide") or () if isinstance(slug, str)]
    return {**official, "providers": providers, "hide": hide, "accounts_fetched_at": accounts.get("fetched_at")}


def _cache_age_seconds(cache: dict[str, Any]) -> float | None:
    ts = cache.get("fetched_at")
    if not ts:
        return None
    try:
        fetched = datetime.fromisoformat(ts)
        if fetched.tzinfo is None:
            fetched = fetched.replace(tzinfo=timezone.utc)
        return (datetime.now(timezone.utc) - fetched).total_seconds()
    except Exception:
        return None


def _refresh_official_cache() -> None:
    """Run the official plugin's sweep in a FRESH subprocess, never in-process.

    The long-lived dashboard process rots: after hours, credential reads that
    work in a fresh interpreter fail in-process (anthropic → no-credentials,
    openrouter → no-data), which is exactly the false-signout class this app
    exists to avoid. A fresh interpreter per sweep sidesteps the rot entirely;
    the plugin's own REFRESH_BUDGET_S bounds the sweep and our timeout backstops
    a wedged child. The interpreter must be the HERMES VENV python (so the
    plugin's imports — hermes_constants, agent.account_usage — resolve): inside
    the dashboard that is sys.executable, but the last-good refresher runs under
    system python3, so probe the known venv locations first."""
    import subprocess
    import sys
    root = _hermes_home() / "plugins" / "quota"
    if not (root / "quota_cache.py").is_file():
        return
    python = next(
        (str(c) for c in (
            Path.home() / ".hermes/hermes-agent/venv/bin/python3",
            Path.home() / ".hermes/hermes-agent/.venv/bin/python3",
        ) if c.is_file()),
        sys.executable,
    )
    env = dict(os.environ)
    env["HERMES_HOME"] = str(_hermes_home())
    code = (
        "import sys; sys.path.insert(0, %r); sys.path.insert(0, %r)\n"
        "from pathlib import Path; import hermes_constants\n"
        "sys.path.insert(0, str(Path(hermes_constants.__file__).resolve().parent))\n"
        "from quota.quota_cache import refresh_quota_cache\n"
        "try:\n"
        "    from quota_metadata_compat import install\n"
        "    install()\n"
        "except Exception:\n"
        "    pass\n"
        "refresh_quota_cache()\n"
        "try:\n"
        "    from claude_accounts import refresh_accounts_cache\n"
        "    refresh_accounts_cache()\n"
        "except Exception:\n"
        "    pass\n"
    ) % (str(root.parent), str(Path(__file__).resolve().parent))
    try:
        subprocess.run(
            [python, "-c", code],
            env=env, timeout=60,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
    except Exception:
        pass


def _next_utc_reset(period: str | None, now: datetime | None = None) -> str | None:
    now = (now or datetime.now(timezone.utc)).astimezone(timezone.utc)
    midnight = now.replace(hour=0, minute=0, second=0, microsecond=0)
    if period == "daily":
        return (midnight + timedelta(days=1)).isoformat()
    if period == "weekly":
        return (midnight + timedelta(days=7 - midnight.weekday())).isoformat()
    if period == "monthly":
        return (midnight.replace(day=1) + timedelta(days=32)).replace(day=1).isoformat()
    return None


_OR_KEY = r"(Key (\d+) \([^)]*\))"
_OR_USD = r"(-?[0-9]+(?:\.[0-9]+)?)"
_OR_NOISE = ("Locally configured credentials", "Management API key listing", "Account membership of other keys")
_OR_SPEND = (("today UTC", "today"), ("this week UTC", "week"), ("this month UTC", "month"))


def _openrouter_view(windows: list[dict[str, Any]], details: list[str]) -> tuple[list[dict[str, Any]], list[str]]:
    keys: dict[str, dict[str, Any]] = {}
    wallet = None
    purchased = None
    rest: list[str] = []
    for line in details:
        if line.startswith(_OR_NOISE):
            continue
        match = re.match(r"Account credits purchased: USD " + _OR_USD, line)
        if match:
            purchased = float(match.group(1))
            continue
        match = re.match(_OR_KEY + r": key cap USD " + _OR_USD, line)
        if match:
            key = keys.setdefault(match.group(1), {"n": match.group(2)})
            key["limit"] = float(match.group(3))
            left = re.search(r"; remaining USD " + _OR_USD, line)
            if left:
                key["left"] = float(left.group(1))
            reset = re.search(r"; resets (daily|weekly|monthly)\b", line)
            key["reset"] = reset.group(1) if reset else None
            continue
        match = re.match(_OR_KEY + r": no key-specific cap", line)
        if match:
            keys.setdefault(match.group(1), {"n": match.group(2)})["uncapped"] = True
            continue
        match = re.match(r"Account wallet via " + _OR_KEY + r": USD " + _OR_USD + r" remaining", line)
        if match:
            wallet = float(match.group(3))
            continue
        match = re.match(_OR_KEY + r": usage (total|today UTC|this week UTC|this month UTC) USD " + _OR_USD, line)
        if match:
            keys.setdefault(match.group(1), {"n": match.group(2)}).setdefault("usage", {})[match.group(3)] = float(match.group(4))
            continue
        rest.append(line)
    if not keys and wallet is None:
        return windows, details

    single = len(keys) <= 1
    credits: list[dict[str, Any]] = []
    replaced: set[str] = set()
    spend: list[str] = []
    for name, key in keys.items():
        limit, left = key.get("limit"), key.get("left")
        if limit and limit > 0 and left is not None:
            left = max(0.0, left)
            used = max(0.0, min(100.0, (limit - left) / limit * 100.0))
            credits.append({
                "label": "Key credits" if single else f"Key {key['n']} credits",
                "used_percent": used,
                "remaining_percent": 100.0 - used,
                "remaining_amount": left,
                "currency": "USD",
                "resets_at": _next_utc_reset(key.get("reset")),
                "detail": f"${left:.2f} of ${limit:.2f} key limit",
                "warning": used >= 85.0,
                "scope": "api-key",
                "window_id": "api_key_limit" if single else f"api_key_limit:{key['n']}",
            })
            replaced.add(f"{name} quota")
        usage = key.get("usage") or {}
        parts = [f"{label} ${usage[field]:.2f}" for field, label in _OR_SPEND if field in usage]
        if parts:
            spend.append(("Spent " if single else f"Key {key['n']} spent ") + " · ".join(parts))
    if wallet is not None:
        uncapped = single and any(key.get("uncapped") for key in keys.values())
        left = max(0.0, wallet)
        used = max(0.0, min(100.0, (purchased - left) / purchased * 100.0)) if purchased and purchased > 0 else None
        if used is not None:
            detail = f"${left:.2f} of ${purchased:.2f} purchased"
        else:
            detail = "Account balance · key has no spending limit" if uncapped else "Account balance shared by all keys"
        account = {
            "label": "Account credits",
            "used_percent": used,
            "remaining_percent": None if used is None else 100.0 - used,
            "remaining_amount": left,
            "currency": "USD",
            "resets_at": None,
            "detail": detail,
            "warning": wallet <= 0.0 or (used is not None and used >= 85.0),
            "scope": "account",
            "window_id": "account_credits",
        }
        if credits and account["remaining_amount"] < min(w["remaining_amount"] for w in credits):
            credits.insert(0, account)
        else:
            credits.append(account)
    return credits + [w for w in windows if w.get("label") not in replaced], spend + rest


def _adapt_record(slug: str, label: str, rec: dict[str, Any], fetched_at: str | None) -> dict[str, Any]:
    """One official-cache provider record → the menu-bar QuotaPayload provider shape."""
    reason = rec.get("unavailable_reason")
    windows = []
    for w in rec.get("windows") or []:
        used = w.get("used_percent")
        used = None if used is None else max(0.0, min(100.0, float(used)))
        windows.append({
            "label": w.get("label") or "window",
            "used_percent": used,
            "remaining_percent": None if used is None else 100.0 - used,
            "remaining_amount": None,
            "currency": None,
            "resets_at": w.get("reset_at"),
            "detail": None,
            "warning": used is not None and used >= 85.0,
            **{key: w[key] for key in ("window_seconds", "scope", "window_id") if key in w},
        })
    details = [str(d) for d in (rec.get("details") or [])]
    if slug == "openrouter":
        # Same courtesy as before: lift the credits balance into a window row.
        balance = None
        for line in details:
            match = re.search(r"Credits balance:\s*\$([0-9]+(?:\.[0-9]+)?)", line)
            if match:
                balance = float(match.group(1))
                break
        if balance is not None:
            details = [d for d in details if not d.startswith("Credits balance:")]
            windows.insert(0, {
                "label": "Account credits",
                "used_percent": None,
                "remaining_percent": None,
                "remaining_amount": balance,
                "currency": "USD",
                "resets_at": None,
                "detail": f"${balance:.2f} available",
                "warning": balance <= 0.0,
            })
        windows, details = _openrouter_view(windows, details)
    if reason in _AUTH_REASONS:
        status = "authentication_required"
        message = f"Sign in to {label} on the gateway."
    elif reason:
        status = "unavailable"
        message = f"{label} usage is unavailable ({reason}) — try again shortly."
    else:
        status = "ok" if windows else "unavailable"
        message = None if windows else f"{label} reported no usage windows."
    return {
        "provider": slug,
        "label": label,
        "status": status,
        "source": "quota plugin cache",
        "plan": rec.get("plan"),
        "fetched_at": fetched_at,
        "windows": windows,
        "details": details,
        "message": message,
    }


def _provider(provider: str, label: str, cache: dict[str, Any]) -> dict[str, Any]:
    rec = cache.get("providers", {}).get(provider)
    if isinstance(rec, dict):
        result = _adapt_record(provider, label, rec, rec.get("fetched_at") or cache.get("fetched_at"))
        if rec.get("account"):
            result["source"] = "account usage"
            result["family"] = rec.get("family")
    else:
        result = {
            "provider": provider,
            "label": label,
            "status": "unavailable",
            "source": None,
            "plan": None,
            "fetched_at": None,
            "windows": [],
            "details": [],
            "message": f"{label} has no reading yet — run `hermes quota refresh` on the gateway.",
        }
    # A good reading refreshes the last-good cache; a bad one is masked by a recent
    # last-good so a transient failure never blanks a provider that has quota.
    if result.get("status") == "ok" and result.get("windows"):
        _record_last_good(provider, result)
        return result
    cached = _fresh_last_good(provider)
    if cached is not None:
        return cached
    return result


def _record_last_good(provider: str, snapshot: dict[str, Any]) -> None:
    _last_good[provider] = snapshot
    _last_good_at[provider] = time.monotonic()
    _last_good_wall[provider] = time.time()
    # Mirror to disk (wall-clock stamped) so it survives a restart and can be
    # shared with other reader processes.
    try:
        disk = _read_last_good_file()
        disk[provider] = {"at": time.time(), "snapshot": snapshot}
        tmp = _LAST_GOOD_PATH + ".tmp"
        with open(tmp, "w") as fh:
            json.dump(disk, fh)
        os.replace(tmp, _LAST_GOOD_PATH)
    except Exception:
        pass


def _read_last_good_file() -> dict[str, Any]:
    try:
        with open(_LAST_GOOD_PATH) as fh:
            data = json.load(fh)
            return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _fresh_last_good(provider: str) -> dict[str, Any] | None:
    # Two sources of a last-good reading, both wall-clock stamped so they can be
    # compared across processes: this process's own in-process reading, and the
    # on-disk mirror another reader may keep current. Return the NEWER of the two
    # within TTL — critically, NOT "in-process first": a wedged process's stale
    # in-process reading must not shadow a fresh disk reading.
    now = time.time()
    in_proc = _last_good.get(provider)
    in_proc_wall = _last_good_wall.get(provider, 0.0)
    in_proc_fresh = bool(in_proc) and (now - in_proc_wall) < _LAST_GOOD_TTL

    disk_snapshot = None
    disk_wall = 0.0
    entry = _read_last_good_file().get(provider)
    if isinstance(entry, dict):
        stamped = entry.get("at", 0)
        snapshot = entry.get("snapshot")
        if isinstance(stamped, (int, float)) and (now - stamped) < _LAST_GOOD_TTL and isinstance(snapshot, dict):
            disk_snapshot = snapshot
            disk_wall = float(stamped)

    if in_proc_fresh and (disk_snapshot is None or in_proc_wall >= disk_wall):
        return in_proc
    if disk_snapshot is not None:
        return disk_snapshot
    return in_proc if in_proc_fresh else None


def _load(refresh: bool) -> dict[str, Any]:
    global _cache, _cache_at
    now = time.monotonic()
    with _lock:
        # Serve the cache for a normal (non-refresh) read within the cache window.
        if not refresh and _cache is not None and now - _cache_at < CACHE_SECONDS:
            return _cache
        # A forced refresh (?refresh=true) still honours a MINIMUM interval: the
        # menu-bar reader requests refresh on every poll, and each real refresh
        # runs the plugin's provider sweep (live upstream usage calls). Anthropic's
        # usage API rate-limits that quickly, so refreshing faster than the
        # upstream tolerates is what BLANKS the quota. Below the floor a forced
        # refresh returns the last payload instead of hammering upstream.
        if _cache is not None and now - _cache_at < _MIN_REFRESH_SECONDS:
            return _cache
        official = _read_quota_cache()
        ages = (_cache_age_seconds(official),
                _cache_age_seconds({"fetched_at": official.get("accounts_fetched_at")}))
        # Re-sweep when either cache is stale (or a refresh was asked and it is older
        # than the refresh floor); the plugin's own budget bounds it.
        if any(age is None or age > CACHE_SECONDS or (refresh and age > _MIN_REFRESH_SECONDS) for age in ages):
            _refresh_official_cache()
            official = _read_quota_cache()
        configured = _configured_providers(official)
        providers = [_provider(slug, label, official) for slug, label in configured]
        _cache = {
            # broker identifies the gateway host these quotas belong to, so a
            # client can tell which gateway it's linked to.
            "broker": socket.gethostname(),
            "generated_at": datetime.now(timezone.utc).isoformat(),
            "cache_seconds": CACHE_SECONDS,
            "providers": providers,
        }
        _cache_at = time.monotonic()
        return _cache


@router.get("/quotas")
def quotas(refresh: Annotated[bool, Query()] = False) -> dict[str, Any]:
    return _load(refresh)


# --- Live sessions ---
# Reports the turns RUNNING right now so the menu-bar pet can light a per-provider
# session indicator — including work the gateway REST never marks is_active,
# notably tui_gateway turns. Runs ON the gateway host, so it reads the gateway
# LOGS (gui.log turn lifecycle + agent.log model/provider) and the active-sessions
# REGISTRY (desktop-surface leases). It NEVER touches the session DB or web_server
# internals (that gets a plugin auto-disabled), so it stays enabled. Each live
# turn carries its model so the client colours it by provider (a "vendor/model"
# slug is OpenRouter, claude-* is Claude, gpt-*/codex is Codex).
_ACTIVITY_MAX_AGE = 900.0            # a turn that logs nothing for this long (s) is dead
_RE_LOG_TS = re.compile(r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})(?:,(\d{3}))?")
_RE_TUI_START = re.compile(r"tui prompt accepted:.*agent_session_id=(\S+)")
_RE_TUI_END = re.compile(r"tui turn (?:finished|failed|cancell?ed|aborted|error):.*agent_session_id=(\S+)")
# Agent lines carry their session: "<date> <time> INFO [<session>] <logger>: <message>".
_RE_SESSION_LINE = re.compile(r"^\d{4}-\S+ \S+ [A-Z]+ \[([^\]\s]+)\] (.*)")
# A turn opens with "conversation turn: session=X" and closes with "Turn ended: ...
# session=X", or with the error that stopped it. Its opening line and every API call name
# the model and provider in use. Only the agent's own message counts: the same words
# quoted further in (a chat about these logs, a tool's output) are not an event.
_RE_TURN_EVENT = re.compile(
    r"(?:agent\.[\w.]+|run_agent): (?:\[[^\]\s]*\] )?(?:"
    r"(?P<start>conversation turn: session=)|(?P<call>API call #\d+: )|(?P<end>Turn ended: )"
    r"|(?P<failed>(?:API call failed|Invalid API response) after \d+ retries|Non-retryable client error: )"
    r"|(?P<reviewed>Background review complete: ))")
_RE_ROUTE = re.compile(r"\bmodel=(?P<model>\S+)\s+provider=(?P<provider>\S+)")
_RE_FAILED_ROUTE = re.compile(r"\| provider=(?P<provider>\S+) model=(?P<model>\S+) msgs=")
# A turn forked from a session (a background review, a side question) ends its lines with this.
_RE_ORIGIN = re.compile(r" origin=(\w+)$")
# "approval.gate: Approval prompt handed to gateway notifier (request_id=R, session=K, ...)",
# then "Approval wait ended (..., request_id=R, session=K)" once it's answered or times out.
# K is the session, or a chat's key that ends in it.
_RE_APPROVAL = re.compile(
    r"^\d{4}-\S+ \S+ [A-Z]+ (?:\[[^\]\s]+\] )?approval\.\w+: Approval (?P<event>prompt handed|wait ended) "
    r".*\brequest_id=(?P<id>[^,\s)]+), session=(?P<key>[^,\s)]+)")
# Logged in place of a provider's name: none is set, or the turn mixes several models.
_UNNAMED = {"unknown", "none", "moa"}


def _hermes_home() -> Path:
    for mod in ("agent.paths", "hermes_cli.paths", "agent.config"):
        try:
            m = __import__(mod, fromlist=["get_hermes_home"])
            return Path(m.get_hermes_home())
        except Exception:
            continue
    return Path.home() / ".hermes"


def _tail_text(path: Path, max_bytes: int = 262144) -> str:
    try:
        size = path.stat().st_size
        with path.open("rb") as fh:
            if size > max_bytes:
                fh.seek(size - max_bytes)
            return fh.read().decode("utf-8", "replace")
    except Exception:
        return ""


def _log_dirs(home: Path) -> list[Path]:
    # The default profile logs to ~/.hermes/logs; each named profile (e.g. a
    # channel/ACP BOT running under `helper`) has its own ~/.hermes/profiles/<p>/logs.
    dirs = [home / "logs"]
    try:
        dirs += sorted((home / "profiles").glob("*/logs"))
    except Exception:
        pass
    return [d for d in dirs if d.is_dir()]


def _read_log(home: Path, name: str) -> str:
    # Tail `<name>` from the root AND every profile's log dir, so a session running
    # under ANY profile is seen — not just the default profile's root logs. The
    # per-line age filters downstream drop stale profiles' old lines.
    return "\n".join(_tail_text(d / name) for d in _log_dirs(home))


def _log_ts(line: str) -> float | None:
    m = _RE_LOG_TS.match(line)
    if not m:
        return None
    try:
        # naive local time on THIS host; time.time() below is the same clock, so
        # the freshness delta is self-consistent regardless of the host's TZ.
        return datetime.strptime(m.group(1), "%Y-%m-%d %H:%M:%S").timestamp() + int(m.group(2) or 0) / 1000
    except Exception:
        return None


def _active_tui_sessions(home: Path, now: float) -> dict[str, dict[str, Any]]:
    state: dict[str, tuple[float, str]] = {}
    for line in _read_log(home, "gui.log").splitlines():
        ts = _log_ts(line)
        if ts is None or now - ts > _ACTIVITY_MAX_AGE:
            continue
        m = _RE_TUI_START.search(line)
        if m:
            state[m.group(1)] = (ts, "start")
            continue
        m = _RE_TUI_END.search(line)
        if m:
            state[m.group(1)] = (ts, "end")
    return {
        sid: {"started_at": ts, "surface": "tui"}
        for sid, (ts, kind) in state.items()
        if kind == "start"
    }


_FIRST_READ = 4 * 1024 * 1024        # reaches the start of a long turn in a busy log
_FORGET_AFTER = 86400.0              # a session not heard from for a day is dropped (s)


def _route(message: str, pattern: re.Pattern[str] = _RE_ROUTE) -> tuple[str, str] | None:
    m = pattern.search(message)
    return (m["model"], "" if m["provider"] in _UNNAMED else m["provider"]) if m else None


class _SessionTurns:
    """The turns one session has open: its own, and any forked from it. A fork logs under
    the same session, after that turn or beside it and often on another provider, so it
    must neither recolour the session's own turn nor end it.
    """

    def __init__(self) -> None:
        self.seen = self.began = ""
        self.running = self.subagent = False
        self.route = ("", "")                                    # model, provider
        self.forks: dict[str, tuple[str, tuple[str, str]]] = {}  # origin -> (began, route)
        self.approvals: set[str] = set()                         # prompts nobody has answered yet

    def log(self, kind: str, message: str, at: str) -> None:
        origin = _RE_ORIGIN.search(message)
        if kind == "start":
            fields = message.partition(" msg=")[0]               # what follows is the chat's text
            route = _route(fields) or ("", "")
            if origin:
                self.forks[origin.group(1)] = (at, route)
            else:
                self.running, self.began, self.route = True, at, route
                self.subagent = "platform=subagent" in fields
                self.approvals.clear()
        elif kind == "call":
            route = _route(message)
            if route is None:
                return
            fork = self._fork_on(route)
            if not self.forks or (self.running and (fork is None or route == self.route)):
                if not self.running:                             # it began before the first read
                    self.running, self.began = True, at
                self.route = route
            else:
                fork = fork or next(reversed(self.forks))
                self.forks[fork] = (self.forks[fork][0], route)
        elif kind == "end":
            if origin:
                self.forks.pop(origin.group(1), None)
            else:
                self.running = False
        elif kind == "reviewed":                                 # logged even when the review failed
            self.forks.pop("background_review", None)
        elif kind == "failed":
            # An error may name no route, or one a fork fell back to. If it could be a fork's
            # it's taken for one: a turn wrongly kept is dropped once its session goes quiet,
            # but one wrongly ended would go dark while it runs.
            route = _route(message, _RE_FAILED_ROUTE)
            fork = self._fork_on(route)
            if self.forks and (fork or not self.running or route != self.route):
                del self.forks[fork or next(reversed(self.forks))]
            else:
                self.running = False

    def _fork_on(self, route: tuple[str, str] | None) -> str | None:
        return next((origin for origin, (_, used) in self.forks.items() if used == route), None)

    def current(self) -> dict[str, Any]:
        """What the session shows (its own turn first) and what else runs `beside` it."""
        turns = ([(self.began, self.route)] if self.running else []) + list(self.forks.values())
        began, (model, provider) = turns[0] if turns else (self.began, self.route)
        return {"running": bool(turns), "started_at": began, "seen": self.seen, "subagent": self.subagent,
                "model": model, "provider": provider, "beside": turns[1:],
                "needs_permission": self.running and bool(self.approvals)}


class _AgentLog:
    """Follows one agent.log across polls: which sessions are mid-turn, and on which
    model and provider.

    This catches turns the tui + lease paths miss — background / skill-review turns that
    run AFTER a tui turn is marked finished, and bot/cli turns that hold no desktop
    lease — and keeps a session lit through long reasoning/tool gaps between API calls.
    Reading only what was appended keeps a turn known for as long as it runs: its opening
    line soon scrolls out of any fixed-size tail.
    """

    def __init__(self) -> None:
        self.lock = Lock()
        self.inode = self.offset = 0
        self.sessions: dict[str, _SessionTurns] = {}

    def follow(self, path: Path) -> dict[str, dict[str, Any]]:
        with self.lock:
            stat = path.stat()
            if not self.inode:
                self.offset = max(0, stat.st_size - _FIRST_READ)
            elif stat.st_ino != self.inode:
                rotated = path.with_name(path.name + ".1")
                if rotated.exists() and rotated.stat().st_ino == self.inode:
                    self._read(rotated)          # what was logged just before the rotation
                self.offset = 0
            elif stat.st_size < self.offset:
                self.offset = 0
            self.inode = stat.st_ino
            self._read(path)
            oldest = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(time.time() - _FORGET_AFTER))
            self.sessions = {sid: session for sid, session in self.sessions.items() if session.seen > oldest}
            return {sid: session.current() for sid, session in self.sessions.items()}

    def _read(self, path: Path) -> None:
        with path.open("rb") as fh:
            fh.seek(self.offset)
            chunk = fh.read()
        complete = chunk.rfind(b"\n") + 1        # a half-written line waits for the next poll
        self.offset += complete
        for line in chunk[:complete].decode("utf-8", "replace").splitlines():
            self._feed(line)

    def _feed(self, line: str) -> None:
        approval = _RE_APPROVAL.match(line)
        if approval:
            session = self.sessions.get(approval["key"].rpartition(":")[2])
            if session:
                session.seen = line[:23]
                if approval["event"] == "prompt handed":
                    session.approvals.add(approval["id"])
                else:
                    session.approvals.discard(approval["id"])
            return
        m = _RE_SESSION_LINE.match(line)
        if not m:
            return
        sid, message = m.groups()
        event = _RE_TURN_EVENT.match(message)
        kind = event.lastgroup if event else ""
        session = self.sessions.get(sid)
        if session is None:
            # An API call from a session we never saw open: its turn predates the first read.
            if kind not in ("start", "call"):
                return
            session = self.sessions[sid] = _SessionTurns()
        session.seen = line[:23]
        if kind:
            session.log(kind, message, line[:23])
            if session.subagent and not session.running:
                del self.sessions[sid]


_agent_logs: dict[Path, _AgentLog] = {}


def _agent_turns(home: Path) -> dict[str, dict[str, Any]]:
    turns: dict[str, dict[str, Any]] = {}
    for directory in _log_dirs(home):
        path = directory / "agent.log"
        try:
            turns.update(_agent_logs.setdefault(path, _AgentLog()).follow(path))
        except OSError:
            continue
    return turns


def _registry_sessions(home: Path) -> dict[str, dict[str, Any]]:
    out: dict[str, dict[str, Any]] = {}
    regs = [home / "runtime" / "active_sessions.json"]
    try:
        regs += list((home / "profiles").glob("*/runtime/active_sessions.json"))
    except Exception:
        pass
    for reg in regs:
        try:
            data = json.loads(reg.read_text(encoding="utf-8"))
        except Exception:
            continue
        for e in (data.get("entries") if isinstance(data, dict) else data) or []:
            # A gateway holds its lease under the chat's key, not the session's id, and its
            # turns are in the log.
            if str(e.get("surface") or "").startswith("gateway:"):
                continue
            meta = e.get("metadata") if isinstance(e.get("metadata"), dict) else {}
            # `session_id` here is the AGENT session id (what agent.log tags model
            # lines with); `metadata.live_session_id` is the UI session — use the
            # agent id so the model lookup resolves.
            sid = str(e.get("session_id") or meta.get("live_session_id") or "").strip()
            if sid:
                out[sid] = {"started_at": e.get("started_at"), "surface": e.get("surface") or "desktop"}
    return out


# A registry lease counts as "running" only if its session logged activity this
# recently. A desktop lease is held by the always-alive dashboard pid, so the
# gateway never prunes it — it lingers for HOURS after the Desktop chat closed.
# A genuinely running turn writes agent.log every few seconds (reasoning gaps
# aside), so this window drops those stale/phantom leases while keeping live and
# just-finished turns.
_LEASE_ACTIVE_WINDOW = 120.0


def _recent_session_ids(home: Path, sids: set[str], window: float, now: float) -> set[str]:
    if not sids:
        return set()
    recent: set[str] = set()
    for name in ("agent.log", "gui.log"):
        for line in _read_log(home, name).splitlines():
            ts = _log_ts(line)
            if ts is None or now - ts > window:
                continue
            for sid in sids:
                if sid not in recent and sid in line:
                    recent.add(sid)
        if recent == sids:
            break
    return recent


# A webchat bot (helper-chat server.py, :8090) drives `hermes -p <profile> acp`,
# whose turns log to STDERR (discarded by the server), so they NEVER reach
# agent.log or the registry — the log/lease paths above can't see them. Read the
# webchat's own /api/running for its live bot sessions. Best-effort: a no-op if the
# service isn't present. A session names its own provider; the bot→provider map covers
# a webchat that doesn't report one.
_WEBCHAT_URL = "http://127.0.0.1:8090/api/running"
_WEBCHAT_KEY_FILE = Path.home() / ".hermes" / "helper-chat" / ".key"
_BOT_PROVIDER = {"helper": "openrouter", "carto": "anthropic", "default": "anthropic"}


_webchat_seen: dict[str, dict[str, Any]] = {}   # sid -> {"t": last_seen, "provider": …}
_WEBCHAT_HOLD = 8.0   # keep a bot dot lit briefly after its (often quick) turn ends


def _webchat_bot_sessions() -> list[dict[str, Any]]:
    now = time.time()
    try:
        key = _WEBCHAT_KEY_FILE.read_text(encoding="utf-8").strip()
        if key:
            req = urllib.request.Request(_WEBCHAT_URL, headers={"X-Helper-Key": key})
            with urllib.request.urlopen(req, timeout=1.5) as r:
                data = json.loads(r.read().decode("utf-8", "replace"))
            for s in data.get("sessions") or []:
                # It lists every surface's turns; all but its own bots' are in the log.
                if "web" not in (s.get("workingReasons") or ["web"]):
                    continue
                sid = str(s.get("id") or "").strip()
                if sid:
                    prov = s.get("provider") or _BOT_PROVIDER.get(
                        str(s.get("profile") or s.get("bot") or "default"), "anthropic")
                    _webchat_seen[sid] = {"t": now, "provider": prov, "model": s.get("model") or ""}
    except Exception:
        pass
    # A short HOLD so a brief (fast GLM) turn stays visible a few seconds after it
    # clears from /api/running, instead of flashing by unnoticed.
    out: list[dict[str, Any]] = []
    for sid, info in list(_webchat_seen.items()):
        if now - info["t"] > _WEBCHAT_HOLD:
            del _webchat_seen[sid]
            continue
        out.append({
            "session_id": sid,
            "surface": "webchat",
            "started_at": None,
            "model": info["model"],
            "provider": info["provider"],
            "models": [info["model"]] if info["model"] else [],
            "is_active": True,
        })
    return out


@router.get("/activity")
def activity() -> dict[str, Any]:
    now = time.time()
    home = _hermes_home()
    # In-flight tui turns (latest gui.log event is a prompt-accepted, not a
    # turn-finished) are running by definition.
    tui = _active_tui_sessions(home, now)
    # Sessions mid-turn per agent.log — catches background/skill-review turns (and
    # bot/cli turns) that aren't tui turns and may hold no lease.
    turns = _agent_turns(home)
    active: dict[str, dict[str, Any]] = dict(tui)
    # Work behind a session: a delegated subagent, or a review beside the session's own
    # turn. It isn't a session of its own, but it outlives its parent's turn and may use
    # another provider, so it's listed apart.
    background: list[dict[str, Any]] = []
    for sid, turn in turns.items():
        if not turn["running"] or now - (_log_ts(turn["seen"]) or 0) > _ACTIVITY_MAX_AGE:
            continue
        behind = turn["beside"]
        if turn["subagent"]:
            behind = [(turn["started_at"], (turn["model"], turn["provider"])), *behind]
        else:
            active.setdefault(sid, {"started_at": _log_ts(turn["started_at"]), "surface": "agent"})
        background += [{"session_id": sid, "started_at": _log_ts(began), "model": model, "provider": provider}
                       for began, (model, provider) in behind]
    # Desktop leases are candidates — but only "running" with RECENT log activity, and
    # never once the log shows their turn ended: a lease outlives the turn that took it.
    leases = _registry_sessions(home)
    lease_recent = _recent_session_ids(home, set(leases) - set(active) - set(turns), _LEASE_ACTIVE_WINDOW, now)
    for sid, info in leases.items():
        if sid in active or sid in lease_recent:
            active.setdefault(sid, info)
    # A chat can be busy without a turn of its own, with a subagent it left running. The
    # session store only has the first provider such a chat was billed to, the log its last.
    last_provider = {sid: turn["provider"] for sid, turn in turns.items()
                     if turn["provider"] and not turn["subagent"] and sid not in active}
    out = []
    for sid, info in active.items():
        turn = turns.get(sid, {})
        model = turn.get("model", "")
        out.append({
            "session_id": sid,
            "surface": info.get("surface"),
            "started_at": info.get("started_at"),
            # The model and provider of the session's latest call: what it runs on NOW,
            # after any fallback or switch.
            "model": model,
            "provider": turn.get("provider", ""),
            "models": [model] if model else [],
            "is_active": True,
            "needs_permission": turn.get("needs_permission", False),
            "last_log_at": _log_ts(turn.get("seen", "")),
        })
    # Merge webchat bot sessions (ACP turns that never hit agent.log), deduped.
    seen = {o["session_id"] for o in out}
    for s in _webchat_bot_sessions():
        if s["session_id"] not in seen:
            out.append(s)
            seen.add(s["session_id"])
    return {"broker": socket.gethostname(), "sessions": out, "background": background, "last_provider": last_provider}


# --- Pets: expose the pets installed ON THIS GATEWAY so a remote client (e.g.
# the menu-bar app) can list and fetch pets that were downloaded here, since a
# remote Hermes Desktop downloads pets to the gateway, not the client. ---
def _pets_dirs() -> list[Path]:
    # Mirror ONLY the profile the gateway serves (get_hermes_home()/pets — the
    # dashboard's profile), which is exactly the pets the remote Hermes Desktop's
    # pet.install / pet.remove RPCs operate on. Scanning other profiles would
    # surface pets the Desktop can't manage, so a delete there would never
    # reflect in the menu (that was the "deleted pet still showing" bug).
    try:
        from agent.pet.store import pets_dir
        return [pets_dir()]
    except Exception:
        return [Path.home() / ".hermes" / "pets"]


def _installed_pets() -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    seen: set[str] = set()
    for base in _pets_dirs():
        try:
            children = sorted(base.iterdir())
        except Exception:
            continue
        for directory in children:
            if not directory.is_dir() or directory.name.startswith("."):
                continue
            meta_path = directory / "pet.json"
            if not meta_path.exists():
                continue
            try:
                meta = json.loads(meta_path.read_text())
            except Exception:
                continue
            pet_id = meta.get("id", directory.name)
            if pet_id in seen:
                continue
            sheet = directory / (meta.get("spritesheetPath") or "spritesheet.webp")
            if not sheet.exists():
                continue
            seen.add(pet_id)
            out.append({
                "id": pet_id,
                "displayName": meta.get("displayName", directory.name),
                "spritesheetPath": sheet.name,
                "path": sheet,
            })
    return out


@router.get("/pets")
def pets() -> dict[str, Any]:
    return {"pets": [{"id": p["id"], "displayName": p["displayName"],
                      "spritesheetPath": p["spritesheetPath"]} for p in _installed_pets()]}


@router.get("/pets/{pet_id}/spritesheet")
def pet_spritesheet(pet_id: str) -> Response:
    for pet in _installed_pets():
        if pet["id"] == pet_id:
            path: Path = pet["path"]
            media = "image/webp" if path.suffix.lower() == ".webp" else "image/png"
            return Response(content=path.read_bytes(), media_type=media)
    return Response(status_code=404)
