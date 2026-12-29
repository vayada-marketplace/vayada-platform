"""Weekly Channex staging rehearsal of the Booking.com self-connect (VAY-2712).

Runs as the Lambda vayada-channex-staging-rehearsal (infra/channex_staging_rehearsal.tf), every Monday
08:00 UTC. It replaces the laptop's rehearse-daily.sh, which skipped every day the laptop slept.

One whole rehearsal in one run, on a channel it creates in that same run (Channex staging removes our
Booking.com channel within a day, so nothing is kept between runs):

  create   a switched-off Booking.com channel for the first free Channex test hotel
  import   load reservations while the channel is off
  map      two Booking.com rates on our one rate, "no sales" on the channel and both
  extra    a rate that takes fewer guests than ours, and a derived rate, if the hotel has them
  on       readiness, switch on with no sales, read back, load reservations again
  open     "no sales" off the channel and the first rate; the second keeps it
  pause    always, even after a failed step: "no sales" on the channel and every mapping, read back

Writes go only to staging.channex.io, only to the sandbox property, and after the create only to the
channel this run made. Nothing is deleted or switched off. The key comes from SSM and is never logged.

A failed step, a refused call or a pause that isn't confirmed raises, so the Lambda errors and the alarm
vayada-errors-channex-staging-rehearsal emails. All four test hotels held by other Channex accounts is no
failure: that run logs "NO FREE TEST HOTEL" and rehearses nothing.
"""

import http.client
import json
import os
import time
import urllib.error
import urllib.parse
import urllib.request

HOST = "staging.channex.io"
# The sandbox property, its group and our rate on it (docs/channex-staging-restrictions.md).
PROPERTY = "8f4c1e47-3de1-4150-8bde-ad031a013842"
GROUP = "9957c5f4-b4ec-40be-a846-99eef64d4e47"
RATE_PLAN = "d3276914-1c8b-41b3-b435-2b4fbeb5c464"
# Channex's Booking.com test hotels, in the order the laptop tried them.
TEST_HOTELS = ("5868189", "4372137", "10485037", "10484818")
TITLE = "vayada self-serve test Booking.com (weekly rehearsal)"
CLOSED = {"stop_sell": [["set", True]]}
READ_ONLY_POSTS = (
    "/api/v1/channels/test_connection",
    "/api/v1/channels/mapping_details",
    "/api/v1/channels/connection_details",
)
CALL_LIMIT_S = 20
# Seconds kept for the pause: the rehearsal stops and pauses when less is left before the Lambda's limit.
PAUSE_RESERVE_S = 420


class Stop(Exception):
    """The rehearsal can't go on: a call failed or Channex didn't do what it said."""


class Gone(Stop):
    """Our channel answers 404: Channex staging removed it."""


