#!/usr/bin/env python3
import json
from datetime import datetime
from pathlib import Path
import re
import sys


EXPECTED_REPOSITORY = "vayada-next-api"
DIGEST = re.compile(r"^sha256:[0-9a-f]{64}$")
COMPATIBLE_IMAGES = dict(
    line.split()
    for line in Path(__file__).with_name("next-api-split-compatible-images.txt")
    .read_text()
    .splitlines()
    if line.strip() and not line.startswith("#")
)


# VAY-2605: release batch 42 (app 1a0b372c2) is the first next-api image with the Booking.com/Airbnb message
# lists and the Inbox reply gate. The claimed image list grows in release order, so every image listed from
# this one on supports them.
FIRST_MESSAGE_IMAGE = "sha256:1ed5bd83abc515e1d8756ae18754be3a21d70f3f42aba197a2b053f2886fda9a"
MESSAGE_LISTS = ("PMS_CHANNEX_MESSAGE_PROPERTY_IDS", "PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS")


def fail(message: str) -> None:
    raise SystemExit(f"next-api split launcher guard failed: {message}")


def is_admitted(digest: str) -> bool:
    """Whether a reviewed admission lists the digest as split-launcher compatible."""
    return digest in COMPATIBLE_IMAGES.values()


def main() -> None:
    if len(sys.argv) != 6:
        fail("usage: <service> <repository> <digest> <ecr-image-details.json> <current-task.json>")
    service, repository, digest, document_path = sys.argv[1:5]
    if service != "next-target-backend":
        print("next-api split launcher guard skipped for unrelated service")
        return
    if repository != EXPECTED_REPOSITORY:
        fail("next-target-backend must use the exact vayada-next-api repository")
    if not DIGEST.fullmatch(digest):
        fail("image digest is invalid")
    details = json.loads(Path(document_path).read_text()).get("imageDetails", [])
    matches = [item for item in details if item.get("imageDigest") == digest]
    if len(matches) != 1:
        fail("ECR did not return exactly one matching image")
    if not is_admitted(digest):
        fail("digest has no reviewed immutable split-launcher attestation")
    current = json.loads(Path(sys.argv[5]).read_text())
    current = current.get("taskDefinition", current)
    containers = [c for c in current["containerDefinitions"] if c["name"] == "vayada-next-api"]
    if len(containers) != 1:
        fail("current task must have one next-api container")
    environment = containers[0].get("environment", [])
    # VAY-2056 retired the private hotel setup services and their caller wiring.
    retired = ("HOTEL_SETUP_CREATION_COMMAND_", "HOTEL_SETUP_COMMAND_", "HOTEL_SETUP_LOGO_COMMAND_", "HOTEL_SETUP_PROFILE_COMMAND_")
    if any(str(item.get("name", "")).startswith(retired) for item in environment + containers[0].get("secrets", [])):
        fail("hotel setup caller wiring is retired; deploy from a task definition without it")
    flags = [e.get("value") for e in environment if e.get("name") == "FINANCE_EXPORT_WORKER_ENABLED"]
    reserved = {"FINANCE_EXPORT_WORKER_ENABLED", "FINANCE_EXPORT_WORKER_ACCEPTED_AFTER", "FINANCE_EXPORT_WORKER_PROPERTY_ID", "FINANCE_EXPORT_WORKER_EXPORT_ID"}
    if len(flags) != 1 or flags[0] not in {"true", "false"} or any(s.get("name") in reserved for s in containers[0].get("secrets", [])):
        fail("current export enablement must be explicit and unambiguous")
    if flags[0] == "true":
        cutoffs = [e.get("value") for e in environment if e.get("name") == "FINANCE_EXPORT_WORKER_ACCEPTED_AFTER"]
        try:
            if len(cutoffs) != 1 or datetime.strptime(cutoffs[0], "%Y-%m-%dT%H:%M:%S.%fZ").isoformat(timespec="milliseconds") + "Z" != cutoffs[0]:
                raise ValueError()
        except (TypeError, ValueError):
            fail("enabled exports require a canonical fixed cutoff")
        if any(e.get("name") in {"FINANCE_EXPORT_WORKER_PROPERTY_ID", "FINANCE_EXPORT_WORKER_EXPORT_ID"} and e.get("value") for e in environment):
            fail("ongoing exports must not carry bounded scopes")
        supported = dict(line.split() for line in Path(__file__).with_name("next-api-ongoing-export-compatible-images.txt").read_text().splitlines() if line.strip() and not line.startswith("#"))
        if digest not in supported.values():
            fail("disable ongoing exports before deploying an older image")
    # VAY-2108: an image that predates the claimed Channex scope refuses it at startup.
    if any(e.get("name") == "PMS_CHANNEX_SCOPE" for e in environment):
        claimed = dict(line.split() for line in Path(__file__).with_name("next-api-channex-claimed-compatible-images.txt").read_text().splitlines() if line.strip() and not line.startswith("#"))
        if digest not in claimed.values():
            fail("set channex_claimed_scope off before deploying an image without claimed Channex support")
        # P2: the booking_ari stage (ARI sync and provisioning mutating under the claimed scope) needs a
        # claimed-ARI-capable image; a booking-only image refuses either mode mutating.
        if any(e.get("name") in {"PMS_CHANNEX_ARI_SYNC_MODE", "PMS_CHANNEX_PROVISIONING_MODE"} and e.get("value") == "mutating" for e in environment):
            claimed_ari = dict(line.split() for line in Path(__file__).with_name("next-api-channex-claimed-ari-compatible-images.txt").read_text().splitlines() if line.strip() and not line.startswith("#"))
            if digest not in claimed_ari.values():
                fail("set channex_claimed_scope booking or off before deploying an image without claimed Channex ARI support")
        # D3: ongoing offer ARI delivery needs an image whose worker boundary knows the delivery tables.
        if any(e.get("name") == "PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED" and e.get("value") == "true" for e in environment):
            delivery = dict(line.split() for line in Path(__file__).with_name("next-api-channex-delivery-worker-images.txt").read_text().splitlines() if line.strip() and not line.startswith("#"))
            if digest not in delivery.values():
                fail("set channex_offer_ari_delivery_enabled false before deploying an image without Channex offer ARI delivery support")
    # VAY-2565: while a hotel is listed for batched availability, the worker boundary needs the batch
    # grant, which is admitted per image: only images on the batch list deploy (or roll back).
    batch_secret = any(s.get("name") == "PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS" for s in containers[0].get("secrets", []))
    if batch_secret or any(e.get("name") == "PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS" and e.get("value") for e in environment):
        batch = dict(line.split() for line in Path(__file__).with_name("next-api-channex-batch-worker-images.txt").read_text().splitlines() if line.strip() and not line.startswith("#"))
        if batch_secret or digest not in batch.values():
            fail("set channex_availability_batch_property_ids to [] before deploying an image without batched Channex availability support")
    # VAY-2656: while self-serve set-up is on, the worker login holds the self-serve grants. An image that
    # doesn't list them in its worker boundary refuses to start, so only images on the self-serve list
    # deploy (or roll back). Once a new self-serve grant is live, the images before it leave that list.
    self_serve_secret = any(s.get("name") == "PMS_CHANNEX_SELF_SERVE" for s in containers[0].get("secrets", []))
    if self_serve_secret or any(e.get("name") == "PMS_CHANNEX_SELF_SERVE" and e.get("value") for e in environment):
        self_serve = dict(line.split() for line in Path(__file__).with_name("next-api-channex-self-serve-worker-images.txt").read_text().splitlines() if line.strip() and not line.startswith("#"))
        if self_serve_secret or digest not in self_serve.values():
            fail("set channex_self_serve false and revoke the self-serve worker grant before deploying an image that is not on the self-serve worker list")
    # VAY-2605: while a hotel is on the message lists, its Channex connection has the Messages app flag
    # (0564) and staff reply from the Inbox. An older image ignores the lists and offers a reply box that
    # fails on send, so only images from release batch 42 on deploy (or roll back).
    message_secret = any(s.get("name") in MESSAGE_LISTS for s in containers[0].get("secrets", []))
    if message_secret or any(e.get("name") in MESSAGE_LISTS and e.get("value") for e in environment):
        claimed_order = [line.split()[1] for line in Path(__file__).with_name("next-api-channex-claimed-compatible-images.txt").read_text().splitlines() if line.strip() and not line.startswith("#")]
        supported = claimed_order[claimed_order.index(FIRST_MESSAGE_IMAGE):] if FIRST_MESSAGE_IMAGE in claimed_order else []
        if message_secret or digest not in supported:
            fail("set channex_message_property_ids and channex_message_reply_property_ids to [] and set messaging_app_installed false on those hotels' Channex connections before deploying an image without Booking.com/Airbnb messages support")
    print("next-api split launcher guard passed")


if __name__ == "__main__":
    main()
