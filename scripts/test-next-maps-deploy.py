"""Offline deployment guards; never calls AWS or the owner API."""
import io
import os
import subprocess
import contextlib
import pathlib
import json
import urllib.error
import runpy
import unittest
from unittest.mock import MagicMock, patch

api = runpy.run_path(str(pathlib.Path(__file__).with_name("deploy-next-maps-canary.py")))


class DeploymentGuards(unittest.TestCase):
    def test_alert_receiver_uses_separate_secret_and_receipt_only_mode(self):
        source = {"environment": [
            {"name": "CHANNEX_WEBHOOK_SECRET", "value": "stale"},
            {"name": "CHANNEX_WEBHOOK_INTAKE_MODE", "value": "mutating"},
            {"name": "CHANNEX_REVIEW_WEBHOOK_INTAKE_MODE", "value": "mutating"},
            {"name": "API_BACKGROUND_WORKERS_ENABLED", "value": "false"}],
            "secrets": [{"name": "CHANNEX_API_KEY", "valueFrom": api["CHANNEX_SECRET"]},
                        {"name": "CHANNEX_WEBHOOK_SECRET", "valueFrom": "production"}]}
        api["configure_channex_alerts"](source)
        first = json.loads(json.dumps(source))
        api["configure_channex_alerts"](source)
        self.assertEqual(source, first)
        self.assertEqual({e["name"]: e["value"] for e in source["environment"]},
                         {"API_BACKGROUND_WORKERS_ENABLED": "false", "CHANNEX_WEBHOOK_INTAKE_MODE": "observe_only", "CHANNEX_REVIEW_WEBHOOK_INTAKE_MODE": "observe_only"})
        self.assertEqual(source["secrets"], [
            {"name": "CHANNEX_API_KEY", "valueFrom": api["CHANNEX_SECRET"]},
            {"name": "CHANNEX_WEBHOOK_SECRET", "valueFrom": api["CHANNEX_WEBHOOK_SECRET"]}])

    def test_all_canary_deployments_drop_production_webhook_credentials(self):
        main = api["main"]
        for extra in ([], ["--channex-staging"], ["--channex-staging", "--channex-staging-alerts"]):
            source = {
                "name": "vayada-next-api",
                "environment": [
                    {"name": "PUBLIC_HOTEL_PROFILE_SOURCE", "value": "target"},
                    {"name": "CHANNEX_WEBHOOK_SECRET", "value": "production-inline"},
                    {"name": "CHANNEX_REVIEW_WEBHOOK_INTAKE_MODE", "value": "mutating"},
                ],
                "secrets": [
                    {"name": "CHANNEX_WEBHOOK_SECRET", "valueFrom": "production-token"},
                    {"name": "CHANNEX_REVIEW_WEBHOOK_INTAKE_MODE", "valueFrom": "production-mode"},
                ],
            }
            captured = []
            def aws(service, op, **kwargs):
                if op == "get-caller-identity":
                    return {"Account": api["ACCOUNT"]}
                if op == "describe-services":
                    return {"services": [{"taskDefinition": "baseline"}] if kwargs["services"] == ["vayada-next-api-service"] else []}
                if op == "describe-task-definition":
                    return {"taskDefinition": {"containerDefinitions": [source]}}
                if op == "describe-target-groups":
                    return {"TargetGroups": []}
                if op == "describe-rules":
                    return {"Rules": [{"Priority": "100", "Conditions": [{"Field": "host-header", "HostHeaderConfig": {"Values": ["next-api.vayada.com"]}}]}]}
                if op == "describe-images":
                    return {"imageDetails": [{"imageDigest": "sha256:" + "b" * 64}]}
                if op == "describe-parameters":
                    return {"Parameters": [{"Type": "SecureString"}]}
                if op == "register-task-definition":
                    captured.append(kwargs["containerDefinitions"][0])
                    raise RuntimeError("stop before deployment")
                raise AssertionError(op)
            with self.subTest(options=extra), patch.dict(main.__globals__, {"aws": aws}), patch("sys.argv", ["deploy", "--image-sha", "next-" + "a" * 40, *extra]), contextlib.redirect_stdout(io.StringIO()):
                with self.assertRaisesRegex(RuntimeError, "stop before deployment"):
                    main()
            self.assertEqual(len(captured), 1)
            container = captured[0]
            self.assertEqual([e for e in container["environment"] if e["name"] == "CHANNEX_REVIEW_WEBHOOK_INTAKE_MODE"],
                             [{"name": "CHANNEX_REVIEW_WEBHOOK_INTAKE_MODE", "value": "observe_only"}])
            self.assertFalse(any(e["name"] == "CHANNEX_WEBHOOK_SECRET" for e in container["environment"]))
            self.assertFalse(any(e["name"] == "CHANNEX_REVIEW_WEBHOOK_INTAKE_MODE" for e in container["secrets"]))
            self.assertEqual([e for e in container["secrets"] if e["name"] == "CHANNEX_WEBHOOK_SECRET"],
                             [{"name": "CHANNEX_WEBHOOK_SECRET", "valueFrom": api["CHANNEX_WEBHOOK_SECRET"]}] if "--channex-staging-alerts" in extra else [])

    def claimed_production_source(self):
        # VAY-2108: production next-api once channex_claimed_scope = "booking".
        env = {"PUBLIC_HOTEL_PROFILE_SOURCE": "target", "CHANNEX_API_BASE_URL": "https://app.channex.io",
               "CHANNEX_WEBHOOK_INTAKE_MODE": "observe_only", "PMS_CHANNEX_WORKER_ENABLED": "true",
               "PMS_CHANNEX_CONNECTION_MODE": "mutating", "PMS_CHANNEX_BOOKING_SYNC_MODE": "mutating",
               "PMS_CHANNEX_SCOPE": "claimed", "PMS_CHANNEX_OWNED_PROPERTY_IDS": "0f0e2b9c-1d3a-4c5b-8e7f-1a2b3c4d5e6f",
               "CHANNEX_ADMIN_MANUAL_BOOKING_SYNC_MODE": "target-owned"}
        return {"name": "vayada-next-api", "environment": [{"name": k, "value": v} for k, v in env.items()], "secrets": [
            {"name": "CHANNEX_API_KEY", "valueFrom": "production-key"},
            {"name": "CHANNEX_WEBHOOK_SECRET", "valueFrom": "production-token"},
            {"name": api["CHANNEX_WORKER_SECRET_NAME"], "valueFrom": api["CHANNEX_WORKER_SECRET_PARAMETER"]}]}

    def deploy_until_register(self, extra, source, rules=None, group=None, register_hook=None):
        main = api["main"]
        events = []
        def aws(service, op, **kwargs):
            if op == "get-caller-identity": return {"Account": api["ACCOUNT"]}
            if op == "describe-services":
                return {"services": [{"taskDefinition": "baseline"}] if kwargs["services"] == ["vayada-next-api-service"] else []}
            if op == "describe-task-definition": return {"taskDefinition": {"containerDefinitions": [source]}}
            if op == "describe-target-groups": return {"TargetGroups": [group] if group else []}
            if op == "describe-tags": return {"TagDescriptions": [{"Tags": [{"Key": "Task", "Value": "VAY-1480"}]}]}
            if op == "describe-rules":
                return {"Rules": (rules or []) + [{"Priority": "100", "Conditions": [{"Field": "host-header", "HostHeaderConfig": {"Values": ["next-api.vayada.com"]}}], "Actions": []}]}
            if op == "describe-images": return {"imageDetails": [{"imageDigest": "sha256:" + "b" * 64}]}
            if op == "describe-parameters": return {"Parameters": [{"Type": "SecureString"}]}
            if op == "register-task-definition":
                if register_hook is not None:
                    register_hook.append(kwargs)
                events.append(("register", kwargs["containerDefinitions"][0]))
                raise RuntimeError("stop before deployment")
            raise AssertionError(op)
        probe = lambda digest: events.append(("probe", digest))
        with patch.dict(main.__globals__, {"aws": aws, "verify_claimed_booking_image": probe}), \
                patch("sys.argv", ["deploy", "--image-sha", "next-" + "a" * 40, *extra]), contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(RuntimeError, "stop before deployment"):
                main()
        return events

    def test_no_canary_runs_finance_exports(self):
        # VAY-2108: production next-api runs ongoing Finance exports; a canary (background workers off)
        # must get the flag off and no export worker credential, in every mode, while the production
        # definition it copies is only read: the one registration is the canary family's.
        def production_source():
            source = self.claimed_production_source()
            source["environment"] += [
                {"name": "FINANCE_EXPORT_WORKER_ENABLED", "value": "true"},
                {"name": "FINANCE_EXPORT_WORKER_ACCEPTED_AFTER", "value": "2026-09-25T05:00:00.000Z"},
                {"name": "FINANCE_EXPORT_WORKER_PROPERTY_ID", "value": ""},
                {"name": "PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED", "value": "true"},
                {"name": "PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS", "value": "66693053-997e-47d8-81e6-9297357cc58e"},
                {"name": "PMS_CHANNEX_MESSAGE_PROPERTY_IDS", "value": "66693053-997e-47d8-81e6-9297357cc58e"},
                {"name": "PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS", "value": "66693053-997e-47d8-81e6-9297357cc58e"},
                {"name": "API_BACKGROUND_WORKERS_ENABLED", "value": "true"}]
            source["secrets"].append({"name": "FINANCE_EXPORT_WORKER_DATABASE_URL",
                                      "valueFrom": "/vayada/prod/target-database-finance-export-worker-url"})
            return source
        for extra in ([], ["--channex-staging"], ["--channex-staging-booking"]):
            with self.subTest(options=extra):
                registered = []
                # The stubbed aws refuses every call other than reads and this one registration.
                events = self.deploy_until_register(extra, production_source(), register_hook=registered)
                container = [payload for kind, payload in events if kind == "register"][0]
                env = [e for e in container["environment"] if e["name"] == "FINANCE_EXPORT_WORKER_ENABLED"]
                self.assertEqual(env, [{"name": "FINANCE_EXPORT_WORKER_ENABLED", "value": "false"}])
                self.assertFalse(any(x["name"] == "FINANCE_EXPORT_WORKER_DATABASE_URL" for x in container["secrets"]))
                delivery = [e for e in container["environment"] if e["name"] == "PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED"]
                self.assertEqual(delivery, [{"name": "PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED", "value": "false"}])
                # VAY-2565: no canary sends batched availability; the list is dropped (no hotel listed).
                self.assertFalse(any(e["name"] == "PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS"
                                     for e in container["environment"] + container["secrets"]))
                # VAY-2605: no canary imports or sends OTA messages; both lists are dropped.
                self.assertFalse(any(e["name"] in {"PMS_CHANNEX_MESSAGE_PROPERTY_IDS", "PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS"}
                                     for e in container["environment"] + container["secrets"]))
                self.assertIn({"name": "API_BACKGROUND_WORKERS_ENABLED", "value": "false"}, container["environment"])
                self.assertEqual([payload["family"] for payload in registered], [api["FAMILY"]])
        # The helper itself leaves everything else alone.
        source = production_source()
        before = json.loads(json.dumps(source))
        api["disable_finance_export"](source)
        self.assertEqual([e for e in source["environment"] if e["name"] != "FINANCE_EXPORT_WORKER_ENABLED"],
                         [e for e in before["environment"] if e["name"] != "FINANCE_EXPORT_WORKER_ENABLED"])
        self.assertEqual(source["secrets"], [x for x in before["secrets"] if x["name"] != "FINANCE_EXPORT_WORKER_DATABASE_URL"])

    def test_production_claimed_scope_reaches_a_canary_only_in_booking_mode(self):
        claimed = {"PMS_CHANNEX_SCOPE", "PMS_CHANNEX_OWNED_PROPERTY_IDS", "CHANNEX_ADMIN_MANUAL_BOOKING_SYNC_MODE"}
        for extra in ([], ["--channex-staging"]):
            with self.subTest(options=extra):
                events = self.deploy_until_register(extra, self.claimed_production_source())
                self.assertEqual([kind for kind, _ in events], ["register"])
                env = {e["name"]: e["value"] for e in events[0][1]["environment"]}
                self.assertFalse(claimed & env.keys())
                self.assertEqual(env["PMS_CHANNEX_BOOKING_SYNC_MODE"], "observe_only")
        events = self.deploy_until_register(["--channex-staging-booking"], self.claimed_production_source())
        self.assertEqual([kind for kind, _ in events], ["probe", "register"])
        container = events[1][1]
        env = {e["name"]: e["value"] for e in container["environment"]}
        self.assertEqual(len(env), len(container["environment"]))
        self.assertEqual({k: env[k] for k in (*claimed, "PMS_CHANNEX_BOOKING_SYNC_MODE", "PMS_CHANNEX_WORKER_ENABLED", "CHANNEX_API_BASE_URL", "API_BACKGROUND_WORKERS_ENABLED")}, {
            "PMS_CHANNEX_SCOPE": "claimed", "PMS_CHANNEX_OWNED_PROPERTY_IDS": api["PROPERTY"],
            "CHANNEX_ADMIN_MANUAL_BOOKING_SYNC_MODE": "target-owned", "PMS_CHANNEX_BOOKING_SYNC_MODE": "mutating",
            "PMS_CHANNEX_WORKER_ENABLED": "false", "CHANNEX_API_BASE_URL": "https://staging.channex.io",
            "API_BACKGROUND_WORKERS_ENABLED": "false"})
        self.assertEqual(sorted(x["name"] for x in container["secrets"]), ["CHANNEX_API_KEY", "GOOGLE_PLACES_SERVER_API_KEY"])
        self.assertEqual(next(x for x in container["secrets"] if x["name"] == "CHANNEX_API_KEY")["valueFrom"], api["CHANNEX_SECRET"])

    def test_self_serve_never_reaches_a_canary(self):
        # VAY-2656: a canary never runs the self-serve Channex set-up.
        source = self.claimed_production_source()
        source["environment"] += [{"name": "PMS_CHANNEX_SELF_SERVE", "value": "true"},
                                  {"name": "PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS", "value": "2656aaaa-0000-4000-8000-000000000001"},
                                  {"name": "PMS_CHANNEX_SELF_SERVE_ALL_OWNERS", "value": "true"}]
        for extra in ([], ["--channex-staging"], ["--channex-staging-booking"]):
            with self.subTest(options=extra):
                container = self.deploy_until_register(extra, json.loads(json.dumps(source)))[-1][1]
                names = {e["name"] for e in container["environment"] + container["secrets"]}
                self.assertFalse({"PMS_CHANNEX_SELF_SERVE", "PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS",
                                  "PMS_CHANNEX_SELF_SERVE_ALL_OWNERS"} & names)

    def test_claims_ownership_never_reaches_a_canary(self):
        # VAY-2654: a canary shares the production database, so it never owns hotels from claims.
        source = self.claimed_production_source()
        source["environment"].append({"name": "PMS_CHANNEX_OWNERSHIP", "value": "claims"})
        for extra in ([], ["--channex-staging"]):
            with self.subTest(options=extra):
                events = self.deploy_until_register(extra, json.loads(json.dumps(source)))
                env = {e["name"] for e in events[-1][1]["environment"]}
                self.assertNotIn("PMS_CHANNEX_OWNERSHIP", env)
        events = self.deploy_until_register(["--channex-staging-booking"], json.loads(json.dumps(source)))
        container = events[-1][1]
        self.assertNotIn("PMS_CHANNEX_OWNERSHIP", {e["name"] for e in container["environment"] + container["secrets"]})
        self.assertEqual({e["name"]: e["value"] for e in container["environment"]}["PMS_CHANNEX_OWNED_PROPERTY_IDS"], api["PROPERTY"])

    def test_claimed_booking_refuses_an_existing_restrictions_canary_before_mutation(self):
        group = {"TargetGroupName": api["GROUP"], "TargetGroupArn": "canary"}
        host = {"Field": "host-header", "HostHeaderConfig": {"Values": ["next-api.vayada.com"]}}
        for path in (f"/api/pms/properties/{api['PROPERTY']}/channex", f"/api/pms/properties/{api['PROPERTY']}/reservations/*/no-show-report"):
            values = [path, path + "/*"] if path.endswith("/channex") else [path]
            rules = [{"RuleArn": "owned", "Priority": "10", "Conditions": [host, {"Field": "path-pattern", "PathPatternConfig": {"Values": values}}],
                      "Actions": [{"TargetGroupArn": "canary"}]}]
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "Remove the restrictions canary"):
                self.deploy_until_register(["--channex-staging-booking"], self.claimed_production_source(), rules=rules, group=group)

    def test_alert_setup_rejects_nonstaging_and_worker_changes_before_aws(self):
        main = api["main"]
        for extra in ([], ["--channex-staging", "--channex-worker-state", "paused"]):
            aws = MagicMock()
            with patch.dict(main.__globals__, {"aws": aws}), patch("sys.argv", ["deploy", "--image-sha", "next-" + "a" * 40, "--channex-staging-alerts", *extra]):
                with self.assertRaisesRegex(ValueError, "Alert receiver setup requires"):
                    main()
            aws.assert_not_called()

    def test_alert_route_is_opt_in_and_preserved_with_exact_host_path_header(self):
        main = api["main"]
        expected = [
            {"Field": "host-header", "HostHeaderConfig": {"Values": ["next-api.vayada.com"]}},
            {"Field": "path-pattern", "PathPatternConfig": {"Values": ["/webhooks/channex"]}},
            {"Field": "http-header", "HttpHeaderConfig": {"HttpHeaderName": "X-Vayada-Staging", "Values": ["operational-alerts"]}},
        ]
        for enabled, existing in ((False, False), (True, False), (False, True)):
            def aws(service, op, **kwargs):
                if op == "get-caller-identity":
                    return {"Account": api["ACCOUNT"]}
                if op == "describe-services":
                    return {"services": [{"taskDefinition": "baseline"}] if kwargs["services"] == ["vayada-next-api-service"] else []}
                if op == "describe-task-definition":
                    return {"taskDefinition": {"containerDefinitions": [{"name": "vayada-next-api"}]}}
                if op == "describe-target-groups":
                    return {"TargetGroups": [{"TargetGroupName": api["GROUP"], "TargetGroupArn": "test"}] if existing else []}
                if op == "describe-tags":
                    return {"TagDescriptions": [{"Tags": [{"Key": "Task", "Value": "VAY-1480"}]}]}
                if op == "describe-rules":
                    return {"Rules": [{"Conditions": expected, "Actions": [{"TargetGroupArn": "test"}]}] if existing else []}
                raise AssertionError(op)
            args = ["deploy", "--image-sha", "next-" + "a" * 40, "--plan", "--channex-staging"]
            if enabled:
                args.append("--channex-staging-alerts")
            out = io.StringIO()
            with patch("sys.argv", args), patch.dict(main.__globals__, {"aws": aws}), contextlib.redirect_stdout(out):
                main()
            conditions = json.loads(out.getvalue())["conditions"]
            alerts = [c for c in conditions if any(part.get("Field") == "http-header" for part in c)]
            self.assertEqual(alerts, [expected] if enabled or existing else [])

    def test_alert_setup_does_not_silently_disable_active_room_closure(self):
        main = api["main"]
        condition = [
            {"Field": "host-header", "HostHeaderConfig": {"Values": ["next-api.vayada.com"]}},
            {"Field": "path-pattern", "PathPatternConfig": {"Values": [f"/api/pms/properties/{api['PROPERTY']}/channex", f"/api/pms/properties/{api['PROPERTY']}/channex/*"]}},
        ]
        def aws(service, op, **kwargs):
            if op == "get-caller-identity":
                return {"Account": api["ACCOUNT"]}
            if op == "describe-services":
                return {"services": [{"taskDefinition": "baseline", "status": "ACTIVE", "tags": [{"key": "Task", "value": "VAY-1480"}]}]}
            if op == "describe-task-definition":
                return {"taskDefinition": {"containerDefinitions": [{"name": "vayada-next-api", "environment": [{"name": "PMS_ROOM_CLOSURE_ENABLED", "value": "true"}]}]}}
            if op == "describe-target-groups":
                return {"TargetGroups": [{"TargetGroupName": api["GROUP"], "TargetGroupArn": "test"}]}
            if op == "describe-tags":
                return {"TagDescriptions": [{"Tags": [{"Key": "Task", "Value": "VAY-1480"}]}]}
            if op == "describe-rules":
                return {"Rules": [{"Conditions": condition, "Actions": [{"TargetGroupArn": "test"}]}]}
            raise AssertionError(op)
        with patch("sys.argv", ["deploy", "--image-sha", "next-" + "a" * 40, "--channex-staging", "--channex-staging-alerts"]), patch.dict(main.__globals__, {"aws": aws}), contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(ValueError, "room closure requires"):
                main()

    def test_room_closure_requires_pause_and_clears_stale_flag(self):
        source = {"environment": [], "secrets": []}
        with self.assertRaisesRegex(ValueError, "paused"):
            api["configure_channex_staging"](source, closure=True)
        api["configure_channex_staging"](source, worker_enabled="false", closure=True)
        self.assertIn({"name": "PMS_ROOM_CLOSURE_ENABLED", "value": "true"}, source["environment"])
        api["configure_channex_staging"](source, worker_enabled="false")
        self.assertNotIn("PMS_ROOM_CLOSURE_ENABLED", [e["name"] for e in source["environment"]])

    def test_closure_scope_rejected_before_aws(self):
        main = api["main"]
        for extra in ([], ["--channex-staging"], ["--channex-staging", "--channex-staging-inventory", "--channex-worker-state", "running"]):
            aws = MagicMock()
            with patch.dict(main.__globals__, {"aws": aws}), patch("sys.argv", ["deploy", "--image-sha", "next-" + "a" * 40, "--room-closure", *extra]):
                with self.assertRaisesRegex(ValueError, "Room closure requires"):
                    main()
            aws.assert_not_called()

    def test_channex_secret_reference_and_disabled_capabilities(self):
        source = {"image": "pinned", "environment": [
            {"name": "PMS_CHANNEX_CONNECTION_MODE", "value": "mutating"},
            {"name": "PMS_CHANNEX_REVIEWS_MODE", "value": "mutating"},
            {"name": "API_BACKGROUND_WORKERS_ENABLED", "value": "false"},
            {"name": "CHANNEX_API_KEY", "value": "must-remove"}],
            "secrets": [{"name": "CHANNEX_API_KEY", "valueFrom": "production"},
                        {"name": "OTHER", "valueFrom": "preserve"}]}
        api["configure_channex_staging"](source)
        env = {e["name"]: e["value"] for e in source["environment"]}
        self.assertEqual(env["API_BACKGROUND_WORKERS_ENABLED"], "false")
        self.assertEqual(env["CHANNEX_API_BASE_URL"], "https://staging.channex.io")
        self.assertEqual(env["PMS_CHANNEX_STAGING_RESTRICTIONS_PROPERTY_ID"], api["PROPERTY"])
        self.assertNotIn("CHANNEX_API_KEY", env)
        for mode in ("CONNECTION", "PROVISIONING", "BOOKING_SYNC", "MARKUPS", "MESSAGING", "REVIEWS", "IFRAME"):
            self.assertEqual(env[f"PMS_CHANNEX_{mode}_MODE"], "observe_only")
        self.assertEqual(source["image"], "pinned")
        self.assertEqual(source["secrets"], [{"name": "OTHER", "valueFrom": "preserve"},
                         {"name": "CHANNEX_API_KEY", "valueFrom": api["CHANNEX_SECRET"]}])

    def test_inventory_opt_in_preserves_meals_and_other_capability_guards(self):
        for inventory in (False, True):
            source = {"environment": [{"name": "API_BACKGROUND_WORKERS_ENABLED", "value": "false"}], "secrets": []}
            api["configure_channex_staging"](source, meals=True, inventory=inventory)
            env = {e["name"]: e["value"] for e in source["environment"]}
            self.assertEqual(env.get("PMS_CHANNEX_STAGING_INVENTORY_ENABLED", "false"), str(inventory).lower())
            self.assertEqual(env["PMS_CHANNEX_STAGING_MEALS_ENABLED"], "true")
            self.assertEqual(env["PMS_CHANNEX_STAGING_RESTRICTIONS_PROPERTY_ID"], api["PROPERTY"])
            self.assertEqual(env["API_BACKGROUND_WORKERS_ENABLED"], "false")
            for mode in ("CONNECTION", "BOOKING_SYNC", "MARKUPS", "MESSAGING", "REVIEWS", "IFRAME"):
                self.assertEqual(env[f"PMS_CHANNEX_{mode}_MODE"], "observe_only")

    def test_inventory_image_probe_is_pinned_and_isolated_and_fails_closed(self):
        fn = api["verify_inventory_image"]
        for fail in (False, True):
            def run(command, **kwargs):
                if command[:2] == ["docker", "run"] and fail:
                    raise subprocess.CalledProcessError(1, "inventory-probe")
                return subprocess.CompletedProcess(command, 0, stdout="synthetic-token", stderr="")
            calls = MagicMock(side_effect=run)
            with patch.object(subprocess, "run", calls):
                if fail:
                    with self.assertRaises(subprocess.CalledProcessError): fn("sha256:" + "a" * 64)
                else: fn("sha256:" + "a" * 64)
            probe = calls.call_args_list[-1].args[0]
            self.assertIn("none", probe)
            self.assertIn("--read-only", probe)
            self.assertTrue(any(item.endswith("@sha256:" + "a" * 64) for item in probe))
            self.assertIn("stagingInventoryEnabled !== true", probe[-1])
            self.assertNotIn("synthetic-token", " ".join(probe))

    def test_no_show_preserves_other_scopes_and_booking_sync_guard(self):
        source = {"environment": [{"name": "API_BACKGROUND_WORKERS_ENABLED", "value": "false"}], "secrets": []}
        api["configure_channex_staging"](source, meals=True, inventory=True, no_show=True)
        env = {e["name"]: e["value"] for e in source["environment"]}
        for key in ("NO_SHOW", "MEALS", "INVENTORY"):
            self.assertEqual(env[f"PMS_CHANNEX_STAGING_{key}_ENABLED"], "true")
        self.assertEqual(env["PMS_CHANNEX_BOOKING_SYNC_MODE"], "observe_only")
        self.assertEqual(env["API_BACKGROUND_WORKERS_ENABLED"], "false")

    def test_no_show_image_probe_requires_compiled_opt_in(self):
        calls = MagicMock(return_value=subprocess.CompletedProcess([], 0, stdout="synthetic-token", stderr=""))
        with patch.object(subprocess, "run", calls):
            api["verify_inventory_image"]("sha256:" + "b" * 64, no_show=True)
        probe = calls.call_args_list[-1].args[0]
        self.assertIn("stagingNoShowEnabled !== true", probe[-1])
        self.assertIn("PMS_CHANNEX_STAGING_NO_SHOW_ENABLED:'true'", probe[-1])
        self.assertIn("--read-only", probe)
        self.assertNotIn("synthetic-token", " ".join(probe))

    def test_published_offer_opt_in_is_scoped_and_keeps_workers_paused(self):
        source = {"environment": [{"name": "API_BACKGROUND_WORKERS_ENABLED", "value": "false"}], "secrets": []}
        api["configure_channex_staging"](source, meals=True, inventory=True,
                                          worker_enabled="false", published_offers=True)
        env = {e["name"]: e["value"] for e in source["environment"]}
        self.assertEqual(env["PMS_CHANNEX_STAGING_PUBLISHED_OFFERS_ENABLED"], "true")
        self.assertEqual(env["PMS_CHANNEX_STAGING_RESTRICTIONS_PROPERTY_ID"], api["PROPERTY"])
        self.assertEqual(env["PMS_CHANNEX_PROVISIONING_MODE"], "mutating")
        self.assertEqual(env["PMS_CHANNEX_WORKER_ENABLED"], "false")
        self.assertEqual(env["API_BACKGROUND_WORKERS_ENABLED"], "false")
        self.assertEqual(env["PMS_CHANNEX_BOOKING_SYNC_MODE"], "observe_only")
        api["configure_channex_staging"](source, meals=True, inventory=True, worker_enabled="false")
        self.assertNotIn("PMS_CHANNEX_STAGING_PUBLISHED_OFFERS_ENABLED",
                         {e["name"] for e in source["environment"]})

    def test_published_offer_probe_requires_compiled_flag(self):
        calls = MagicMock(return_value=subprocess.CompletedProcess([], 0, stdout="synthetic-token", stderr=""))
        with patch.object(subprocess, "run", calls):
            api["verify_inventory_image"]("sha256:" + "b" * 64, published_offers=True)
        probe = calls.call_args_list[-1].args[0]
        self.assertIn("stagingPublishedOffersEnabled !== true", probe[-1])
        self.assertIn("PMS_CHANNEX_STAGING_PUBLISHED_OFFERS_ENABLED:'true'", probe[-1])
        self.assertIn("--read-only", probe)

    def test_published_offer_requires_scoped_inventory_before_aws(self):
        main = api["main"]
        aws = MagicMock(side_effect=AssertionError("AWS must not be called"))
        with patch("sys.argv", ["deploy", "--image-sha", "next-" + "a" * 40,
                                "--channex-staging", "--channex-staging-published-offers"]), patch.dict(main.__globals__, {"aws": aws}):
            with self.assertRaisesRegex(ValueError, "require scoped staging inventory"):
                main()
        aws.assert_not_called()

    def test_published_offer_enable_and_disable_cannot_be_combined(self):
        main = api["main"]
        aws = MagicMock(side_effect=AssertionError("AWS must not be called"))
        with patch("sys.argv", ["deploy", "--image-sha", "next-" + "a" * 40,
                                "--channex-staging", "--channex-staging-inventory",
                                "--channex-staging-published-offers",
                                "--disable-channex-staging-published-offers"]), patch.dict(main.__globals__, {"aws": aws}):
            with self.assertRaisesRegex(ValueError, "mutually exclusive"):
                main()
        aws.assert_not_called()

    def test_no_show_requires_staging_before_aws(self):
        main = api["main"]
        aws = MagicMock(side_effect=AssertionError("AWS must not be called"))
        with patch("sys.argv", ["deploy", "--image-sha", "next-" + "a" * 40, "--channex-staging-no-show"]), patch.dict(main.__globals__, {"aws": aws}):
            with self.assertRaisesRegex(ValueError, "requires --channex-staging"):
                main()
        aws.assert_not_called()

    def test_inventory_requires_staging_before_aws(self):
        main = api["main"]
        aws = MagicMock(side_effect=AssertionError("AWS must not be called"))
        with patch("sys.argv", ["deploy", "--image-sha", "next-" + "a" * 40, "--channex-staging-inventory"]), patch.dict(main.__globals__, {"aws": aws}):
            with self.assertRaisesRegex(ValueError, "requires --channex-staging"):
                main()
        aws.assert_not_called()

    def test_meals_opt_in_scopes_config_and_route(self):
        source = {"environment": [], "secrets": []}
        api["configure_channex_staging"](source, meals=True)
        env = {e["name"]: e["value"] for e in source["environment"]}
        self.assertEqual(env["PMS_CHANNEX_STAGING_MEALS_ENABLED"], "true")
        self.assertEqual(env["PMS_CHANNEX_PROVISIONING_MODE"], "mutating")
        self.assertEqual(env["PMS_CHANNEX_STAGING_RESTRICTIONS_PROPERTY_ID"], api["PROPERTY"])
        for mode in ("CONNECTION", "BOOKING_SYNC", "MARKUPS", "MESSAGING", "REVIEWS", "IFRAME"):
            self.assertEqual(env[f"PMS_CHANNEX_{mode}_MODE"], "observe_only")
        main = api["main"]
        def aws(service, op, **kwargs):
            if op == "get-caller-identity": return {"Account": api["ACCOUNT"]}
            if op == "describe-services": return {"services": [{"taskDefinition": "baseline"}] if kwargs["services"] == ["vayada-next-api-service"] else []}
            if op == "describe-task-definition": return {"taskDefinition": {"containerDefinitions": [{"name": "vayada-next-api"}]}}
            if op == "describe-target-groups": return {"TargetGroups": []}
            if op == "describe-rules": return {"Rules": []}
            raise AssertionError(op)
        for meals in (False, True):
            args = ["deploy", "--image-sha", "next-" + "a" * 40, "--plan", "--channex-staging"]
            if meals: args.append("--channex-staging-meals")
            out = io.StringIO()
            with patch("sys.argv", args), patch.dict(main.__globals__, {"aws": aws}), contextlib.redirect_stdout(out):
                main()
            conditions = json.loads(out.getvalue())["conditions"]
            paths = [v for c in conditions for part in c for v in part.get("PathPatternConfig", {}).get("Values", [])]
            self.assertEqual([p for p in paths if "flexible-rate-plan" in p],
                             [f"/api/pms/properties/{api['PROPERTY']}/room-types/*/flexible-rate-plan"] if meals else [])

    def test_meals_require_staging_before_aws(self):
        main = api["main"]
        aws = MagicMock(side_effect=AssertionError("AWS must not be called"))
        with patch("sys.argv", ["deploy", "--image-sha", "next-" + "a" * 40, "--channex-staging-meals"]), patch.dict(main.__globals__, {"aws": aws}):
            with self.assertRaisesRegex(ValueError, "require --channex-staging"):
                main()
        aws.assert_not_called()

    def test_channex_cannot_activate_or_remove(self):
        main = api["main"]
        aws = MagicMock(side_effect=AssertionError("AWS must not be called"))
        for mode in ("--remove", "--activate-guest"):
            with patch("sys.argv", ["deploy", "--image-sha", "next-" + "a" * 40, "--channex-staging", mode]), patch.dict(main.__globals__, {"aws": aws}):
                with self.assertRaises(ValueError):
                    main()
        aws.assert_not_called()

    def test_activation_removal_conflict_before_aws(self):
        main = api["main"]
        aws = MagicMock(side_effect=AssertionError("AWS must not be called"))
        argv = ["deploy", "--image-sha", "next-" + "a" * 40, "--activate-guest", "--remove"]
        with patch("sys.argv", argv), patch.dict(main.__globals__, {"aws": aws}):
            with self.assertRaises(ValueError):
                main()
        aws.assert_not_called()

    def test_current_publication_response(self):
        verify = api["verify_active_publication"]
        valid = {"contractVersion": "public-bookability.v1", "publicVisibility": "public_safe",
                 "hotel": {"propertyId": api["PROPERTY"], "slug": api["SLUG"], "trust": {"bookabilityStatus": "bookable"}},
                 "freshness": {"status": "fresh"}}
        for change in (None, "property", "slug", "stale", "revoked", "cached", "oversize", "version"):
            profile = json.loads(json.dumps(valid))
            response = MagicMock(status=200, headers={"Cache-Control": "no-store"})
            if change == "property":
                profile["hotel"]["propertyId"] = "other"
            if change == "slug":
                profile["hotel"]["slug"] = "other"
            if change == "stale":
                profile["freshness"]["status"] = "stale"
            if change == "revoked":
                response.status = 404
            if change == "cached": response.headers = {"Cache-Control":
                "max-age=60"}
            if change == "version":
                profile["contractVersion"] = "unknown"
            response.read.return_value = b"x" * (1024 * 1024 + 1) if change == "oversize" else json.dumps(profile).encode()
            response.__enter__.return_value = response
            opener = MagicMock()
            opener.open.return_value = response
            with self.subTest(change=change), patch("urllib.request.build_opener", return_value=opener):
                if change is None:
                    verify()
                else:
                    with self.assertRaises(RuntimeError):
                        verify()
            self.assertEqual(opener.open.call_args.kwargs["timeout"], 15)
            self.assertEqual(opener.open.call_args.args[0].full_url, "https://next-api.vayada.com" + api["PROBE_PATH"])
        for error in (TimeoutError(), urllib.error.HTTPError("probe", 404, "revoked", {}, None)):
            with patch("urllib.request.build_opener") as factory:
                factory.return_value.open.side_effect = error
                with self.assertRaises(type(error)):
                    verify()
        self.assertIsNone(api["NoRedirect"]().redirect_request(None, None, 302, "", {}, "https://other.example"))

    def test_publication_failure_never_activates_guest(self):
        activate = api["activate_guest"]
        conditions = [[{"Field": "path-pattern", "PathPatternConfig": {"Values": [str(i)]}}] for i in range(8)]
        conditions[6] = [{"Field": "path-pattern", "PathPatternConfig": {"Values": [api["PROBE_PATH"]]}}]
        conditions[7] = [{"Field": "path-pattern", "PathPatternConfig": {"Values": [f"/api/pms/properties/{api["PROPERTY"]}/channex/*"]}}]
        group = {"TargetGroupArn": "canary"}
        rules = [{"Conditions": c, "RuleArn": str(i), "Actions": [{"Type": "forward", "TargetGroupArn": "canary"}]} for i, c in enumerate(conditions)]
        existing = [{"taskDefinition": "task", "deployments": [{"status": "PRIMARY", "taskDefinition": "task", "rolloutState": "COMPLETED"}]}]
        container = {"name": "vayada-next-api", "image": "image@digest", "environment": [
            {"name": "API_BACKGROUND_WORKERS_ENABLED", "value": "false"},
            {"name": "PUBLIC_HOTEL_PROFILE_SOURCE", "value": "active_publication"},
            {"name": "GOOGLE_NEARBY_ENABLED", "value": "true"}]}
        def aws(service, op, **kwargs):
            if op == "describe-task-definition": return {"taskDefinition": {"containerDefinitions":
                [container]}}
            if op == "describe-target-health": return {"TargetHealthDescriptions": [{"TargetHealth": {"State":
                "healthy"}}]}
            if op == "modify-rule":
                return {}
            raise AssertionError(op)
        for fail in (True, False):
            calls = MagicMock(side_effect=aws)
            gate = MagicMock(side_effect=RuntimeError("revoked") if fail else None)
            with patch.dict(activate.__globals__, {"aws": calls, "verify_active_publication": gate}):
                if fail:
                    with self.assertRaisesRegex(RuntimeError, "revoked"):
                        activate(existing, group, rules, conditions, "digest")
                else:
                    activate(existing, group, rules, conditions, "digest")
            mutations = [c for c in calls.call_args_list if c.args[1] == "modify-rule"]
            self.assertEqual(len(mutations), 0 if fail else 1)
            if not fail:
                self.assertEqual(mutations[0].kwargs["RuleArn"], "2")
        container["environment"][1]["value"] = "target"
        with patch.dict(activate.__globals__, {"aws": MagicMock(side_effect=aws), "verify_active_publication": MagicMock()}) as _:
            with self.assertRaises(AssertionError):
                activate(existing, group, rules, conditions, "digest")

    def test_health_configuration_preserves_nondefaults(self):
        source = dict(
            Protocol="HTTP", Port=8003, VpcId="vpc-test", TargetType="ip",
            HealthCheckEnabled=True, HealthCheckProtocol="HTTP", HealthCheckPort="8080",
            HealthCheckPath="/ready", HealthCheckIntervalSeconds=17,
            HealthCheckTimeoutSeconds=8, HealthyThresholdCount=3,
            UnhealthyThresholdCount=3, Matcher={"HttpCode": "200-399"},
        )
        self.assertEqual(api["target_group_config"]({**source, "TargetGroupArn": "ignored"}), source)
        del source["Matcher"]
        with self.assertRaises(KeyError):
            api["target_group_config"](source)

    def test_owned_conditions_reject_broadening(self):
        host = {"Field": "host-header", "HostHeaderConfig": {"Values": ["next-booking-admin.vayada.com"]}}
        cookie = {"Field": "http-header", "HttpHeaderConfig": {"HttpHeaderName": "Cookie", "Values": ["*vay1480_preview=1*"]}}
        expected = [host, cookie]
        matches = api["matching_conditions"]
        self.assertTrue(matches([cookie, {**host, "Values": host["HostHeaderConfig"]["Values"]}], expected))
        for actual in (
            [host], [host, cookie, cookie],
            [host, cookie, {"Field": "path-pattern", "PathPatternConfig": {"Values": ["/private/*"]}}],
            [{**host, "Values": ["other.example"]}, cookie],
            [{**host, "HostHeaderConfig": {"Values": ["*.vayada.com"]}}, cookie],
        ):
            with self.subTest(actual=actual):
                self.assertFalse(matches(actual, expected))



