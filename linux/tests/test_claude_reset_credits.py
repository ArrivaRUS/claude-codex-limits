"""3.4.7-Б: Claude banked reset counts and the existing read-only publisher path."""

if __package__:
    from . import _isolate  # noqa: F401
else:
    import _isolate  # noqa: F401

import contextlib
import datetime
import unittest
from types import SimpleNamespace
from unittest import mock

from ccl import APP_VERSION, accounts, common, limits, polling, publisher


NOW = datetime.datetime(2026, 12, 25, 8, 0, tzinfo=datetime.timezone.utc).timestamp()
LIVE_URL = "https://api.anthropic.com/api/oauth/usage?cedar_ember=1"
LIVE_UA = "claude-cli/2.1.357 (external, cli)"


def usage(grants, eligible=True):
    return {"cedar_ember": {"eligible": eligible, "grants": grants}}


class TestClaudeResetCredits(unittest.TestCase):
    def test_unknown_block_and_eligibility(self):
        cases = [
            {},
            {"cedar_ember": None},
            {"cedar_ember": []},
            {"cedar_ember": "invalid"},
            {"cedar_ember": {"grants": []}},
            usage([], False),
            usage([], 1),
            usage([], "true"),
            usage([], None),
            usage(None),
            usage({}),
            usage("invalid"),
            {"cedar_ember": {"eligible": True}},
        ]
        for payload in cases:
            with self.subTest(payload=payload):
                self.assertIsNone(limits._claude_reset_credits(payload, NOW))

    def test_empty_and_positive_grants(self):
        for grants, expected in [
            ([], 0),
            ([{"resets_left": 1}, {"resets_left": 1}], 2),
            ([{"resets_left": 2}, {"resets_left": 3}], 5),
        ]:
            with self.subTest(grants=grants):
                self.assertEqual(limits._claude_reset_credits(usage(grants), NOW), expected)

    def test_invalid_and_paused_grants_are_skipped(self):
        good = {"resets_left": 2}
        for bad in [True, False, 1.5, 1.0, "3", 0, -4, None]:
            with self.subTest(bad=bad):
                self.assertEqual(limits._claude_reset_credits(
                    usage([good, {"resets_left": bad}]), NOW), 2)
        grants = [good, None, 7, [], "invalid", {}, {"resets_left": 8, "paused": True},
                  {"resets_left": 3, "paused": False}, {"resets_left": 1, "paused": 1}]
        self.assertEqual(limits._claude_reset_credits(usage(grants), NOW), 6)

    def test_inclusive_time_bounds_and_unparseable_dates(self):
        grants = [
            {"resets_left": 2, "starts_at": "2026-12-25T08:00:00Z",
             "ends_at": "2026-12-25T08:00:00Z"},
            {"resets_left": 10, "starts_at": "2026-12-25T08:00:01Z"},
            {"resets_left": 20, "ends_at": "2026-12-25T07:59:59Z"},
            {"resets_left": 3},
            {"resets_left": 4, "starts_at": "invalid", "ends_at": "not-a-date"},
            {"resets_left": 5, "starts_at": None, "ends_at": 7},
        ]
        self.assertEqual(limits._claude_reset_credits(usage(grants), NOW), 14)

    def test_microseconds_and_offsets(self):
        grants = [
            {"resets_left": 2, "starts_at": "2026-12-25T07:59:00.123456+00:00",
             "ends_at": "2026-12-25T11:01:00.123456+03:00"},
            {"resets_left": 10, "starts_at": "2026-12-25T11:01:00.123456+03:00"},
            {"resets_left": 20, "ends_at": "2026-12-25T07:59:00.123456+00:00"},
            {"resets_left": 3, "starts_at": "2026-12-25T10:59:00+03:00",
             "ends_at": "2026-12-25T08:01:00+00:00"},
            {"resets_left": 30, "starts_at": "2026-12-25T11:01:00+03:00"},
            {"resets_left": 40, "ends_at": "2026-12-25T10:59:00+03:00"},
        ]
        self.assertEqual(limits._claude_reset_credits(usage(grants), NOW), 5)

    def test_unusable_now_is_still_banked(self):
        grants = [
            {"resets_left": 1, "usable_now": False, "use_requires_limit": True,
             "unavailable_reason": "fixture", "cooldown_until": "2026-12-26T08:00:00Z",
             "at_limit": False},
            {"resets_left": 1, "usable_now": True, "at_limit": True},
        ]
        self.assertEqual(limits._claude_reset_credits(usage(grants), NOW), 2)

    def test_credit_cap(self):
        for amounts, expected in [([999], 999), ([1000], 1000), ([999, 3], 1000),
                                  ([2**64 - 1], 1000)]:
            with self.subTest(amounts=amounts):
                grants = [{"resets_left": n} for n in amounts]
                self.assertEqual(limits._claude_reset_credits(usage(grants), NOW), expected)

    def test_apply_cache_and_gist_record(self):
        for grants, eligible, expected in [([{"resets_left": 2}], True, 2),
                                           ([], True, 0), ([], False, None)]:
            with self.subTest(expected=expected):
                data = limits.LimitData()
                payload = usage(grants, eligible)
                payload["seven_day"] = {"utilization": 99}
                with mock.patch.object(limits.time, "time", return_value=NOW):
                    limits._apply_claude_usage(data, payload)
                data.as_of = NOW
                self.assertEqual(data.weekly, 99)
                self.assertEqual(data.reset_credits, expected)
                snapshot = data.to_dict()
                restored = limits.LimitData.from_dict(snapshot)
                self.assertEqual(restored.reset_credits, expected)
                entry = publisher._entry("claude", "k347-fixture-account", None,
                                         {"snapshot": snapshot, "status": "ok"},
                                         polling.PollState(), True)
                block = accounts.build(gist_id="k347-fixture-gist", entries=[entry],
                                       unattributed_days={}, captions={})
                self.assertEqual(len(block["accounts"]), 1)
                published = block["accounts"][0]
                self.assertEqual(published["product"], "claude")
                self.assertEqual(published["windows"]["weekly"]["pct"], 99)
                for record in (snapshot, entry, published):
                    if expected is None:
                        self.assertNotIn("resetCredits", record)
                    else:
                        self.assertIn("resetCredits", record)
                        self.assertEqual(record["resetCredits"], expected)
                        self.assertIs(type(record["resetCredits"]), int)

    def test_fetch_reads_once_and_requires_a_window(self):
        credentials = {"claudeAiOauth": {"accessToken": "fixture-only",
                                         "expiresAt": (NOW + 3600) * 1000,
                                         "subscriptionType": "max"}}
        for eligible, has_window, expected in [(True, True, 2), (False, True, None),
                                               (True, False, None)]:
            with self.subTest(eligible=eligible, has_window=has_window):
                payload = usage([{"resets_left": 2}], eligible)
                if has_window:
                    payload["seven_day"] = {"utilization": 99}
                response = SimpleNamespace(status=200, headers={}, json=lambda: payload)
                with contextlib.ExitStack() as stack:
                    stack.enter_context(mock.patch.object(common, "file_lock",
                                                           return_value=contextlib.nullcontext(True)))
                    stack.enter_context(mock.patch.object(common, "lock_held_by_thread", return_value=False))
                    stack.enter_context(mock.patch.object(common, "credential_write", return_value="never"))
                    stack.enter_context(mock.patch.object(common, "product_enabled", return_value=True))
                    stack.enter_context(mock.patch.object(common, "state", return_value=mock.Mock()))
                    stack.enter_context(mock.patch.object(limits, "_read_login", return_value=credentials))
                    stack.enter_context(mock.patch.object(accounts, "read_local_id",
                                                          return_value=("k347-fixture-account", None)))
                    stack.enter_context(mock.patch.object(limits.time, "time", return_value=NOW))
                    http = stack.enter_context(mock.patch.object(common, "http", return_value=response))
                    data = limits.fetch_claude()
                    http.assert_called_once()
                    args, kwargs = http.call_args
                    url, method, headers = args[:3]
                    self.assertEqual(url, LIVE_URL)
                    self.assertNotIn("reset_rate_limits", url)
                    self.assertEqual(method, "GET")
                    self.assertEqual(headers["User-Agent"], LIVE_UA)
                    self.assertEqual(headers["User-Agent"], limits.CLAUDE_UA)
                self.assertEqual(data.reset_credits, expected)
                if has_window:
                    self.assertEqual(data.weekly, 99)
                    self.assertTrue(data.api_fresh)
                    self.assertIsNone(data.error)
                    self.assertEqual(data.as_of, NOW)
                else:
                    self.assertFalse(data.api_fresh)
                    self.assertEqual(data.failure_kind, "invalid_response")
                    self.assertEqual(data.error, "invalid response")
                    self.assertIsNone(data.as_of)

    def test_linux_publisher_version_and_ua(self):
        self.assertEqual(limits.CLAUDE_UA, LIVE_UA)
        self.assertEqual(APP_VERSION, "0.5.3")


if __name__ == "__main__":
    unittest.main()
