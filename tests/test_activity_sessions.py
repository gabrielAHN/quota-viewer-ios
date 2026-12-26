"""The gateway plugin's /activity: which sessions are mid-turn, and on which provider."""
import importlib.util
import json
import sys
import tempfile
import time
import types
import unittest
from datetime import datetime
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
OPUS, HAIKU = "claude-opus-5-6[1m]", "claude-haiku-5-5"
WORK, HOME = "claude-work", "claude-home"          # two accounts of one vendor
CHAT = "local-" + "3f" * 32
REVIEW = " origin=background_review"
REVIEWED = "agent.background_review: Background review complete: thread=bg-review calls=3 result=none"


def load_plugin():
    """The real module; only FastAPI's decorators are stubbed, so no server is needed."""
    class Router:
        def get(self, *args, **kwargs):
            return lambda function: function

    fastapi = types.ModuleType("fastapi")
    fastapi.APIRouter, fastapi.Query, fastapi.Response = Router, lambda *a, **k: None, object
    spec = importlib.util.spec_from_file_location("provider_quota_activity", ROOT / "dashboard/plugin_api.py")
    module = importlib.util.module_from_spec(spec)
    with patch.dict(sys.modules, {"fastapi": fastapi}):
        spec.loader.exec_module(module)
    return module


class ActivitySessionsTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.plugin = load_plugin()
        self.webchat = []
        for name, value in (("_hermes_home", lambda: self.home),
                            ("_webchat_bot_sessions", lambda: list(self.webchat))):
            patcher = patch.object(self.plugin, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def log(self, *events, profile="coder"):
        """Append (seconds ago, session, message) the way the gateway writes agent.log."""
        path = self.home / "profiles" / profile / "logs" / "agent.log"
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a") as fh:
            for ago, sid, message in events:
                stamp = datetime.fromtimestamp(time.time() - ago)
                fh.write(f"{stamp:%Y-%m-%d %H:%M:%S},{stamp.microsecond // 1000:03d} INFO {f'[{sid}] ' if sid else ''}{message}\n")
        return path

    @staticmethod
    def turn(sid, provider, model=OPUS, platform="desktop", msg="hi"):
        return (f"agent.turn_context: conversation turn: session={sid} model={model} "
                f"provider={provider} platform={platform} history=4 msg={msg!r}")

    @staticmethod
    def call(provider, model=OPUS, n=1):
        return f"agent.conversation_loop: API call #{n}: model={model} provider={provider} in=9 out=9 total=18"

    @staticmethod
    def ended(sid, extra=""):
        return f"agent.conversation_loop: Turn ended: reason=text_response(finish_reason=stop) model=x session={sid}{extra}"

    @staticmethod
    def failed(provider, model=OPUS):
        return ("agent.conversation_loop: API call failed after 3 retries. HTTP 429: You've hit your limit"
                f" | provider={provider} model={model} msgs=2 tokens=~6,468")

    def sessions(self):
        return {s["session_id"]: s for s in self.plugin.activity()["sessions"]}

    def running(self):
        """(provider of each session, provider of each turn running behind one)."""
        activity = self.plugin.activity()
        return ({s["session_id"]: s["provider"] for s in activity["sessions"]},
                [b["provider"] for b in activity["background"]])

    def test_a_new_turn_reports_its_provider_before_the_first_reply(self):
        self.log((2, CHAT, self.turn(CHAT, WORK)))
        session = self.sessions()[CHAT]
        self.assertEqual((session["provider"], session["model"]), (WORK, OPUS))
        self.assertTrue(session["is_active"])

    def test_the_latest_call_names_the_provider_after_a_failover_and_back(self):
        self.log((60, CHAT, self.turn(CHAT, HOME)), (50, CHAT, self.call(HOME)),
                 (30, CHAT, self.call(WORK, n=2)))
        self.assertEqual(self.sessions()[CHAT]["provider"], WORK)
        self.log((5, CHAT, self.call(HOME, n=3)))
        self.assertEqual(self.sessions()[CHAT]["provider"], HOME)

    def test_a_turn_starting_the_second_another_ends_is_running(self):
        # A new message supersedes the background review: both lines share one timestamp.
        self.log((9, CHAT, self.turn(CHAT, HOME, HAIKU) + REVIEW),
                 (3, CHAT, self.ended(CHAT, REVIEW)),
                 (3, CHAT, self.turn(CHAT, WORK)))
        self.assertEqual(self.sessions()[CHAT]["provider"], WORK)

    def test_a_long_turn_in_a_busy_log_stays_running(self):
        other = "20260101_000000_abc123"
        self.log((3000, CHAT, self.turn(CHAT, WORK)))
        filler = "tools.terminal: " + "x" * 400
        self.log(*[(1500, other, filler)] * 1500)
        self.log((20, CHAT, self.call(WORK, n=90)))
        self.assertEqual(self.sessions()[CHAT]["provider"], WORK)

    def test_finished_silent_and_subagent_turns_are_not_sessions(self):
        self.log((40, "done", self.turn("done", WORK)), (5, "done", self.ended("done")),
                 (2, "done", "run_agent: OpenAI client closed (cache_evict)"),
                 (4000, "crashed", self.turn("crashed", WORK)),
                 (30, "child", self.turn("child", WORK, platform="subagent")),
                 (10, "child", self.call(WORK)))
        registry = self.home / "runtime" / "active_sessions.json"
        registry.parent.mkdir(parents=True)
        registry.write_text(json.dumps({"entries": [{"session_id": "done", "surface": "desktop"}]}))
        self.assertEqual(self.sessions(), {})

    def test_a_finished_chat_names_the_provider_it_last_used(self):
        # A subagent it left running keeps the chat active in the gateway after its own turn.
        self.log((60, CHAT, self.turn(CHAT, HOME)), (50, CHAT, self.call(WORK, n=2)))
        self.assertEqual(self.plugin.activity()["last_provider"], {})
        self.log((40, "child", self.turn("child", "openrouter", platform="subagent")), (30, CHAT, self.ended(CHAT)))
        activity = self.plugin.activity()
        self.assertEqual((activity["sessions"], activity["last_provider"]), ([], {CHAT: WORK}))

    def test_a_gateways_lease_is_not_a_second_session(self):
        # It's held under the chat's key, which the log only mentions.
        key = "agent:coder:local:dm:" + CHAT
        self.log((9, CHAT, self.turn(CHAT, WORK)), (5, None, f"gateway.run: response ready: platform=local session={key}"))
        registry = self.home / "profiles/coder/runtime/active_sessions.json"
        registry.parent.mkdir(parents=True)
        registry.write_text(json.dumps({"entries": [{"session_id": key, "surface": "gateway:local", "started_at": time.time()}]}))
        self.assertEqual(self.running(), ({CHAT: WORK}, []))

    def test_a_turn_is_followed_across_polls_and_log_rotation(self):
        path = self.log((20, CHAT, self.turn(CHAT, WORK)))
        self.assertIn(CHAT, self.sessions())
        path.rename(path.with_suffix(".log.1"))
        self.log((8, CHAT, self.call(HOME, n=2)))
        self.assertEqual(self.sessions()[CHAT]["provider"], HOME)
        self.log((1, CHAT, self.ended(CHAT)))
        self.assertEqual(self.sessions(), {})

    def test_a_session_not_heard_from_for_a_day_is_forgotten(self):
        path = self.log((90000, "old", self.turn("old", WORK)), (89000, "old", self.ended("old")),
                        (90000, "killed", self.turn("killed", WORK)),
                        (20, CHAT, self.turn(CHAT, WORK)))
        self.assertEqual(list(self.sessions()), [CHAT])
        self.assertEqual(list(self.plugin._agent_logs[path].sessions), [CHAT])

    def test_a_review_beside_a_turn_neither_recolours_nor_ends_it(self):
        self.log((60, CHAT, self.turn(CHAT, WORK)), (50, CHAT, self.ended(CHAT)),
                 (49, CHAT, self.turn(CHAT, HOME, HAIKU) + REVIEW), (48, CHAT, self.turn(CHAT, WORK)),
                 (40, CHAT, self.call(WORK)), (30, CHAT, self.call(HOME, HAIKU)))
        self.assertEqual(self.running(), ({CHAT: WORK}, [HOME]))
        self.log((20, CHAT, self.ended(CHAT, REVIEW)), (20, CHAT, REVIEWED))
        self.assertEqual(self.running(), ({CHAT: WORK}, []))

    def test_a_failed_review_leaves_the_turn_beside_it_running(self):
        for provider, model, error in ((HOME, HAIKU, self.failed(HOME, HAIKU)),
                                       (WORK, OPUS, self.failed(WORK)),              # the turn's own route
                                       (HOME, HAIKU, self.failed("openrouter")),     # where it fell back to
                                       (HOME, HAIKU, "agent.conversation_loop: Non-retryable client error: Error code: 401")):
            with self.subTest(error):
                self.log((49, CHAT, self.turn(CHAT, provider, model) + REVIEW), (48, CHAT, self.turn(CHAT, WORK)))
                self.assertEqual(self.running(), ({CHAT: WORK}, [provider]))
                self.log((20, CHAT, error))
                self.assertEqual(self.running(), ({CHAT: WORK}, []))
                self.log((20, CHAT, REVIEWED), (10, CHAT, self.ended(CHAT)))
                self.assertEqual(self.running(), ({}, []))

    def test_a_turn_that_fails_beside_a_review_is_over(self):
        self.log((49, CHAT, self.turn(CHAT, HOME, HAIKU) + REVIEW), (48, CHAT, self.turn(CHAT, WORK)),
                 (20, CHAT, self.failed(WORK)))
        self.assertEqual(self.running(), ({CHAT: HOME}, []))

    def test_a_side_question_that_fails_on_its_own_is_over(self):
        self.log((60, CHAT, self.turn(CHAT, WORK)), (50, CHAT, self.ended(CHAT)),
                 (40, CHAT, self.turn(CHAT, WORK) + " origin=side_question"))
        self.assertEqual(self.running(), ({CHAT: WORK}, []))
        self.log((30, CHAT, "agent.conversation_loop: Invalid API response after 3 retries."))
        self.assertEqual(self.running(), ({}, []))

    def test_a_review_that_outlives_its_turn_shows_on_its_own_provider(self):
        self.log((60, CHAT, self.turn(CHAT, WORK)), (50, CHAT, self.ended(CHAT)),
                 (49, CHAT, self.turn(CHAT, HOME, HAIKU) + REVIEW))
        self.assertEqual(self.running(), ({CHAT: HOME}, []))
        self.log((30, CHAT, self.call("openrouter", "z-ai/glm-5")))       # fell back
        self.assertEqual(self.running(), ({CHAT: "openrouter"}, []))
        self.log((9, CHAT, REVIEWED))                                     # a superseded one logs no other end
        self.assertEqual(self.running(), ({}, []))

    def test_a_turn_stopped_by_an_error_is_over(self):
        for error in (self.failed(WORK), self.failed("openrouter"),
                      "agent.conversation_loop: Invalid API response after 3 retries.",
                      "agent.conversation_loop: Non-retryable client error: Error code: 401"):
            with self.subTest(error):
                self.log((60, CHAT, self.turn(CHAT, WORK)))
                self.assertEqual(self.running(), ({CHAT: WORK}, []))
                self.log((50, CHAT, error))
                self.assertEqual(self.running(), ({}, []))

    def test_a_subagent_is_listed_behind_a_session_until_it_ends(self):
        self.log((60, CHAT, self.turn(CHAT, WORK)), (50, "child", self.turn("child", "openrouter", platform="subagent")),
                 (40, CHAT, self.ended(CHAT)))
        self.assertEqual(self.running(), ({}, ["openrouter"]))
        self.log((9, "child", "agent.conversation_loop: [subagent-0] API call failed after 3 retries. x"
                              " | provider=openrouter model=z-ai/glm-5 msgs=2 tokens=~9"))
        self.assertEqual(self.running(), ({}, []))

    def test_a_turn_held_for_approval_says_so_until_it_is_answered(self):
        asked = "approval.gate: Approval prompt handed to gateway notifier (request_id=%s, session=%s, surface=gateway)"
        ended = "approval.gate: Approval wait ended (state=set, resolved=True, choice=once, request_id=%s, session=%s)"
        key = "agent:coder:local:dm:" + CHAT                      # or, on other surfaces, just the session's id

        def held():
            return [sid for sid, session in self.sessions().items() if session["needs_permission"]]
        self.log((60, CHAT, self.turn(CHAT, WORK)), (60, "other", self.turn("other", HOME)),
                 (50, None, asked % ("r1", key)), (50, None, asked % ("r2", key)))
        self.assertEqual(held(), [CHAT])
        self.log((40, None, ended % ("r1", key)))
        self.assertEqual(held(), [CHAT])
        self.log((30, None, ended % ("r2", key)))
        self.assertEqual((held(), len(self.sessions())), ([], 2))
        self.log((20, None, asked % ("r3", "other")))
        self.assertEqual(held(), ["other"])
        self.log((10, "other", self.turn("other", HOME)))         # the gateway restarted during the wait
        self.assertEqual(held(), [])

    def test_a_session_says_when_it_last_logged(self):
        self.log((60, CHAT, self.turn(CHAT, WORK)), (5, CHAT, "agent.tool_executor: tool clarify completed (9.00s, 4 chars)"))
        self.assertAlmostEqual(self.sessions()[CHAT]["last_log_at"], time.time() - 5, delta=0.5)

    def test_log_lines_quoted_in_a_chat_are_not_events(self):
        quoted = "API call #3: model=x provider=y platform=subagent Turn ended: x origin=background_review"
        self.log((60, CHAT, self.turn(CHAT, WORK, msg=quoted)), (50, CHAT, "agent.tool_executor: tool failed: " + quoted),
                 (40, CHAT, "tools.terminal: conversation turn: session=x model=x provider=y"))
        self.assertEqual(self.running(), ({CHAT: WORK}, []))

    def test_a_turn_without_a_named_provider_does_not_invent_one(self):
        self.log((9, "custom", self.turn("custom", "unknown", "llama")), (9, "mixture", self.turn("mixture", "moa", "default")))
        self.assertEqual(self.running(), ({"custom": "", "mixture": ""}, []))

    def test_a_turn_says_when_it_began_to_the_millisecond(self):
        began = time.time() - 9
        self.log((9, CHAT, self.turn(CHAT, WORK)), (5, CHAT, self.call(WORK)))
        self.assertAlmostEqual(self.sessions()[CHAT]["started_at"], began, delta=0.1)
        self.assertAlmostEqual(self.plugin._log_ts("2026-01-02 03:04:05,678 INFO x") % 1, 0.678, places=3)


class WebchatSessionsTests(unittest.TestCase):
    def test_only_its_own_bots_sessions_are_listed_on_their_real_provider(self):
        plugin = load_plugin()
        with tempfile.TemporaryDirectory() as tmp:
            key = Path(tmp) / ".key"
            key.write_text("k")
            payload = {"sessions": [
                {"id": "a", "profile": "helper", "provider": WORK, "model": OPUS, "workingReasons": ["turn", "web"]},
                {"id": "b", "profile": "helper"},
                {"id": "a-desktop-chat", "provider": WORK, "workingReasons": ["turn"]},
                {"id": "its-subagent", "provider": WORK, "workingReasons": ["agent"]}]}

            class Response:
                def __enter__(self):
                    return self

                def __exit__(self, *args):
                    return False

                def read(self):
                    return json.dumps(payload).encode()

            with patch.object(plugin, "_WEBCHAT_KEY_FILE", key), \
                    patch.object(plugin.urllib.request, "urlopen", lambda *a, **k: Response()):
                sessions = {s["session_id"]: s for s in plugin._webchat_bot_sessions()}
        self.assertEqual(sorted(sessions), ["a", "b"])
        self.assertEqual((sessions["a"]["provider"], sessions["a"]["model"]), (WORK, OPUS))
        self.assertEqual(sessions["b"]["provider"], "openrouter")


if __name__ == "__main__":
    unittest.main()
