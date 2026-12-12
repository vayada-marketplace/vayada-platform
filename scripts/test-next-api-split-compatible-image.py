#!/usr/bin/env python3
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
CHECK = ROOT / "scripts/assert-next-api-split-compatible-image.py"
RELEASE = "8c2cdef397522740c9fe7803efc2ed36d637bac5"
DIGEST = "sha256:b097e04a61d5bd3b5910bbf856f13849bddd7b66c5883a4e2e160e311737bfca"
VAY_2027_DIGEST = "sha256:3da7374232c46f29ee34ac1a8036f7b7abb1c0d4b6d10a1405552f12484b11a5"
VAY_846_RELEASE = "f0fdc908f9d30468beca555f8b90b884888f14fa"
VAY_846_DIGEST = "sha256:d13cb3df2eca9fddb3610f5de9ec586c77888c9688abd64bce495c9693187300"
VAY_1512_RELEASE = "e8105bdd75df3e92a0e5e9b5f7e5c85a005c9378"
VAY_1512_DIGEST = "sha256:b292f28ece5f94c46e4b601fdb9d87068d564a2e798b2124764d5a8fc854dfbd"


BATCH_IDS = "PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS"
AETHER = "66693053-997e-47d8-81e6-9297357cc58e"
TIGA = "e69e1898-67ce-4d5f-95b8-ede41a44e336"
MESSAGE_IDS = "PMS_CHANNEX_MESSAGE_PROPERTY_IDS"
MESSAGE_REPLY_IDS = "PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS"
BATCH_42_DIGEST = "sha256:1ed5bd83abc515e1d8756ae18754be3a21d70f3f42aba197a2b053f2886fda9a"
BATCH_43_DIGEST = "sha256:3fad831e2515bf8d6f84c8019433555a5d8f4988673c12450434a67d67b29cb6"


def planned_next_api(environment):
    definition = json.dumps([{"name": "vayada-next-api", "environment": environment}])
    return {"planned_values": {"root_module": {"resources": [{
        "address": 'aws_ecs_task_definition.services["next-target-backend"]',
        "values": {"container_definitions": definition}}]}}}


def run(service: str, repository: str, digest: str, tags: list[str], ongoing: bool | None = False, environment=None, secrets=None, current_image=None):
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / "image.json"
        path.write_text(json.dumps({"imageDetails": [{
            "imageDigest": digest, "imageTags": tags,
        }]}))
        args = ["python3", str(CHECK), service, repository, digest, str(path)]
        if ongoing is not None:
            current = Path(directory) / "current.json"
            current.write_text(json.dumps({"containerDefinitions": [{"name": "vayada-next-api", "image": current_image, "secrets": secrets or [], "environment": environment if environment is not None else [
                {"name": "FINANCE_EXPORT_WORKER_ENABLED", "value": str(ongoing).lower()},
                {"name": "FINANCE_EXPORT_WORKER_ACCEPTED_AFTER", "value": "2026-09-25T05:00:00.000Z" if ongoing else ""},
            ]}]}))
            args.append(str(current))
        return subprocess.run(
            args,
            capture_output=True,
            check=False,
            text=True,
        )