def _log(message):
    print(message, flush=True)


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class Channex:
    """Staging calls with the write guard: the sandbox property, and after the create only our channel."""

    def __init__(self, key, opener=None, sleep=time.sleep, seconds_left=None):
        self._key = key
        self._open = (opener or urllib.request.build_opener(_NoRedirect)).open
        self.sleep = sleep
        self.channel = None
        # Seconds left before the Lambda's limit (none in the tests), and how many a call must leave.
        self.seconds_left = seconds_left or (lambda: float("inf"))
        self.reserve = PAUSE_RESERVE_S

    def _allowed(self, method, path, body):
        if method == "GET" or (method == "POST" and path in READ_ONLY_POSTS):
            return True
        if method == "POST" and path == "/api/v1/channels":
            settings = (body or {}).get("channel", {})
            return self.channel is None and settings.get("properties") == [PROPERTY]
        if self.channel is None:
            return False
        own = f"/api/v1/channels/{self.channel}"
        if method == "PUT":
            return path == own
        return method == "POST" and path in (
            own + "/activate",
            own + "/check_readiness",
            own + "/execute/load_future_reservations",
        )

    def call(self, method, path, body=None):
        url = f"https://{HOST}{path}"
        if urllib.parse.urlsplit(url).hostname != HOST:
            raise Stop(f"refused: not {HOST}")
        bare = path.split("?")[0]
        if not self._allowed(method, bare, body):
            raise Stop(f"refused: {method} {bare} is not ours")
        if self.seconds_left() < self.reserve:
            raise Stop(f"out of time before {method} {bare}")
        request = urllib.request.Request(
            url,
            method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={
                "user-api-key": self._key,
                "accept": "application/json",
                "content-type": "application/json",
            },
        )
        # A GET, a PUT (the same body again changes nothing) or a read-only POST is tried 3 times. Any
        # other POST never repeats: its result is unknown, so the run stops and the pause reads back.
        tries = 3 if method in ("GET", "PUT") or bare in READ_ONLY_POSTS else 1
        for attempt in range(1, tries + 1):
            try:
                try:
                    with self._open(request, timeout=CALL_LIMIT_S) as response:
                        status, raw = response.status, response.read()
                except urllib.error.HTTPError as error:
                    status, raw = error.code, error.read()
                break
            except (TimeoutError, OSError, http.client.HTTPException) as error:
                why = type(error).__name__
                if attempt < tries:
                    _log(f"   network retry {attempt}: {method} {bare} ({why})")
                    self.sleep(10)
                    continue
                raise Stop(f"NETWORK STOP: {method} {bare} got no answer ({why})") from None
        if status == 404 and self.channel and bare.startswith(f"/api/v1/channels/{self.channel}"):
            raise Gone(f"channel {self.channel[:8]} answers 404: Channex staging removed it")
        try:
            data = json.loads(raw) if raw else None
        except ValueError:
            data = None
        return status, data

    def errors(self, data):
        return json.dumps((data or {}).get("errors"))[:300] if isinstance(data, dict) else ""


def create(ch):
    """The first test hotel Channex lets us connect; None when all are held by other accounts."""
    for hotel in TEST_HOTELS:
        status, data = ch.call(
            "POST",
            "/api/v1/channels",
            {
                "channel": {
                    "channel": "BookingCom",
                    "title": TITLE,
                    "group_id": GROUP,
                    "properties": [PROPERTY],
                    "settings": {"hotel_id": hotel},
                }
            },
        )
        if status in (200, 201):
            ch.channel = data["data"]["id"]
            _log(f"create: hotel {hotel} channel {ch.channel[:8]}, switched off")
            return hotel
        held = "channel with the same settings already exists" in json.dumps(data)
        _log(f"create: hotel {hotel} " + ("held" if held else f"refused {status} {ch.errors(data)}"))
    return None


def channel(ch):
    status, data = ch.call("GET", f"/api/v1/channels/{ch.channel}")
    if status != 200:
        raise Stop(f"reading channel {ch.channel[:8]}: {status}")
    return data["data"]["attributes"]


def closed_everywhere(attributes):
    mappings = attributes.get("rate_plans") or []
    return (
        (attributes.get("settings") or {}).get("derived_option") == CLOSED
        and len(mappings) > 0
        and all((m.get("settings") or {}).get("derived_option") == CLOSED for m in mappings)
    )


def details(ch, hotel):
    status, data = ch.call(
        "POST",
        "/api/v1/channels/mapping_details",
        {"channel": "BookingCom", "settings": {"hotel_id": hotel}},
    )
    if status != 200:
        raise Stop(f"mapping_details: {status} {ch.errors(data)}")
    return data["data"]


def choose(data):
    """Two rates that take 2 guests (listed in their guest counts, or without counts a max_persons of 2 or
    more), never a read-only (derived) one."""
    rows = []
    for room in data["rooms"]:
        for rate in room["rates"]:
            counts = rate.get("occupancies") or []
            takes_two = 2 in counts if counts else (rate.get("max_persons") or 0) >= 2
            if takes_two and rate.get("readonly") is not True:
                rows.append(
                    (str(room["id"]), str(rate["id"]), rate.get("pricing") or data.get("pricing_type"))
                )
    if len(rows) < 2:
        raise Stop(f"NO TWO RATES: {len(rows)} rates take 2 guests")
    return rows[0], rows[1]