class WorkerStateChanges(unittest.TestCase):
    def fixture(self, enabled="true", inventory=False, no_show=False):
        container = {"name": "vayada-next-api", "image": f"{api['ACCOUNT']}.dkr.ecr.{api['REGION']}.amazonaws.com/vayada-next-api@sha256:" + "b" * 64,
                     "environment": [{"name": "API_BACKGROUND_WORKERS_ENABLED", "value": "false"}, {"name": "UNRELATED", "value": "preserve"}],
                     "secrets": [{"name": "OTHER", "valueFrom": "preserve"}]}
        api["configure_channex_staging"](container, meals=True, worker_enabled=enabled, inventory=inventory, no_show=no_show)
        definition = {"containerDefinitions": [container], "cpu": "512", "memory": "1024", "taskRoleArn": "role", "revision": 15, "family": api["FAMILY"], "tags": [*api["TAGS"], {"key": "Other", "value": "keep"}], "pidMode": "task", "ipcMode": "none", "proxyConfiguration": {"type": "APPMESH", "containerName": "proxy"}, "enableFaultInjection": False}
        existing = [{"taskDefinition": "previous", "deployments": [{"status": "PRIMARY", "taskDefinition": "previous", "rolloutState": "COMPLETED"}]}]
        return existing, definition

    def test_closure_rejects_incomplete_pause_rollout(self):
        existing, definition = self.fixture("false", inventory=True)
        existing[0].update(pendingCount=0, runningCount=1, desiredCount=1)
        api["require_paused_closure_service"](existing, definition)
        for field, value in (("pendingCount", 1), ("runningCount", 0), ("desiredCount", 2)):
            changed = json.loads(json.dumps(existing))
            changed[0][field] = value
            with self.assertRaisesRegex(ValueError, "completed"):
                api["require_paused_closure_service"](changed, definition)
        mixed = json.loads(json.dumps(existing))
        mixed[0]["deployments"].append({"taskDefinition": "old-worker-enabled", "rolloutState": "COMPLETED"})
        with self.assertRaisesRegex(ValueError, "completed"):
            api["require_paused_closure_service"](mixed, definition)
        for status in ("IN_PROGRESS", "FAILED"):
            changed = json.loads(json.dumps(existing))
            changed[0]["deployments"][0]["rolloutState"] = status
            with self.assertRaisesRegex(ValueError, "completed"):
                api["require_paused_closure_service"](changed, definition)

    def test_worker_cannot_resume_with_closure_enabled(self):
        existing, definition = self.fixture("false", inventory=True)
        definition["containerDefinitions"][0]["environment"].append({"name": "PMS_ROOM_CLOSURE_ENABLED", "value": "true"})
        fn = api["change_staging_worker"]
        calls = MagicMock(return_value={"imageDetails": [{"imageDigest": "sha256:" + "b" * 64}]})
        with patch.dict(fn.__globals__, {"aws": calls}):
            with self.assertRaisesRegex(ValueError, "Disable room closure"):
                fn(existing, definition, "next-" + "a" * 40, "running", True, inventory=True)
        self.assertEqual(calls.call_count, 1)

    def test_published_offers_remain_enabled_for_worker_claim(self):
        existing, definition = self.fixture("false", inventory=True)
        container = definition["containerDefinitions"][0]
        fn = api["change_staging_worker"]
        calls = MagicMock(return_value={"imageDetails": [{"imageDigest": "sha256:" + "b" * 64}]})
        with patch.dict(fn.__globals__, {"aws": calls}):
            with self.assertRaisesRegex(ValueError, "Enable scoped published offers"):
                fn(existing, definition, "next-" + "a" * 40, "running", True, plan=True, inventory=True)
        api["configure_channex_staging"](container, meals=True, inventory=True,
                                          worker_enabled="false", published_offers=True)
        with patch.dict(fn.__globals__, {"aws": calls}):
            fn(existing, definition, "next-" + "a" * 40, "running", True, plan=True, inventory=True)

    def test_pause_resume_preserve_every_other_task_field_and_never_touch_routes(self):
        for enabled, state, value in (
            ("true", "paused", "false"),
            ("false", "running", "true"),
            ("true", "running", "true"),
        ):
            existing, definition = self.fixture(enabled, inventory=True, no_show=True)
            if state == "running":
                api["configure_channex_staging"](
                    definition["containerDefinitions"][0], meals=True, inventory=True,
                    no_show=True, published_offers=True, worker_enabled=enabled,
                )
            before = json.loads(json.dumps(definition))
            def aws(aws_service, op, **kw):
                if op == "describe-images": return {"imageDetails": [{"imageDigest": "sha256:" + "b" * 64}]}
                if op == "register-task-definition": return {"taskDefinition": {"taskDefinitionArn": "changed"}}
                if op == "update-service": return {}
                if op == "describe-services": return {"services": [{"deployments": [{"status": "PRIMARY", "taskDefinition": "changed", "rolloutState": "COMPLETED"}]}]}
                raise AssertionError((aws_service, op))
            calls = MagicMock(side_effect=aws)
            fn = api["change_staging_worker"]
            with self.subTest(state=state), patch.dict(fn.__globals__, {"aws": calls}):
                fn(existing, definition, "next-" + "a" * 40, state, True, inventory=True, no_show=True)
            self.assertEqual(definition, before)
            payload = next(c.kwargs for c in calls.call_args_list if c.args[1] == "register-task-definition")
            expected = {k: v for k, v in before.items() if k != "revision"}
            expected_environment = expected["containerDefinitions"][0]["environment"]
            next(e for e in expected_environment if e["name"] == "PMS_CHANNEX_WORKER_ENABLED")["value"] = value
            if state == "running":
                next(e for e in expected_environment if e["name"] == "PMS_CHANNEX_STAGING_MEALS_ENABLED")["value"] = "false"
                expected["containerDefinitions"][0]["environment"] = [
                    e for e in expected_environment
                    if e["name"] != "PMS_CHANNEX_STAGING_NO_SHOW_ENABLED"
                ]
                final_environment = {
                    e["name"]: e["value"]
                    for e in expected["containerDefinitions"][0]["environment"]
                }
                self.assertEqual(final_environment["PMS_CHANNEX_STAGING_PUBLISHED_OFFERS_ENABLED"], "true")
                self.assertEqual(final_environment["PMS_CHANNEX_PROVISIONING_MODE"], "mutating")
                self.assertEqual(final_environment["PMS_CHANNEX_ARI_SYNC_MODE"], "mutating")
            self.assertEqual(payload, expected)
            self.assertTrue(all(c.args[0] in ("ecs", "ecr") for c in calls.call_args_list))

    def test_pause_accepts_preserved_route_after_resume_quiesces_meal_producer(self):
        existing, definition = self.fixture("true", inventory=True)
        container = definition["containerDefinitions"][0]
        api["configure_channex_staging"](
            container, meals=False, inventory=True,
            published_offers=True, worker_enabled="true",
        )
        def aws(_service, operation, **_kwargs):
            if operation == "describe-images":
                return {"imageDetails": [{"imageDigest": "sha256:" + "b" * 64}]}
            if operation == "register-task-definition":
                return {"taskDefinition": {"taskDefinitionArn": "changed"}}
            if operation == "update-service": return {}
            if operation == "describe-services":
                return {"services": [{"deployments": [{
                    "status": "PRIMARY", "taskDefinition": "changed", "rolloutState": "COMPLETED",
                }]}]}
            raise AssertionError(operation)
        calls = MagicMock(side_effect=aws)
        fn = api["change_staging_worker"]
        with patch.dict(fn.__globals__, {"aws": calls}):
            fn(existing, definition, "next-" + "a" * 40, "paused", True, inventory=True)
        payload = next(c.kwargs for c in calls.call_args_list if c.args[1] == "register-task-definition")
        environment = {
            e["name"]: e["value"]
            for e in payload["containerDefinitions"][0]["environment"]
        }
        self.assertEqual(environment["PMS_CHANNEX_WORKER_ENABLED"], "false")
        self.assertEqual(environment["PMS_CHANNEX_STAGING_MEALS_ENABLED"], "false")

    def test_old_canary_review_default_is_allowed_but_mutating_is_rejected(self):
        fn = api["change_staging_worker"]
        for field in ("PMS_CHANNEX_REVIEWS_MODE", "CHANNEX_REVIEW_WEBHOOK_INTAKE_MODE"):
            for mode in (None, "mutating"):
                existing, definition = self.fixture()
                container = definition["containerDefinitions"][0]
                container["environment"] = [e for e in container["environment"] if e["name"] != field]
                if mode:
                    container["environment"].append({"name": field, "value": mode})
                calls = MagicMock(return_value={"imageDetails": [{"imageDigest": "sha256:" + "b" * 64}]})
                with self.subTest(field=field, mode=mode), patch.dict(fn.__globals__, {"aws": calls}):
                    if mode:
                        with self.assertRaises(AssertionError):
                            fn(existing, definition, "next-" + "a" * 40, "paused", True, plan=True)
                        calls.assert_not_called()
                    else:
                        fn(existing, definition, "next-" + "a" * 40, "paused", True, plan=True)
                        self.assertEqual([c.args[1] for c in calls.call_args_list], ["describe-images"])

    def test_plan_and_same_state_are_read_only(self):
        fn = api["change_staging_worker"]
        for enabled, plan in (("true", True), ("false", False)):
            existing, definition = self.fixture(enabled)
            calls = MagicMock(return_value={"imageDetails": [{"imageDigest": "sha256:" + "b" * 64}]})
            with patch.dict(fn.__globals__, {"aws": calls}):
                fn(existing, definition, "next-" + "a" * 40, "paused", True, plan)
            self.assertEqual([c.args[1] for c in calls.call_args_list], ["describe-images"])

    def test_invalid_runtime_or_new_image_rejected_before_mutation(self):
        fn = api["change_staging_worker"]
        for mutation in ("scope", "base", "global", "secret", "duplicate", "image", "inflight", "meals", "globalduplicate", "unknown"):
            existing, definition = self.fixture()
            c = definition["containerDefinitions"][0]
            if mutation == "scope": next(e for e in c["environment"] if e["name"] == "PMS_CHANNEX_STAGING_RESTRICTIONS_PROPERTY_ID")["value"] = "other"
            if mutation == "base": next(e for e in c["environment"] if e["name"] == "CHANNEX_API_BASE_URL")["value"] = "production"
            if mutation == "global": c["environment"][0]["value"] = "true"
            if mutation == "secret": c["secrets"][-1]["valueFrom"] = "production"
            if mutation == "duplicate": c["environment"].append({"name": "PMS_CHANNEX_WORKER_ENABLED", "value": "true"})
            if mutation == "image": c["image"] = "other@sha256:" + "c" * 64
            if mutation == "inflight": existing[0]["deployments"][0]["rolloutState"] = "IN_PROGRESS"
            if mutation == "meals": next(e for e in c["environment"] if e["name"] == "PMS_CHANNEX_STAGING_MEALS_ENABLED")["value"] = "unexpected"
            if mutation == "globalduplicate": c["environment"].insert(0, {"name": "API_BACKGROUND_WORKERS_ENABLED", "value": "true"})
            if mutation == "unknown": definition["newTaskSetting"] = "preserve-or-reject"
            calls = MagicMock(return_value={"imageDetails": [{"imageDigest": "sha256:" + "b" * 64}]})
            with self.subTest(mutation=mutation), patch.dict(fn.__globals__, {"aws": calls}):
                with self.assertRaises((ValueError, AssertionError)):
                    fn(existing, definition, "next-" + "a" * 40, "paused", True)
            self.assertTrue(all(c.args[1] == "describe-images" for c in calls.call_args_list))

    def test_failed_rollout_restores_previous_definition(self):
        existing, definition = self.fixture()
        def aws(aws_service, op, **kw):
            if op == "describe-images": return {"imageDetails": [{"imageDigest": "sha256:" + "b" * 64}]}
            if op == "register-task-definition": return {"taskDefinition": {"taskDefinitionArn": "changed"}}
            if op == "update-service": return {}
            if op == "describe-services": return {"services": [{"deployments": [{"status": "PRIMARY", "taskDefinition": "changed", "rolloutState": "FAILED"}]}]}
            raise AssertionError(op)
        calls = MagicMock(side_effect=aws)
        fn = api["change_staging_worker"]
        with patch.dict(fn.__globals__, {"aws": calls}), self.assertRaisesRegex(RuntimeError, "rollout failed"):
            fn(existing, definition, "next-" + "a" * 40, "paused", True)
        self.assertEqual([c.kwargs["taskDefinition"] for c in calls.call_args_list if c.args[1] == "update-service"], ["changed", "previous"])

    def test_pause_survives_regular_image_configuration(self):
        _, definition = self.fixture("false")
        baseline = {"environment": [], "secrets": []}
        api["configure_channex_staging"](baseline, meals=True, worker_enabled=api["staging_worker_value"](definition))
        self.assertEqual(next(e["value"] for e in baseline["environment"] if e["name"] == "PMS_CHANNEX_WORKER_ENABLED"), "false")

    def test_workflow_guard_rejects_wrong_service_before_aws(self):
        script = pathlib.Path(__file__).with_name("validate-channex-worker-state.sh")
        for service, state, staging, environment, activation, ok in (
            ("next-maps-canary", "paused", "true", "next", "false", True),
            ("next-maps-canary", "running", "true", "next", "false", True),
            ("next-target-backend", "paused", "true", "next", "false", False),
            ("next-maps-guest", "running", "true", "next", "false", False),
            ("next-maps-canary", "paused", "false", "next", "false", False),
            ("next-maps-canary", "paused", "true", "production", "false", False),
            ("next-maps-canary", "paused", "true", "next", "true", False),
            ("next-target-backend", "preserve", "false", "production", "false", True),
        ):
            env = {**os.environ, "SERVICE": service, "CHANNEX_WORKER_STATE": state,
                   "CHANNEX_STAGING": staging, "ENVIRONMENT": environment, "ACTIVATE_GUEST": activation}
            result = subprocess.run(["bash", str(script)], env=env, capture_output=True)
            self.assertEqual(result.returncode == 0, ok, (service, state, staging, environment, activation))
        # VAY-2108: claimed staging booking only on the canary in next, never with the restrictions canary.
        for service, staging, database, state, environment, activation, ok in (
            ("next-maps-canary", "false", "false", "preserve", "next", "false", True),
            ("next-target-backend", "false", "false", "preserve", "next", "false", False),
            ("next-maps-canary", "true", "false", "preserve", "next", "false", False),
            ("next-maps-canary", "false", "true", "preserve", "next", "false", False),
            ("next-maps-canary", "false", "false", "paused", "next", "false", False),
            ("next-maps-canary", "false", "false", "preserve", "production", "false", False),
            ("next-maps-canary", "false", "false", "preserve", "next", "true", False),
        ):
            env = {**os.environ, "SERVICE": service, "CHANNEX_STAGING_BOOKING": "true", "CHANNEX_STAGING": staging,
                   "CHANNEX_WORKER_DATABASE": database, "CHANNEX_WORKER_STATE": state, "ENVIRONMENT": environment,
                   "ACTIVATE_GUEST": activation}
            result = subprocess.run(["bash", str(script)], env=env, capture_output=True)
            self.assertEqual(result.returncode == 0, ok, (service, staging, database, state, environment, activation))
        workflow = pathlib.Path(__file__).parent.parent.joinpath(".github/workflows/deploy.yml").read_text()
        self.assertIn('if [ "$CHANNEX_STAGING_BOOKING" = true ]; then args+=(--channex-staging-booking); fi', workflow)
        for section in workflow.split("    steps:")[1:]:
            self.assertLess(section.index("bash scripts/validate-channex-worker-state.sh"), section.index("aws-actions/configure-aws-credentials"))

    def test_orphan_staging_routes_can_still_be_removed(self):
        fn = api["main"]
        condition = [{"Field": "host-header", "HostHeaderConfig": {"Values": ["next-api.vayada.com"]}},
                     {"Field": "path-pattern", "PathPatternConfig": {"Values": [f"/api/pms/properties/{api['PROPERTY']}/channex", f"/api/pms/properties/{api['PROPERTY']}/channex/*"]}}]
        def aws(aws_service, op, **kw):
            if op == "get-caller-identity": return {"Account": api["ACCOUNT"]}
            if op == "describe-services": return {"services": [{"taskDefinition": "baseline"}] if kw["services"] == ["vayada-next-api-service"] else []}
            if op == "describe-task-definition":
                assert kw["taskDefinition"] == "baseline"
                return {"taskDefinition": {"containerDefinitions": [{"name": "vayada-next-api"}]}}
            if op == "describe-target-groups": return {"TargetGroups": [{"TargetGroupName": api["GROUP"], "TargetGroupArn": "canary"}]}
            if op == "describe-tags": return {"TagDescriptions": [{"Tags": [{"Key": "Task", "Value": "VAY-1480"}]}]}
            if op == "describe-rules": return {"Rules": [{"RuleArn": "orphan", "Conditions": condition, "Actions": [{"TargetGroupArn": "canary"}]}]}
            if op == "delete-rule": return {}
            raise AssertionError(op)
        calls = MagicMock(side_effect=aws)
        with patch("sys.argv", ["deploy", "--image-sha", "next-" + "a" * 40, "--remove"]), patch.dict(fn.__globals__, {"aws": calls}):
            fn()
        self.assertEqual([c.kwargs for c in calls.call_args_list if c.args[1] == "delete-rule"], [{"RuleArn": "orphan"}])

    def test_worker_state_requires_staging_before_aws(self):
        fn = api["main"]
        calls = MagicMock()
        with patch("sys.argv", ["deploy", "--image-sha", "next-" + "a" * 40, "--channex-worker-state", "paused"]), patch.dict(fn.__globals__, {"aws": calls}):
            with self.assertRaisesRegex(ValueError, "require --channex-staging"):
                fn()
        calls.assert_not_called()