class CompatibleImageTest(unittest.TestCase):
    def test_retired_hotel_setup_caller_wiring_is_refused(self):
        base = [{"name": "FINANCE_EXPORT_WORKER_ENABLED", "value": "false"}]
        image = "269416271598.dkr.ecr.eu-west-1.amazonaws.com/vayada-next-api@" + DIGEST
        for prefix in ("HOTEL_SETUP_CREATION_COMMAND", "HOTEL_SETUP_COMMAND", "HOTEL_SETUP_LOGO_COMMAND", "HOTEL_SETUP_PROFILE_COMMAND"):
            for state in ("blocked", "enabled"):
                result = run("next-target-backend", "vayada-next-api", DIGEST, [], current_image=image,
                             environment=base + [{"name": prefix + "_ADMISSION", "value": state}])
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("hotel setup caller wiring is retired", result.stderr)
            self.assertNotEqual(run("next-target-backend", "vayada-next-api", DIGEST, [],
                                    environment=base + [{"name": prefix + "_ORIGIN", "value": "https://hotel-setup-property-command.vayada.com"}]).returncode, 0)
            for name in ("_INTERNAL_TOKEN", "_ADMISSION"):
                self.assertNotEqual(run("next-target-backend", "vayada-next-api", DIGEST, [], environment=base,
                                        secrets=[{"name": prefix + name, "valueFrom": "fixture"}]).returncode, 0)
        # An unrelated HOTEL_SETUP_* flag is not caller wiring.
        result = run("next-target-backend", "vayada-next-api", DIGEST, [],
                     environment=base + [{"name": "HOTEL_SETUP_UNRELATED_FLAG", "value": "true"}])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_accepts_reviewed_next_api_digest(self) -> None:
        reviewed = dict(
            line.split()
            for line in (ROOT / "scripts/next-api-split-compatible-images.txt").read_text().splitlines()
            if line and not line.startswith("#")
        )
        self.assertEqual(reviewed.get(VAY_1512_RELEASE), VAY_1512_DIGEST)
        self.assertEqual(
            run("next-target-backend", "vayada-next-api", DIGEST, [f"next-{RELEASE}"]).returncode,
            0,
        )
        self.assertEqual(
            run("next-target-backend", "vayada-next-api", VAY_2027_DIGEST, []).returncode,
            0,
        )
        self.assertEqual(
            run("next-target-backend", "vayada-next-api", VAY_846_DIGEST, [f"next-{VAY_846_RELEASE}"]).returncode,
            0,
        )
        self.assertEqual(
            run("next-target-backend", "vayada-next-api", VAY_1512_DIGEST, [f"next-{VAY_1512_RELEASE}"]).returncode,
            0,
        )

    def test_admission_helper_matches_the_reviewed_list(self) -> None:
        # The coordinated release workflow skips automatic deploys with this same rule.
        spec = importlib.util.spec_from_file_location("split_guard", CHECK)
        guard = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(guard)
        self.assertTrue(guard.is_admitted(DIGEST))
        self.assertTrue(guard.is_admitted(VAY_1512_DIGEST))
        self.assertFalse(guard.is_admitted("sha256:" + "a" * 64))
        self.assertFalse(guard.is_admitted(RELEASE))

    def test_rejects_unreviewed_digest_or_wrong_repository(self) -> None:
        self.assertNotEqual(
            run("next-target-backend", "vayada-next-api", "sha256:" + "a" * 64, ["next-old"]).returncode,
            0,
        )
        self.assertNotEqual(
            run("next-target-backend", "other", DIGEST, [f"next-{RELEASE}"]).returncode,
            0,
        )

    def test_ongoing_exports_reject_old_images_until_disabled(self) -> None:
        self.assertNotEqual(run("next-target-backend", "vayada-next-api", DIGEST, [], ongoing=True).returncode, 0)
        self.assertEqual(run("next-target-backend", "vayada-next-api", DIGEST, [], ongoing=False).returncode, 0)
        ongoing_digest = "sha256:32842b3741aed2856fd6256e184a388649ddffdb8689fb80cf881f75f9f7a576"
        self.assertEqual(run("next-target-backend", "vayada-next-api", ongoing_digest, [], ongoing=True).returncode, 0)
        self.assertEqual(run("next-target-backend", "vayada-next-api", VAY_846_DIGEST, [], ongoing=True).returncode, 0)
        self.assertEqual(run("next-target-backend", "vayada-next-api", VAY_1512_DIGEST, [], ongoing=True).returncode, 0)

    def test_rejects_ambiguous_or_missing_activation_configuration(self) -> None:
        enabled = {"name": "FINANCE_EXPORT_WORKER_ENABLED", "value": "true"}
        cutoff = {"name": "FINANCE_EXPORT_WORKER_ACCEPTED_AFTER", "value": "2026-09-25T05:00:00.000Z"}
        for env in ([], [enabled], [enabled, enabled, cutoff], [
            {"name": "FINANCE_EXPORT_WORKER_ENABLED", "value": "unknown"}, cutoff
        ], [enabled, cutoff, {"name": "FINANCE_EXPORT_WORKER_PROPERTY_ID", "value": "old-property"}]):
            self.assertNotEqual(run("next-target-backend", "vayada-next-api", DIGEST, [], ongoing=True, environment=env).returncode, 0)
        self.assertNotEqual(run("next-target-backend", "vayada-next-api", DIGEST, [], ongoing=False,
            secrets=[{"name": "FINANCE_EXPORT_WORKER_ENABLED", "valueFrom": "/unknown"}]).returncode, 0)

    def test_requires_task_definition(self) -> None:
        result = run("next-target-backend", "vayada-next-api", DIGEST, [], ongoing=None)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("usage:", result.stderr)

    def test_skips_unrelated_service(self) -> None:
        self.assertEqual(run("pms-backend", "other", "tag", []).returncode, 0)

    def scripts_with_claimed_images(self, directory: Path, digests: list[str], ari_digests: list[str] = (), delivery_digests: list[str] = (),
                                    batch_digests: list[str] = (), self_serve_digests: list[str] = ()) -> Path:
        for name in ("assert-next-api-split-compatible-image.py", "assert-planned-channex-claimed-image.py",
                     "next-api-split-compatible-images.txt", "next-api-ongoing-export-compatible-images.txt"):
            (directory / name).write_text((ROOT / "scripts" / name).read_text())
        (directory / "next-api-channex-claimed-compatible-images.txt").write_text(
            "# fixture\n" + "".join(f"{digest[7:47]} {digest}\n" for digest in digests))
        (directory / "next-api-channex-claimed-ari-compatible-images.txt").write_text(
            "# fixture\n" + "".join(f"{digest[7:47]} {digest}\n" for digest in ari_digests))
        (directory / "next-api-channex-delivery-worker-images.txt").write_text(
            "# fixture\n" + "".join(f"{digest[7:47]} {digest}\n" for digest in delivery_digests))
        (directory / "next-api-channex-batch-worker-images.txt").write_text(
            "# fixture\n" + "".join(f"{digest[7:47]} {digest}\n" for digest in batch_digests))
        (directory / "next-api-channex-self-serve-worker-images.txt").write_text(
            "# fixture\n" + "".join(f"{digest[7:47]} {digest}\n" for digest in self_serve_digests))
        return directory

    def test_self_serve_deploys_and_rolls_back_only_to_listed_images(self) -> None:
        # VAY-2656: an image whose boundary doesn't list a live self-serve grant refuses to start.
        global CHECK
        original = CHECK
        claimed = [{"name": "FINANCE_EXPORT_WORKER_ENABLED", "value": "false"}, {"name": "PMS_CHANNEX_SCOPE", "value": "claimed"},
                   {"name": "PMS_CHANNEX_ARI_SYNC_MODE", "value": "mutating"}]
        self_serve = claimed + [{"name": "PMS_CHANNEX_SELF_SERVE", "value": "true"}]
        with tempfile.TemporaryDirectory() as directory:
            CHECK = self.scripts_with_claimed_images(Path(directory), [DIGEST, VAY_846_DIGEST], [DIGEST, VAY_846_DIGEST],
                                                     self_serve_digests=[DIGEST]) / original.name
            try:
                def deploy(digest, environment, secrets=None):
                    return run("next-target-backend", "vayada-next-api", digest, [], environment=environment, secrets=secrets or [])
                result = deploy(DIGEST, self_serve)
                self.assertEqual(result.returncode, 0, result.stderr)
                # The same check runs for the rollback digest: an image off the self-serve list is refused.
                result = deploy(VAY_846_DIGEST, self_serve)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("set channex_self_serve false and revoke the self-serve worker grant", result.stderr)
                # Self-serve off: the list is not consulted.
                self.assertEqual(deploy(VAY_846_DIGEST, claimed).returncode, 0)
                # The switch is never a secret.
                self.assertNotEqual(deploy(DIGEST, claimed, [{"name": "PMS_CHANNEX_SELF_SERVE", "valueFrom": "x"}]).returncode, 0)
            finally:
                CHECK = original

    def test_batched_availability_deploys_and_rolls_back_only_to_listed_images(self) -> None:
        # VAY-2565: while a hotel is listed for batched availability, the digest must be on the batch worker list.
        global CHECK
        original = CHECK
        claimed = [{"name": "FINANCE_EXPORT_WORKER_ENABLED", "value": "false"}, {"name": "PMS_CHANNEX_SCOPE", "value": "claimed"},
                   {"name": "PMS_CHANNEX_ARI_SYNC_MODE", "value": "mutating"}]
        listed = claimed + [{"name": BATCH_IDS, "value": AETHER}]
        with tempfile.TemporaryDirectory() as directory:
            CHECK = self.scripts_with_claimed_images(Path(directory), [DIGEST], [DIGEST]) / original.name
            try:
                result = run("next-target-backend", "vayada-next-api", DIGEST, [], environment=listed)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("set channex_availability_batch_property_ids to []", result.stderr)
                # No hotel listed (absent or empty): the batch list is not consulted.
                self.assertEqual(run("next-target-backend", "vayada-next-api", DIGEST, [], environment=claimed).returncode, 0)
                empty = claimed + [{"name": BATCH_IDS, "value": ""}]
                self.assertEqual(run("next-target-backend", "vayada-next-api", DIGEST, [], environment=empty).returncode, 0)
            finally:
                CHECK = original
        with tempfile.TemporaryDirectory() as directory:
            CHECK = self.scripts_with_claimed_images(Path(directory), [DIGEST, VAY_846_DIGEST], [DIGEST, VAY_846_DIGEST],
                                                     batch_digests=[DIGEST]) / original.name
            try:
                result = run("next-target-backend", "vayada-next-api", DIGEST, [], environment=listed)
                self.assertEqual(result.returncode, 0, result.stderr)
                # The same check runs for the rollback digest: an image off the batch list is refused.
                self.assertNotEqual(run("next-target-backend", "vayada-next-api", VAY_846_DIGEST, [], environment=listed).returncode, 0)
                self.assertEqual(run("next-target-backend", "vayada-next-api", VAY_846_DIGEST, [], environment=claimed).returncode, 0)
                # A secret never carries the list.
                secret = [{"name": BATCH_IDS, "valueFrom": "x"}]
                result = run("next-target-backend", "vayada-next-api", DIGEST, [], environment=claimed, secrets=secret)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("batched Channex availability", result.stderr)
            finally:
                CHECK = original

    def test_message_lists_deploy_and_roll_back_only_to_images_from_batch_42(self) -> None:
        # VAY-2605: while a hotel is on a message list, only images listed from batch 42 on deploy or roll back.
        global CHECK
        original = CHECK
        claimed = [{"name": "FINANCE_EXPORT_WORKER_ENABLED", "value": "false"}, {"name": "PMS_CHANNEX_SCOPE", "value": "claimed"}]
        listed = claimed + [{"name": MESSAGE_IDS, "value": f"{TIGA},{AETHER}"}, {"name": MESSAGE_REPLY_IDS, "value": f"{TIGA},{AETHER}"}]
        with tempfile.TemporaryDirectory() as directory:
            CHECK = self.scripts_with_claimed_images(Path(directory), [DIGEST, BATCH_42_DIGEST, BATCH_43_DIGEST]) / original.name
            try:
                for digest in (BATCH_42_DIGEST, BATCH_43_DIGEST):
                    result = run("next-target-backend", "vayada-next-api", digest, [], environment=listed)
                    self.assertEqual(result.returncode, 0, result.stderr)
                # Rolling back to an image from before batch 42 is refused while a hotel is listed.
                result = run("next-target-backend", "vayada-next-api", DIGEST, [], environment=listed)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("set channex_message_property_ids and channex_message_reply_property_ids to []", result.stderr)
                self.assertIn("messaging_app_installed false", result.stderr)
                # Either list alone guards.
                replies = claimed + [{"name": MESSAGE_REPLY_IDS, "value": TIGA}]
                self.assertNotEqual(run("next-target-backend", "vayada-next-api", DIGEST, [], environment=replies).returncode, 0)
                # No hotel listed (absent or empty): any claimed image deploys.
                self.assertEqual(run("next-target-backend", "vayada-next-api", DIGEST, [], environment=claimed).returncode, 0)
                empty = claimed + [{"name": MESSAGE_IDS, "value": ""}, {"name": MESSAGE_REPLY_IDS, "value": ""}]
                self.assertEqual(run("next-target-backend", "vayada-next-api", DIGEST, [], environment=empty).returncode, 0)
                # A secret never carries the lists.
                secret = [{"name": MESSAGE_IDS, "valueFrom": "x"}]
                result = run("next-target-backend", "vayada-next-api", BATCH_43_DIGEST, [], environment=claimed, secrets=secret)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Booking.com/Airbnb messages support", result.stderr)
            finally:
                CHECK = original
        with tempfile.TemporaryDirectory() as directory:
            # A claimed list without the batch 42 image refuses every image while a hotel is listed.
            CHECK = self.scripts_with_claimed_images(Path(directory), [DIGEST, BATCH_43_DIGEST]) / original.name
            try:
                self.assertNotEqual(run("next-target-backend", "vayada-next-api", BATCH_43_DIGEST, [], environment=listed).returncode, 0)
            finally:
                CHECK = original

    def test_offer_ari_delivery_deploys_only_listed_images(self) -> None:
        # VAY-2108 D3: with delivery on, the digest must also be on the delivery-worker list.
        global CHECK
        original = CHECK
        delivery = [{"name": "FINANCE_EXPORT_WORKER_ENABLED", "value": "false"}, {"name": "PMS_CHANNEX_SCOPE", "value": "claimed"},
                    {"name": "PMS_CHANNEX_ARI_SYNC_MODE", "value": "mutating"}, {"name": "PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED", "value": "true"}]
        with tempfile.TemporaryDirectory() as directory:
            CHECK = self.scripts_with_claimed_images(Path(directory), [DIGEST], [DIGEST]) / original.name
            try:
                result = run("next-target-backend", "vayada-next-api", DIGEST, [], environment=delivery)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("without Channex offer ARI delivery support", result.stderr)
                off = delivery[:3] + [{"name": "PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED", "value": "false"}]
                self.assertEqual(run("next-target-backend", "vayada-next-api", DIGEST, [], environment=off).returncode, 0)
            finally:
                CHECK = original
        with tempfile.TemporaryDirectory() as directory:
            CHECK = self.scripts_with_claimed_images(Path(directory), [DIGEST], [DIGEST], [DIGEST]) / original.name
            try:
                result = run("next-target-backend", "vayada-next-api", DIGEST, [], environment=delivery)
                self.assertEqual(result.returncode, 0, result.stderr)
            finally:
                CHECK = original

    def test_claimed_channex_scope_deploys_and_rolls_back_only_to_listed_images(self) -> None:
        # VAY-2108: the current task declares the claimed scope; the guard runs for the deploy and the rollback digest.
        claimed = [{"name": "FINANCE_EXPORT_WORKER_ENABLED", "value": "false"}, {"name": "PMS_CHANNEX_SCOPE", "value": "claimed"}]
        result = run("next-target-backend", "vayada-next-api", DIGEST, [], environment=claimed)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("set channex_claimed_scope off", result.stderr)
        self.assertEqual(run("next-target-backend", "vayada-next-api", DIGEST, [], environment=claimed[:1]).returncode, 0)
        global CHECK
        original = CHECK
        with tempfile.TemporaryDirectory() as directory:
            CHECK = self.scripts_with_claimed_images(Path(directory), [DIGEST]) / original.name
            try:
                result = run("next-target-backend", "vayada-next-api", DIGEST, [], environment=claimed)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotEqual(run("next-target-backend", "vayada-next-api", VAY_846_DIGEST, [], environment=claimed).returncode, 0)
                # P2: with ARI sync mutating under the claimed scope, the digest must also be on the claimed-ARI list.
                booking_ari = claimed + [{"name": "PMS_CHANNEX_ARI_SYNC_MODE", "value": "mutating"}]
                result = run("next-target-backend", "vayada-next-api", DIGEST, [], environment=booking_ari)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("without claimed Channex ARI support", result.stderr)
                self.assertEqual(run("next-target-backend", "vayada-next-api", DIGEST, [], environment=claimed + [{"name": "PMS_CHANNEX_ARI_SYNC_MODE", "value": "observe_only"}]).returncode, 0)
                # Provisioning mutating alone is the same stage for the image: a booking-only image refuses it.
                provisioning = claimed + [{"name": "PMS_CHANNEX_PROVISIONING_MODE", "value": "mutating"}]
                self.assertIn("without claimed Channex ARI support", run("next-target-backend", "vayada-next-api", DIGEST, [], environment=provisioning).stderr)
            finally:
                CHECK = original
        with tempfile.TemporaryDirectory() as directory:
            CHECK = self.scripts_with_claimed_images(Path(directory), [DIGEST, VAY_846_DIGEST], [DIGEST]) / original.name
            try:
                self.assertEqual(run("next-target-backend", "vayada-next-api", DIGEST, [], environment=booking_ari).returncode, 0)
                self.assertNotEqual(run("next-target-backend", "vayada-next-api", VAY_846_DIGEST, [], environment=booking_ari).returncode, 0)
                self.assertEqual(run("next-target-backend", "vayada-next-api", VAY_846_DIGEST, [], environment=claimed).returncode, 0)
            finally:
                CHECK = original

    def test_planned_claimed_scope_requires_a_listed_running_image(self) -> None:
        def plan(environment):
            definition = json.dumps([{"name": "vayada-next-api", "environment": environment}])
            return {"planned_values": {"root_module": {"resources": [{
                "address": 'aws_ecs_task_definition.services["next-target-backend"]',
                "values": {"container_definitions": definition}}]}}}
        def tasks(*digests):
            return {"tasks": [{"containers": [{"name": "vayada-next-api", "imageDigest": d}]} for d in digests]}
        claimed = [{"name": "PMS_CHANNEX_SCOPE", "value": "claimed"}]
        booking_ari = claimed + [{"name": "PMS_CHANNEX_ARI_SYNC_MODE", "value": "mutating"}]
        ari_only = [{"name": "PMS_CHANNEX_ARI_SYNC_MODE", "value": "mutating"}]
        provisioning = claimed + [{"name": "PMS_CHANNEX_PROVISIONING_MODE", "value": "mutating"}]
        with tempfile.TemporaryDirectory() as directory:
            folder = self.scripts_with_claimed_images(Path(directory), [DIGEST, VAY_846_DIGEST], [DIGEST])
            def check(planned, running):
                (folder / "plan.json").write_text(json.dumps(planned))
                (folder / "running.json").write_text(json.dumps(running))
                return subprocess.run(["python3", str(folder / "assert-planned-channex-claimed-image.py"),
                                       str(folder / "plan.json"), str(folder / "running.json")], capture_output=True, text=True)
            self.assertEqual(check(plan([]), tasks(VAY_1512_DIGEST)).returncode, 0)
            self.assertEqual(check(plan(claimed), tasks(DIGEST)).returncode, 0)
            self.assertEqual(check(plan(claimed), tasks(VAY_846_DIGEST)).returncode, 0)
            # P2: booking_ari needs the running image on the claimed-ARI list too. An ARI (or provisioning)
            # mutating plan without the claimed scope is held to the same lists; nothing else inspects the
            # planned shape, so the lists are the only guard before the image refuses it at startup.
            self.assertEqual(check(plan(booking_ari), tasks(DIGEST)).returncode, 0)
            self.assertEqual(check(plan(provisioning), tasks(DIGEST)).returncode, 0)
            self.assertEqual(check(plan(claimed + [{"name": "PMS_CHANNEX_ARI_SYNC_MODE", "value": "observe_only"}]), tasks(VAY_846_DIGEST)).returncode, 0)
            for planned, running in ((plan(claimed), tasks(VAY_1512_DIGEST)), (plan(claimed), tasks(DIGEST, VAY_1512_DIGEST)),
                                     (plan(claimed), tasks()), ({"planned_values": {}}, tasks(DIGEST)), (plan(claimed), {}),
                                     (plan(booking_ari), tasks(VAY_846_DIGEST)), (plan(booking_ari), tasks(DIGEST, VAY_846_DIGEST)),
                                     (plan(ari_only), tasks(VAY_1512_DIGEST)), (plan(ari_only), tasks(VAY_846_DIGEST)),
                                     (plan(provisioning), tasks(VAY_846_DIGEST))):
                result = check(planned, running)
                self.assertNotEqual(result.returncode, 0, (planned, running))
                self.assertIn("claimed Channex image check failed", result.stderr)

    def test_planned_claimed_ari_stage_is_read_from_the_plan(self) -> None:
        # VAY-2108 P2: tf-apply reruns the claimed worker preflight exactly when the plan declares the ARI stage.
        def plan(environment):
            definition = json.dumps([{"name": "vayada-next-api", "environment": environment}])
            return {"planned_values": {"root_module": {"resources": [{
                "address": 'aws_ecs_task_definition.services["next-target-backend"]',
                "values": {"container_definitions": definition}}]}}}
        def check(planned):
            with tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "plan.json"
                path.write_text(json.dumps(planned))
                return subprocess.run(["python3", str(ROOT / "scripts/planned-channex-claimed-ari.py"), str(path)],
                                      capture_output=True, text=True)
        claimed = [{"name": "PMS_CHANNEX_SCOPE", "value": "claimed"}]
        pair = [{"name": "PMS_CHANNEX_ARI_SYNC_MODE", "value": "mutating"}, {"name": "PMS_CHANNEX_PROVISIONING_MODE", "value": "mutating"}]
        for environment, expected in (
            ([], "false"), (claimed, "false"),
            (claimed + [{"name": "PMS_CHANNEX_ARI_SYNC_MODE", "value": "observe_only"}], "false"),
            (claimed + pair, "true"), (pair, "true"), (claimed + pair[:1], "true"), (claimed + pair[1:], "true"),
        ):
            result = check(plan(environment))
            self.assertEqual((result.returncode, result.stdout.strip()), (0, expected), (environment, result.stderr))
        for planned in ({"planned_values": {}}, plan(claimed + [{"name": "PMS_CHANNEX_ARI_SYNC_MODE", "value": "yes"}]),
                        {"planned_values": {"root_module": {"resources": []}}}):
            result = check(planned)
            self.assertNotEqual(result.returncode, 0, planned)
            self.assertIn("claimed Channex ARI plan check failed", result.stderr)

    def test_planned_batch_list_requires_a_listed_running_image(self) -> None:
        # VAY-2565: tf-apply rolls a planned batch list out on the running image, which must be on the batch list.
        def tasks(*digests):
            return {"tasks": [{"containers": [{"name": "vayada-next-api", "imageDigest": d}]} for d in digests]}
        claimed = [{"name": "PMS_CHANNEX_SCOPE", "value": "claimed"}, {"name": "PMS_CHANNEX_ARI_SYNC_MODE", "value": "mutating"}]
        listed = claimed + [{"name": BATCH_IDS, "value": AETHER}]
        with tempfile.TemporaryDirectory() as directory:
            folder = self.scripts_with_claimed_images(Path(directory), [DIGEST, VAY_846_DIGEST], [DIGEST, VAY_846_DIGEST],
                                                      batch_digests=[DIGEST])
            def check(planned, running):
                (folder / "plan.json").write_text(json.dumps(planned))
                (folder / "running.json").write_text(json.dumps(running))
                return subprocess.run(["python3", str(folder / "assert-planned-channex-claimed-image.py"),
                                       str(folder / "plan.json"), str(folder / "running.json")], capture_output=True, text=True)
            self.assertEqual(check(planned_next_api(listed), tasks(DIGEST)).returncode, 0)
            self.assertEqual(check(planned_next_api(claimed), tasks(VAY_846_DIGEST)).returncode, 0)
            self.assertEqual(check(planned_next_api(claimed + [{"name": BATCH_IDS, "value": ""}]), tasks(VAY_846_DIGEST)).returncode, 0)
            for planned, running in ((planned_next_api(listed), tasks(VAY_846_DIGEST)), (planned_next_api(listed), tasks(DIGEST, VAY_846_DIGEST)),
                                     (planned_next_api(listed), tasks()), (planned_next_api([{"name": BATCH_IDS, "value": AETHER}]), tasks(VAY_1512_DIGEST))):
                result = check(planned, running)
                self.assertNotEqual(result.returncode, 0, (planned, running))
                self.assertIn("claimed Channex image check failed", result.stderr)
            self.assertIn("batch-capable image", check(planned_next_api(listed), tasks(VAY_846_DIGEST)).stderr)

    def test_planned_batch_list_is_read_from_the_plan(self) -> None:
        # VAY-2565: tf-apply reruns the batch worker preflight exactly when the plan lists a hotel.
        def check(planned):
            with tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "plan.json"
                path.write_text(json.dumps(planned))
                return subprocess.run(["python3", str(ROOT / "scripts/planned-channex-availability-batch.py"), str(path)],
                                      capture_output=True, text=True)
        claimed = [{"name": "PMS_CHANNEX_SCOPE", "value": "claimed"}, {"name": "PMS_CHANNEX_ARI_SYNC_MODE", "value": "mutating"}]
        def batch(value):
            return {"name": BATCH_IDS, "value": value}
        for environment, expected in (([], "false"), (claimed, "false"), (claimed + [batch("")], "false"),
                                      (claimed + [batch(AETHER)], "true"), (claimed + [batch(f"{AETHER},{TIGA}")], "true")):
            result = check(planned_next_api(environment))
            self.assertEqual((result.returncode, result.stdout.strip()), (0, expected), (environment, result.stderr))
        for planned in ({"planned_values": {}}, {"planned_values": {"root_module": {"resources": []}}},
                        planned_next_api(claimed + [batch(AETHER.upper())]), planned_next_api(claimed + [batch(f"{AETHER},")]),
                        planned_next_api(claimed + [batch(AETHER), batch(TIGA)])):
            result = check(planned)
            self.assertNotEqual(result.returncode, 0, planned)
            self.assertIn("Channex batch plan check failed", result.stderr)

    def test_held_next_api_refuses_a_changed_batch_list_before_the_apply(self) -> None:
        # VAY-2565: while next-api is held, a listing (or its undo) would never reach it; tf-apply fails first.
        def check(planned, serving):
            with tempfile.TemporaryDirectory() as directory:
                plan_path, serving_path = Path(directory) / "plan.json", Path(directory) / "serving.json"
                plan_path.write_text(json.dumps(planned))
                serving_path.write_text(json.dumps(serving))
                return subprocess.run(["python3", str(ROOT / "scripts/planned-channex-availability-batch.py"), str(plan_path),
                                       "--held", str(serving_path)], capture_output=True, text=True)
        def serving(environment, secrets=()):
            return {"taskDefinition": {"containerDefinitions": [{"name": "vayada-next-api", "environment": environment,
                                                                 "secrets": list(secrets)}]}}
        claimed = [{"name": "PMS_CHANNEX_SCOPE", "value": "claimed"}, {"name": "PMS_CHANNEX_ARI_SYNC_MODE", "value": "mutating"}]
        aether = [{"name": BATCH_IDS, "value": AETHER}]
        both = [{"name": BATCH_IDS, "value": f"{AETHER},{TIGA}"}]
        # Unchanged lists pass, so unrelated infra applies during a hold.
        for planned, current in ((claimed, claimed), (claimed + aether, claimed + aether), (claimed, claimed + [{"name": BATCH_IDS, "value": ""}])):
            result = check(planned_next_api(planned), serving(current))
            self.assertEqual(result.returncode, 0, (planned, current, result.stderr))
        # Listing, the undo, or another hotel during a hold fail before the apply.
        for planned, current in ((claimed + aether, claimed), (claimed, claimed + aether), (claimed + both, claimed + aether)):
            result = check(planned_next_api(planned), serving(current))
            self.assertNotEqual(result.returncode, 0, (planned, current))
            self.assertIn("resume next-api first", result.stderr)
        # An unreadable serving definition or a list from a secret fails closed.
        for current in ({"taskDefinition": {}}, serving(claimed, [{"name": BATCH_IDS, "valueFrom": "x"}]),
                        {"taskDefinition": {"containerDefinitions": []}}):
            result = check(planned_next_api(claimed), current)
            self.assertNotEqual(result.returncode, 0, current)
            self.assertIn("unreadable", result.stderr)

    def test_channex_image_lists_nest_in_the_split_list(self) -> None:
        # VAY-2108: every claimed-ARI image is claimed-capable, every claimed-capable and claimed-worker image is
        # split-compatible; a line is "<app sha> <digest>". Admitting an image means adding it to each list it needs.
        def listed(name):
            lines = [line for line in (ROOT / "scripts" / name).read_text().splitlines() if line.strip() and not line.startswith("#")]
            for line in lines:
                self.assertRegex(line, r"^[0-9a-f]{40} sha256:[0-9a-f]{64}$", (name, line))
            return {tuple(line.split()) for line in lines}
        split = listed("next-api-split-compatible-images.txt")
        claimed = listed("next-api-channex-claimed-compatible-images.txt")
        self.assertTrue(listed("next-api-channex-claimed-ari-compatible-images.txt") <= claimed)
        self.assertTrue(claimed <= split)
        self.assertTrue(listed("next-api-channex-claimed-worker-images.txt") <= split)
        # D3: the delivery worker list (images whose boundary accepts the 0520 delivery tables) nests the same way.
        self.assertTrue(listed("next-api-channex-delivery-worker-images.txt") <= split)
        # VAY-2565: the batch worker list (images whose boundary accepts the post-0561 database) too.
        self.assertTrue(listed("next-api-channex-batch-worker-images.txt") <= split)
        # VAY-2656: the self-serve worker list (images whose boundary lists the 0580 mapping insert) too.
        self.assertTrue(listed("next-api-channex-self-serve-worker-images.txt") <= split)
        # VAY-2605: the message guard counts from the batch 42 image, which must stay on the claimed list.
        self.assertIn(BATCH_42_DIGEST, {digest for _, digest in claimed})

    def test_logo_image_has_split_and_ongoing_export_attestations(self):
        source = "3efb2195a823f40b7cd5a716db5bf08ac3fe90ad"
        digest = "sha256:18fa7587a09fa58916e734ea9c3b2d38c274783bc98d793308cc2f122d688965"
        for name in ("next-api-split-compatible-images.txt", "next-api-ongoing-export-compatible-images.txt"):
            approved = dict(line.split() for line in (ROOT / "scripts" / name).read_text().splitlines()
                            if line.strip() and not line.startswith("#"))
            self.assertEqual(approved.get(source), digest)
        result = run("next-target-backend", "vayada-next-api", digest, [], ongoing=True)
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