def our_option(ch):
    status, data = ch.call("GET", f"/api/v1/rate_plans/{RATE_PLAN}")
    if status != 200:
        raise Stop(f"reading our rate: {status}")
    option = [o for o in data["data"]["attributes"]["options"] if o.get("is_primary")][0]
    return option["id"], option["occupancy"]


def mapping(option, rate, closed, readonly=False):
    option_id, occupancy = option
    room, rate_id, pricing = rate
    return {
        "rate_plan_id": option_id,
        "settings": {
            "room_type_code": int(room),
            "rate_plan_code": int(rate_id),
            "occupancy": occupancy,
            "pricing_type": pricing,
            "primary_occ": True,
            "readonly": readonly,
            "derived_option": CLOSED if closed else {},
        },
    }


def put(ch, tag, mappings, channel_closed):
    attributes = channel(ch)
    settings = {**(attributes.get("settings") or {}), "derived_option": CLOSED if channel_closed else {}}
    status, data = ch.call(
        "PUT", f"/api/v1/channels/{ch.channel}", {"channel": {"settings": settings, "rate_plans": mappings}}
    )
    _log(f"{tag}: PUT {status}")
    if status != 200:
        raise Stop(f"{tag}: PUT {status} {ch.errors(data)}")


def rehearse(ch, hotel):
    option = our_option(ch)

    attributes = channel(ch)
    if attributes.get("is_active"):
        raise Stop("import: the new channel is already on")
    status, _ = ch.call("POST", f"/api/v1/channels/{ch.channel}/execute/load_future_reservations")
    _log(f"import while off: {status}")
    if status != 200:
        raise Stop(f"import while off: {status}")

    x, y = choose(details(ch, hotel))
    put(ch, "map: both rates, no sales everywhere", [mapping(option, x, True), mapping(option, y, True)], True)
    if not closed_everywhere(channel(ch)):
        raise Stop("map: read back without no sales everywhere")

    data = details(ch, hotel)
    small = [
        (str(r["id"]), str(t["id"]), t.get("pricing") or data.get("pricing_type"))
        for r in data["rooms"]
        for t in r["rates"]
        if (t.get("max_persons") or 99) < 2 and not t.get("readonly")
    ]
    if small:
        put(ch, "extra: 2 guests on a rate that takes 1", [
            mapping(option, x, True), mapping(option, y, True), mapping(option, small[0], True)], True)
    else:
        _log("extra: no rate takes fewer than 2, skipped")
    derived = [
        (str(r["id"]), str(t["id"]), t.get("pricing") or data.get("pricing_type"))
        for r in data["rooms"]
        for t in r["rates"]
        if t.get("readonly") or t.get("parent_rate_id")
    ]
    if derived:
        put(ch, "extra: no sales on a derived rate", [
            mapping(option, x, True), mapping(option, y, True), mapping(option, derived[0], True, True)], True)
    else:
        _log("extra: the hotel has no derived rate, skipped")
    if small or derived:
        put(ch, "extra: back to the two rates", [mapping(option, x, True), mapping(option, y, True)], True)

    status, _ = ch.call("POST", f"/api/v1/channels/{ch.channel}/check_readiness")
    _log(f"on: readiness {status}")
    status, data = ch.call("POST", f"/api/v1/channels/{ch.channel}/activate")
    _log(f"on: activate {status}")
    if status != 200:
        raise Stop(f"on: activate {status} {ch.errors(data)}")
    ch.sleep(15)
    attributes = channel(ch)
    if not attributes.get("is_active") or not closed_everywhere(attributes):
        raise Stop("on: read back not on with no sales everywhere")
    status, _ = ch.call("POST", f"/api/v1/channels/{ch.channel}/execute/load_future_reservations")
    _log(f"on: import while on {status}")
    if status != 200:
        raise Stop(f"on: import while on {status}")

    put(ch, "open: the first rate and the channel", [mapping(option, x, False), mapping(option, y, True)], False)
    ch.sleep(10)
    attributes = channel(ch)
    opened = [
        m for m in attributes.get("rate_plans") or []
        if str((m.get("settings") or {}).get("rate_plan_code")) == x[1]
        and (m.get("settings") or {}).get("derived_option") in ({}, None)
    ]
    if (attributes.get("settings") or {}).get("derived_option") not in ({}, None) or not opened:
        raise Stop("open: read back still closed")
    return option, x, y


