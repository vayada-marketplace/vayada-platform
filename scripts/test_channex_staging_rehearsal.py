"""VAY-2712: the weekly Channex staging rehearsal (infra/channex_staging_rehearsal/handler.py) against a fake
Channex. Run: python3 -m unittest scripts/test_channex_staging_rehearsal.py -v"""

import copy
import io
import json
import os
import sys
import unittest
import urllib.error

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "infra", "channex_staging_rehearsal"))
import handler  # noqa: E402

CHANNEL = "c0ffee00-0000-4000-8000-000000000001"
RATES = {
    "pricing_type": "OBP",
    "rooms": [
        {
            "id": 1048503702,
            "rates": [
                {"id": 37364460, "readonly": False, "occupancies": [1, 2], "max_persons": 2, "pricing": "OBP"},
                {"id": 37364467, "readonly": False, "occupancies": [1, 2], "max_persons": 2, "pricing": "OBP"},
            ],
        }
    ],
}


class Response(io.BytesIO):
    def __init__(self, status, body):
        super().__init__(json.dumps(body).encode() if body is not None else b"")
        self.status = status


class FakeChannex:
    """Answers like Channex staging for one sandbox property; records every call."""

    def __init__(self, held=(), fail=None, gone_after=None, pause_fails=0, empty_after=None):
        self.held = set(held)
        self.fail = fail or {}
        self.gone_after = gone_after
        self.pause_fails = pause_fails
        self.empty_after = empty_after
        self.empty_once = False
        self.calls = []
        self.channel = None

    def open(self, request, timeout):
        method, path = request.get_method(), request.full_url.split("staging.channex.io")[1]
        body = json.loads(request.data) if request.data else None
        self.calls.append((method, path))
        assert request.headers.get("User-api-key") == "test-key"
        key = (method, path.split("?")[0].replace(CHANNEL, "{c}"))
        if key in self.fail:
            status = self.fail[key]
            if status == "network":
                raise OSError("reset")
            raise urllib.error.HTTPError(request.full_url, status, "x", {}, io.BytesIO(b'{"errors":{"x":1}}'))
        if self.gone_after and key == self.gone_after:
            self.channel = None
        if key == ("POST", "/api/v1/channels"):
            hotel = body["channel"]["settings"]["hotel_id"]
            if hotel in self.held:
                raise urllib.error.HTTPError(request.full_url, 422, "x", {}, io.BytesIO(
                    b'{"errors":{"settings":["channel with the same settings already exists"]}}'))
            self.channel = {"is_active": False, "settings": {"hotel_id": hotel}, "rate_plans": []}
            return Response(201, {"data": {"id": CHANNEL, "attributes": copy.deepcopy(self.channel)}})
        if key == ("GET", "/api/v1/rate_plans/" + handler.RATE_PLAN):
            return Response(200, {"data": {"attributes": {"options": [{"id": "opt-1", "occupancy": 2, "is_primary": True}]}}})
        if key == ("POST", "/api/v1/channels/mapping_details"):
            return Response(200, {"data": RATES})
        if key[1].startswith("/api/v1/channels/{c}") and self.channel is None:
            raise urllib.error.HTTPError(request.full_url, 404, "x", {}, io.BytesIO(b"{}"))
        if key == ("GET", "/api/v1/channels/{c}") and self.empty_once:
            self.empty_once = False
            return Response(200, None)
        if key == self.empty_after:
            self.empty_once = True
        if key == ("GET", "/api/v1/channels/{c}"):
            return Response(200, {"data": {"attributes": copy.deepcopy(self.channel)}})
        if key == ("PUT", "/api/v1/channels/{c}"):
            closing = body["channel"]["settings"].get("derived_option") == handler.CLOSED
            if closing and self.pause_fails and self.channel["is_active"]:
                self.pause_fails -= 1
                raise urllib.error.HTTPError(request.full_url, 500, "x", {}, io.BytesIO(b"{}"))
            self.channel["settings"] = body["channel"]["settings"]
            self.channel["rate_plans"] = body["channel"]["rate_plans"]
            return Response(200, {"data": {"attributes": copy.deepcopy(self.channel)}})
        if key == ("POST", "/api/v1/channels/{c}/activate"):
            self.channel["is_active"] = True
            return Response(200, {"meta": {"message": "Success"}})
        if key in (("POST", "/api/v1/channels/{c}/check_readiness"),
                   ("POST", "/api/v1/channels/{c}/execute/load_future_reservations")):
            return Response(200, {"data": None})
        raise AssertionError(f"unexpected call {key}")


def rehearse(fake):
    ch = handler.Channex("test-key", opener=fake, sleep=lambda _s: None)
    return handler.run(ch), ch


def writes(fake):
    return [c for c in fake.calls if c[0] != "GET" and not c[1].startswith(handler.READ_ONLY_POSTS)]