class GuestFrontendSelection(unittest.TestCase):
    def setUp(self):
        self.frontend = runpy.run_path(str(pathlib.Path(__file__).with_name("deploy-next-maps-frontends.py")))

    def test_guest_only_selection_and_legacy_default(self):
        main = self.frontend["main"]
        deploy = MagicMock()
        aws = MagicMock(return_value={"Account": self.frontend["ACCOUNT"]})
        sha, digest = "a" * 40, "sha256:" + "b" * 64
        with patch.dict(main.__globals__, {"deploy": deploy, "aws": aws}):
            main(["--guest-image-sha", "next-" + sha, "--guest-image-digest", digest])
            kind, baseline, _, host = self.frontend["SPECS"][0]
            deploy.assert_called_once_with((kind, baseline, sha, host), False, digest)
            deploy.reset_mock()
            main([])
            self.assertEqual([call.args[0] for call in deploy.call_args_list], self.frontend["SPECS"])

    def test_guest_only_removal_preserves_admin_preview(self):
        main = self.frontend["main"]
        deploy = MagicMock()
        aws = MagicMock(return_value={"Account": self.frontend["ACCOUNT"]})
        with patch.dict(main.__globals__, {"deploy": deploy, "aws": aws}):
            main(["--remove-guest"])
        deploy.assert_called_once_with(self.frontend["SPECS"][0], True, None)

    def test_invalid_selection_rejected_before_aws(self):
        main = self.frontend["main"]
        aws, deploy = MagicMock(), MagicMock()
        for argv in (["--guest-image-sha", "", "--guest-image-digest", ""],
                     ["--guest-image-digest", ""],
                     ["--guest-image-sha", "next-latest"],
                     ["--guest-image-sha", "next-" + "a" * 40],
                     ["--guest-image-digest", "sha256:" + "b" * 64],
                     ["--remove", "--guest-image-sha", "next-" + "a" * 40],
                     ["--remove-guest", "--guest-image-sha", "next-" + "a" * 40]):
            with self.subTest(argv=argv), patch.dict(main.__globals__, {"aws": aws, "deploy": deploy}):
                with self.assertRaises(SystemExit):
                    main(argv)
        aws.assert_not_called()
        deploy.assert_not_called()

    def test_digest_mismatch_prevents_task_or_route_mutation(self):
        deploy = self.frontend["deploy"]
        def aws(service, op, **kwargs):
            if op == "describe-services":
                if kwargs["services"] == ["vayada-next-maps-guest-service"]:
                    return {"services": []}
                return {"services": [{"loadBalancers": [{"targetGroupArn": "baseline"}]}]}
            if op == "describe-target-groups":
                return {"TargetGroups": [{"TargetGroupName": "baseline", "TargetGroupArn": "baseline"}]}
            if op == "describe-rules":
                return {"Rules": [{"Priority": "10", "Actions": [{"TargetGroupArn": "baseline"}]}]}
            if op == "describe-images":
                return {"imageDetails": [{"imageDigest": "sha256:" + "c" * 64}]}
            raise AssertionError("Unexpected AWS call: " + op)
        with patch.dict(deploy.__globals__, {"aws": aws}):
            with self.assertRaisesRegex(ValueError, "digest does not match"):
                deploy(self.frontend["SPECS"][0], expected_digest="sha256:" + "b" * 64)

    def test_guest_removal_rejects_rule_drift_before_mutation(self):
        deploy = self.frontend["deploy"]
        expected = [{"Field": "host-header", "HostHeaderConfig": {
            "Values": ["codex-test-hotel-not-bookable.next-booking.vayada.com"]}}]
        cases = (
            ([{"RuleArn": "wrong", "Conditions": [{"Field": "host-header", "HostHeaderConfig": {
                "Values": ["other.next-booking.vayada.com"]}}], "Actions": [{"TargetGroupArn": "guest"}]}],
             "unexpected conditions"),
            ([{"RuleArn": str(index), "Conditions": expected, "Actions": [{"TargetGroupArn": "guest"}]}
              for index in range(2)], "multiple listener rules"),
        )
        for rules, error in cases:
            def aws(service, op, **kwargs):
                if op == "describe-services":
                    if kwargs["services"] == ["vayada-next-maps-guest-service"]:
                        return {"services": [{"status": "ACTIVE", "tags": [{"key": "Task", "value": "VAY-1480"}]}]}
                    return {"services": [{"loadBalancers": [{"targetGroupArn": "baseline"}]}]}
                if op == "describe-target-groups":
                    return {"TargetGroups": [
                        {"TargetGroupName": "vayada-next-maps-guest", "TargetGroupArn": "guest"},
                        {"TargetGroupName": "baseline", "TargetGroupArn": "baseline"},
                    ]}
                if op == "describe-tags":
                    return {"TagDescriptions": [{"Tags": [{"Key": "Task", "Value": "VAY-1480"}]}]}
                if op == "describe-rules":
                    return {"Rules": rules}
                raise AssertionError("Unexpected mutation: " + op)
            calls = MagicMock(side_effect=aws)
            with self.subTest(error=error), patch.dict(deploy.__globals__, {"aws": calls}):
                with self.assertRaisesRegex(ValueError, error):
                    deploy(self.frontend["SPECS"][0], remove=True)
            self.assertFalse(any(call.args[1] in {"delete-rule", "update-service", "delete-service"}
                                 for call in calls.call_args_list))


if __name__ == "__main__":
    unittest.main()