def pause(ch, hotel, picked):
    """No sales on the channel and every mapping, read back; up to 3 tries. Raises when the channel may
    sell (on and mapped) or can't be read."""
    for attempt in range(1, 4):
        try:
            if picked:
                option, x, y = picked
            else:
                option, (x, y) = our_option(ch), choose(details(ch, hotel))
            put(ch, f"pause (try {attempt})", [mapping(option, x, True), mapping(option, y, True)], True)
            ch.sleep(10)
            attributes = channel(ch)
            if closed_everywhere(attributes):
                _log(f"PAUSE OK: no sales on the channel and all {len(attributes['rate_plans'])} mappings")
                return
            _log(f"pause (try {attempt}): not confirmed")
        except Gone:
            _log("pause: the channel is gone, it can't sell")
            return
        except Exception as error:  # any surprise: try again, then say loudly that it may sell
            _log(f"pause (try {attempt}) failed: {type(error).__name__}: {str(error)[:200]}")
        if attempt < 3:
            ch.sleep(15)
    try:
        attributes = channel(ch)
    except Gone:
        _log("pause failed, but the channel is gone: it can't sell")
        return
    except Exception:
        attributes = None
    if attributes is not None and not attributes.get("is_active"):
        _log("pause failed, but the channel is off: it can't sell")
        return
    if attributes is not None and not attributes.get("rate_plans"):
        _log("pause failed, but nothing is mapped: it can't sell")
        return
    raise Stop(
        f"STAGING CHANNEL {ch.channel[:8]} MAY BE OPEN FOR SALE: the pause failed 3 times. "
        "Put no sales on it by hand (docs/environments.md, Channex staging rehearsal)."
    )


def run(ch):
    hotel = create(ch)
    if hotel is None:
        _log("NO FREE TEST HOTEL: all four are held by other Channex accounts; nothing rehearsed")
        return {"outcome": "no_free_hotel"}
    failure = None
    picked = None
    try:
        picked = rehearse(ch, hotel)
    except Gone as error:
        _log(f"STOPPED: {error}")
        return {"outcome": "gone", "hotel": hotel, "channel": ch.channel[:8]}
    except Exception as error:  # a Stop, or a Channex answer of an unexpected shape: pause all the same
        failure = error
        _log(f"STOPPED: {type(error).__name__}: {str(error)[:300]}")
    # The pause may use the time kept for it, up to the last 30 seconds.
    ch.reserve = 30
    pause(ch, hotel, picked)
    if failure is not None:
        raise failure
    _log(f"REHEARSAL OK: hotel {hotel}, channel {ch.channel[:8]}")
    return {"outcome": "ok", "hotel": hotel, "channel": ch.channel[:8]}


def handler(event, context):
    import boto3  # in the Lambda runtime; the tests don't need it

    parameter = os.environ["CHANNEX_KEY_PARAMETER"]
    if not parameter.startswith("/vayada/staging/"):
        raise Stop("not the staging key")
    key = boto3.client("ssm").get_parameter(Name=parameter, WithDecryption=True)["Parameter"]["Value"]
    return run(Channex(key, seconds_left=lambda: context.get_remaining_time_in_millis() / 1000))
