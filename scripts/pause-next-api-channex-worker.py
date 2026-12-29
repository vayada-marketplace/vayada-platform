"""Keep baseline next API deployments paused until worker rollout is reviewed.

VAY-2055: Terraform may declare the reviewed connection-only scope (worker on,
only PMS_CHANNEX_CONNECTION_MODE mutating, dedicated worker secret mapped). A
deployment preserves exactly that shape; anything else is paused as before.

VAY-2108: on top of that scope Terraform may declare the claimed booking scope
(PMS_CHANNEX_SCOPE=claimed, booking sync mutating and target-owned for a list of
owned hotels, webhook intake observe_only). Anything short of that exact shape
falls back to the connection scope with every claimed setting removed.

VAY-2108 P2: on top of the claimed booking scope Terraform may declare the
booking_ari stage (ARI sync and provisioning both mutating). The pair is kept
only when both are declared exactly on an exact booking shape; otherwise both
are paused and the booking shape (or the connection scope) remains.

VAY-2108 D3: ongoing offer ARI delivery (PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED=true)
is kept only next to a kept booking_ari pair. Otherwise it is dropped (the app
default is off): the app refuses delivery without a mutating ARI sync, so a
paused pair with delivery left on would stop next-api from starting.

VAY-2565: batched availability (PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS) is kept only next to a
kept booking_ari pair, and only when it lists distinct owned hotels. Otherwise it is dropped (no hotel
listed, single-night sends): the app refuses the list without a mutating ARI sync.

VAY-2605: the PMS Inbox message lists (PMS_CHANNEX_MESSAGE_PROPERTY_IDS and its subset
PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS) are kept only next to a kept claimed booking shape, and only when
they name distinct owned hotels (replies only message hotels). Otherwise both are dropped (no hotel
listed, no OTA messages): the app refuses either list without the claimed scope.

VAY-2654: ownership from claims (PMS_CHANNEX_OWNERSHIP=claims) is kept only next to a kept claimed booking
shape, declared exactly once. Otherwise it is dropped and next-api owns exactly the owned list.

VAY-2656: self-serve set-up (PMS_CHANNEX_SELF_SERVE=true, with its pilot list
PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS) is kept only next to a kept booking_ari pair, kept ownership from
claims and the connection scope, each declared exactly once, the pilot list naming distinct unreserved
hotels that the owned list doesn't. Otherwise both are dropped (off): the app refuses either without
that shape, so a deploy that drops it would otherwise stop next-api from starting.
VAY-2652: every owner instead of the list (PMS_CHANNEX_SELF_SERVE_ALL_OWNERS=true) is kept the same way,
only declared exactly once as "true" and with no pilot list; otherwise self-serve is dropped (off). Kept,
not dropped, so pauses already running at hotels that connected themselves keep moving.

VAY-2679: a PMS_CHANNEX_SELF_SERVE_BATCH that isn't exactly "true" is always kept as "false" (one night
per Channex request, harmless without self-serve hotels), so a deploy never turns batches back on.
"""
import json
import os
import re
from pathlib import Path

PAUSED_ENV = {
    "PMS_CHANNEX_WORKER_ENABLED": "false",
    **{f"PMS_CHANNEX_{capability}_MODE": "observe_only" for capability in (
        "CONNECTION", "PROVISIONING", "ARI_SYNC", "BOOKING_SYNC", "MARKUPS", "MESSAGING"
    )},
}
CONNECTION_ENV = {"PMS_CHANNEX_WORKER_ENABLED": "true", "PMS_CHANNEX_CONNECTION_MODE": "mutating"}
WORKER_SECRET_NAME = "PMS_CHANNEX_MANAGEMENT_DATABASE_URL"
WORKER_SECRET_PARAMETER = "/vayada/prod/target-database-channex-management-worker-url"
WORKER_SECRET_PARAMETERS = {WORKER_SECRET_PARAMETER, "arn:aws:ssm:eu-west-1:269416271598:parameter" + WORKER_SECRET_PARAMETER}
OWNED_IDS = "PMS_CHANNEX_OWNED_PROPERTY_IDS"
CLAIMED_BOOKING_ENV = {
    "PMS_CHANNEX_SCOPE": "claimed", "PMS_CHANNEX_BOOKING_SYNC_MODE": "mutating",
    "CHANNEX_ADMIN_MANUAL_BOOKING_SYNC_MODE": "target-owned",
}
CLAIMED_ARI_ENV = {"PMS_CHANNEX_ARI_SYNC_MODE": "mutating", "PMS_CHANNEX_PROVISIONING_MODE": "mutating"}
OFFER_ARI_DELIVERY_ENV = {"PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED": "true"}
BATCH_IDS = "PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS"
MESSAGE_IDS = "PMS_CHANNEX_MESSAGE_PROPERTY_IDS"
MESSAGE_REPLY_IDS = "PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS"
OWNERSHIP_ENV = {"PMS_CHANNEX_OWNERSHIP": "claims"}
SELF_SERVE_ENV = {"PMS_CHANNEX_SELF_SERVE": "true"}
SELF_SERVE_IDS = "PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS"
SELF_SERVE_BATCH = "PMS_CHANNEX_SELF_SERVE_BATCH"
SELF_SERVE_ALL = "PMS_CHANNEX_SELF_SERVE_ALL_OWNERS"
MANAGED_ENV = {*PAUSED_ENV, *CLAIMED_BOOKING_ENV, OWNED_IDS, *OFFER_ARI_DELIVERY_ENV, BATCH_IDS,
               MESSAGE_IDS, MESSAGE_REPLY_IDS, *OWNERSHIP_ENV, *SELF_SERVE_ENV, SELF_SERVE_IDS,
               SELF_SERVE_BATCH, SELF_SERVE_ALL}