class Rehearsal(unittest.TestCase):
    def test_whole_rehearsal_ends_with_no_sales_everywhere(self):
        fake = FakeChannex(held={"5868189", "4372137"})
        result, _ = rehearse(fake)
        self.assertEqual(result, {"outcome": "ok", "hotel": "10485037", "channel": CHANNEL[:8]})
        self.assertTrue(fake.channel["is_active"])
        self.assertTrue(handler.closed_everywhere(fake.channel))
        self.assertEqual(len(fake.channel["rate_plans"]), 2)
        # Only creates on the property, then only our channel; no delete, no switch-off.
        for method, path in writes(fake):
            self.assertTrue(path == "/api/v1/channels" or path.startswith(f"/api/v1/channels/{CHANNEL}"), path)
            self.assertNotEqual(method, "DELETE")
            self.assertFalse(path.endswith("/deactivate"))
        self.assertIn(("POST", f"/api/v1/channels/{CHANNEL}/activate"), fake.calls)

    def test_all_test_hotels_held_is_no_failure(self):
        fake = FakeChannex(held=set(handler.TEST_HOTELS))
        result, _ = rehearse(fake)
        self.assertEqual(result, {"outcome": "no_free_hotel"})
        self.assertEqual(len(writes(fake)), 4)

    def test_a_failed_step_still_pauses_and_then_raises(self):
        fake = FakeChannex(fail={("POST", "/api/v1/channels/{c}/activate"): 500})
        with self.assertRaises(handler.Stop) as raised:
            rehearse(fake)
        self.assertIn("activate 500", str(raised.exception))
        self.assertTrue(handler.closed_everywhere(fake.channel))

    def test_a_lost_post_is_never_repeated(self):
        fake = FakeChannex(fail={("POST", "/api/v1/channels/{c}/activate"): "network"})
        with self.assertRaises(handler.Stop) as raised:
            rehearse(fake)
        self.assertIn("NETWORK STOP", str(raised.exception))
        self.assertEqual(fake.calls.count(("POST", f"/api/v1/channels/{CHANNEL}/activate")), 1)

    def test_a_pause_that_fails_three_times_on_a_selling_channel_raises_loudly(self):
        fake = FakeChannex(pause_fails=99)
        with self.assertRaises(handler.Stop) as raised:
            rehearse(fake)
        self.assertIn("MAY BE OPEN FOR SALE", str(raised.exception))

    def test_a_pause_that_works_on_the_second_try_is_fine(self):
        fake = FakeChannex(pause_fails=1)
        result, _ = rehearse(fake)
        self.assertEqual(result["outcome"], "ok")
        self.assertTrue(handler.closed_everywhere(fake.channel))

    def test_an_answer_of_an_unexpected_shape_still_pauses_and_raises(self):
        # The read-back after switching on answers 200 without a body.
        fake = FakeChannex(empty_after=("POST", "/api/v1/channels/{c}/activate"))
        with self.assertRaises(TypeError):
            rehearse(fake)
        self.assertTrue(fake.channel["is_active"])
        self.assertTrue(handler.closed_everywhere(fake.channel))

    def test_out_of_time_stops_the_rehearsal_and_keeps_time_for_the_pause(self):
        fake = FakeChannex()
        left = iter([900] * 12 + [400] * 100)
        ch = handler.Channex("test-key", opener=fake, sleep=lambda _s: None, seconds_left=lambda: next(left))
        with self.assertRaises(handler.Stop) as raised:
            handler.run(ch)
        self.assertIn("out of time", str(raised.exception))
        self.assertTrue(handler.closed_everywhere(fake.channel))

    def test_no_time_left_for_the_pause_says_it_may_sell(self):
        fake = FakeChannex()
        left = iter([900] * 17 + [10] * 100)
        ch = handler.Channex("test-key", opener=fake, sleep=lambda _s: None, seconds_left=lambda: next(left))
        with self.assertRaises(handler.Stop) as raised:
            handler.run(ch)
        self.assertIn("MAY BE OPEN FOR SALE", str(raised.exception))

    def test_a_channel_removed_mid_run_ends_quietly(self):
        fake = FakeChannex(gone_after=("POST", "/api/v1/channels/{c}/check_readiness"))
        result, _ = rehearse(fake)
        self.assertEqual(result["outcome"], "gone")


class Package(unittest.TestCase):
    def test_the_committed_zip_is_handler_py(self):
        sys.path.insert(0, os.path.dirname(__file__))
        import build_channex_staging_rehearsal_zip as build

        committed = (build.FOLDER / "handler.zip").read_bytes()
        self.assertEqual(committed, build.build(), "run scripts/build_channex_staging_rehearsal_zip.py and commit")


class Guard(unittest.TestCase):
    def setUp(self):
        self.ch = handler.Channex("test-key", opener=FakeChannex(), sleep=lambda _s: None)

    def test_refuses_writes_outside_our_channel(self):
        with self.assertRaises(handler.Stop):
            self.ch.call("PUT", "/api/v1/channels/someone-elses")
        with self.assertRaises(handler.Stop):
            self.ch.call("POST", "/api/v1/channels", {"channel": {"properties": ["another-property"]}})
        self.ch.channel = CHANNEL
        for method, path, body in (("DELETE", f"/api/v1/channels/{CHANNEL}", None),
                                   ("POST", f"/api/v1/channels/{CHANNEL}/deactivate", None),
                                   ("PUT", "/api/v1/rate_plans/" + handler.RATE_PLAN, {}),
                                   # A second channel in the same run.
                                   ("POST", "/api/v1/channels", {"channel": {"properties": [handler.PROPERTY]}})):
            with self.assertRaises(handler.Stop, msg=path):
                self.ch.call(method, path, body)

    def test_refuses_another_host(self):
        with self.assertRaises(handler.Stop):
            self.ch.call("GET", "@app.channex.io/api/v1/channels")

    def test_handler_refuses_a_key_outside_staging(self):
        os.environ["CHANNEX_KEY_PARAMETER"] = "/vayada/prod/channex-api-key"
        sys.modules.setdefault("boto3", type(sys)("boto3"))
        try:
            with self.assertRaises(handler.Stop):
                handler.handler({}, None)
        finally:
            del os.environ["CHANNEX_KEY_PARAMETER"]


if __name__ == "__main__":
    unittest.main()