UUID = r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
# Staging and test properties in the production database (app migration 0432).
RESERVED_PROPERTY_IDS = {
    "17621565-40b5-4ebc-8727-3a301ac947a2", "46906724-72cb-4acf-a2eb-b740a3bdbcf7",
    "65f6b2fc-c783-4963-9d6b-a85f82319769", "8f4c1e47-3de1-4150-8bde-ad031a013842",
}


def self_serve_settings(container, booking, ari, ownership, connection):
    """Self-serve set-up with its pilot list when declared exactly next to a kept booking_ari pair, kept
    ownership from claims and the connection scope, the list (if any) naming distinct unreserved hotels
    the owned list doesn't, else {} (both dropped, so off)."""
    seen = environment_values(container)
    if not (ari and ownership and connection) or any(
            seen.get(key) != {value} for key, value in SELF_SERVE_ENV.items()):
        return {}
    values = seen.get(SELF_SERVE_IDS, set())
    if len(values) > 1:
        return {}
    every = seen.get(SELF_SERVE_ALL, set())
    if every:
        # VAY-2652: every owner, exactly "true" and with no pilot list (the app refuses both), else off.
        return {**SELF_SERVE_ENV, SELF_SERVE_ALL: "true"} if every == {"true"} and not values else {}
    if not values:
        return dict(SELF_SERVE_ENV)
    [value] = values
    pilot = value.split(",")
    owned = booking[OWNED_IDS].split(",") if booking.get(OWNED_IDS) else []
    if (not re.fullmatch(rf"{UUID}(?:,{UUID})*", value) or len(set(pilot)) != len(pilot)
            or set(pilot) & set(owned) or RESERVED_PROPERTY_IDS.intersection(pilot)):
        return {}
    return {**SELF_SERVE_ENV, SELF_SERVE_IDS: value}


def connection_scope_declared(container):
    """True only for the reviewed shape: worker secret mapped, worker on, connection mutating."""
    secrets = [s for s in container.get("secrets", []) if s["name"] == WORKER_SECRET_NAME]
    if len(secrets) > 1 or any(s.get("valueFrom") not in WORKER_SECRET_PARAMETERS for s in secrets):
        raise ValueError("Channex worker secret must map only the reviewed dedicated parameter")
    seen = environment_values(container)
    # A mutating connection mode without the dedicated secret is the pre-VAY-2041
    # shape, and conflicting duplicates are ambiguous: both are paused, never promoted.
    return bool(secrets) and all(seen.get(key) == {value} for key, value in CONNECTION_ENV.items())


def environment_values(container):
    seen = {}
    for entry in container.get("environment", []):
        seen.setdefault(entry["name"], set()).add(entry["value"])
    return seen


def claimed_booking_settings(container):
    """The reviewed claimed booking settings when declared exactly on the connection scope, else {}."""
    seen = environment_values(container)
    owned = seen.get(OWNED_IDS, set())
    if not (connection_scope_declared(container) and len(owned) == 1
            and all(seen.get(key) == {value} for key, value in CLAIMED_BOOKING_ENV.items())
            and seen.get("CHANNEX_WEBHOOK_INTAKE_MODE") == {"observe_only"}
            and not any(name.startswith("PMS_CHANNEX_STAGING_") for name in seen)):
        return {}
    [value] = owned
    ids = value.split(",") if value else []
    if (not re.fullmatch(rf"(?:{UUID}(?:,{UUID})*)?", value) or len(set(ids)) != len(ids)
            or RESERVED_PROPERTY_IDS.intersection(ids)):
        return {}
    return {**CLAIMED_BOOKING_ENV, OWNED_IDS: value}


def claimed_ari_settings(container, booking):
    """The booking_ari pair when both modes are declared exactly on an exact booking shape, else {}."""
    seen = environment_values(container)
    if not booking or any(seen.get(key) != {value} for key, value in CLAIMED_ARI_ENV.items()):
        return {}
    return dict(CLAIMED_ARI_ENV)


def offer_ari_delivery_settings(container, ari):
    """Delivery on when declared exactly next to a kept booking_ari pair, else {} (dropped, so off)."""
    seen = environment_values(container)
    if not ari or any(seen.get(key) != {value} for key, value in OFFER_ARI_DELIVERY_ENV.items()):
        return {}
    return dict(OFFER_ARI_DELIVERY_ENV)


def availability_batch_settings(container, booking, ari):
    """The batch list when declared once next to a kept booking_ari pair and naming only distinct owned
    hotels, else {} (dropped, so no hotel is listed)."""
    values = environment_values(container).get(BATCH_IDS, set())
    if not ari or len(values) != 1:
        return {}
    [value] = values
    ids = value.split(",")
    owned = booking[OWNED_IDS].split(",") if booking.get(OWNED_IDS) else []
    if (not re.fullmatch(rf"{UUID}(?:,{UUID})*", value) or len(set(ids)) != len(ids)
            or not set(ids) <= set(owned) or RESERVED_PROPERTY_IDS.intersection(ids)):
        return {}
    return {BATCH_IDS: value}


def message_settings(container, booking):
    """The PMS Inbox message lists when each is declared at most once next to a kept claimed booking shape,
    naming distinct owned hotels (replies a subset of messages), else {} (both dropped, so no hotel)."""
    seen = environment_values(container)
    messages, replies = seen.get(MESSAGE_IDS, set()), seen.get(MESSAGE_REPLY_IDS, set())
    if not booking or len(messages) != 1 or len(replies) > 1:
        return {}
    owned = booking[OWNED_IDS].split(",") if booking.get(OWNED_IDS) else []
    lists = {}
    for name, values, allowed in ((MESSAGE_IDS, messages, owned), (MESSAGE_REPLY_IDS, replies, None)):
        if not values:
            continue
        [value] = values
        ids = value.split(",")
        allowed = allowed if allowed is not None else lists[MESSAGE_IDS].split(",")
        if (not re.fullmatch(rf"{UUID}(?:,{UUID})*", value) or len(set(ids)) != len(ids)
                or not set(ids) <= set(allowed) or RESERVED_PROPERTY_IDS.intersection(ids)):
            return {}
        lists[name] = value
    return lists


def ownership_settings(container, booking):
    """Ownership from claims when declared exactly next to a kept claimed booking shape, else {} (dropped,
    so the owned list alone)."""
    seen = environment_values(container)
    if not booking or any(seen.get(key) != {value} for key, value in OWNERSHIP_ENV.items()):
        return {}
    return dict(OWNERSHIP_ENV)


def pause_worker(task):
    if task.get("family") != "vayada-next-api":
        raise ValueError("Unexpected next API task family")
    containers = [c for c in task["containerDefinitions"] if c["name"] == "vayada-next-api"]
    if len(containers) != 1:
        raise ValueError("Expected exactly one next API container")
    container = containers[0]
    if not re.fullmatch(r"269416271598\.dkr\.ecr\.eu-west-1\.amazonaws\.com/vayada-next-api@sha256:[a-f0-9]{64}", container["image"]):
        raise ValueError("Paused recovery requires an immutable next API image")
    if any(s["name"] in MANAGED_ENV for s in container.get("secrets", [])):
        raise ValueError("Worker pause configuration cannot be overridden by a secret")
    booking = claimed_booking_settings(container)
    ari = claimed_ari_settings(container, booking)
    connection = connection_scope_declared(container)
    ownership = ownership_settings(container, booking)
    settings = {**PAUSED_ENV, **(CONNECTION_ENV if connection else {}),
                **booking, **ari, **offer_ari_delivery_settings(container, ari),
                **availability_batch_settings(container, booking, ari),
                **message_settings(container, booking), **ownership,
                **self_serve_settings(container, booking, ari, ownership, connection)}
    if environment_values(container).get(SELF_SERVE_BATCH, {"true"}) != {"true"}:
        settings[SELF_SERVE_BATCH] = "false"
    container["environment"] = [e for e in container.get("environment", []) if e["name"] not in MANAGED_ENV]
    container["environment"].extend({"name": key, "value": value} for key, value in settings.items())
    return task


def main():
    if os.environ.get("SERVICE") != "next-target-backend":
        return
    paths = [Path(os.environ["TASK_DEFINITION"])]
    if os.environ.get("ROLLBACK_TASK_DEFINITION"):
        paths.append(Path(os.environ["ROLLBACK_TASK_DEFINITION"]))
    # Validate both artifacts before changing either; no AWS operations here.
    tasks = [pause_worker(json.loads(path.read_text())) for path in paths]
    for path, task in zip(paths, tasks):
        path.write_text(json.dumps(task))


if __name__ == "__main__":
    main()
