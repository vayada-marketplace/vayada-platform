import copy
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("pause", ROOT / "scripts/pause-next-api-channex-worker.py")
pause = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pause)


def fixture():
    return {"family":"vayada-next-api", "taskRoleArn":"unchanged", "containerDefinitions":[{
        "name":"vayada-next-api", "image":"269416271598.dkr.ecr.eu-west-1.amazonaws.com/vayada-next-api@sha256:" + "a"*64,
        "environment":[{"name":"PMS_CHANNEX_CONNECTION_MODE", "value":"mutating"},
                       {"name":"PMS_CHANNEX_REVIEWS_MODE", "value":"mutating"}],
        "secrets":[{"name":"TARGET_DATABASE_URL", "valueFrom":"runtime"}]}]}


class PauseWorkerTest(unittest.TestCase):
    def test_only_durable_management_is_paused_and_replay_is_idempotent(self):
        for prior in [[], [{"name":"PMS_CHANNEX_WORKER_ENABLED","value":"true"}],
                      [{"name":"PMS_CHANNEX_WORKER_ENABLED","value":"false"}]*2]:
            task = fixture()
            expected = copy.deepcopy(task)
            task["containerDefinitions"][0]["environment"] += prior
            expected["containerDefinitions"][0]["environment"] = [
                {"name":"PMS_CHANNEX_REVIEWS_MODE", "value":"mutating"},
                {"name":"PMS_CHANNEX_WORKER_ENABLED", "value":"false"},
                *[{"name":f"PMS_CHANNEX_{capability}_MODE", "value":"observe_only"} for capability in
                  ("CONNECTION", "PROVISIONING", "ARI_SYNC", "BOOKING_SYNC", "MARKUPS", "MESSAGING")],
            ]
            self.assertEqual(pause.pause_worker(task), expected)
            self.assertEqual(pause.pause_worker(task), expected)

    def test_rejects_wrong_family_mutable_image_duplicate_container_and_secret_override(self):
        cases = []
        task=fixture();task["family"]="vayada-next-maps-canary";cases.append(task)
        task=fixture();task["containerDefinitions"][0]["image"]="next-api:latest";cases.append(task)
        task=fixture();task["containerDefinitions"]*=2;cases.append(task)
        for name in pause.PAUSED_ENV:
            task=fixture();task["containerDefinitions"][0]["secrets"].append({"name":name,"valueFrom":"unsafe"});cases.append(task)
        for task in cases:
            with self.assertRaises(ValueError):pause.pause_worker(task)

    def test_other_services_never_open_task_files(self):
        for service in ["next-maps-canary","next-booking-frontend",""]:
            with patch.dict(os.environ,{"SERVICE":service},clear=True), patch.object(Path,"read_text") as read:
                pause.main()
            read.assert_not_called()

    def test_primary_and_rollback_are_both_paused(self):
        with tempfile.TemporaryDirectory() as directory:
            paths=[Path(directory)/name for name in ["primary.json","rollback.json"]]
            for path in paths:path.write_text(json.dumps(fixture()))
            with patch.dict(os.environ,{"SERVICE":"next-target-backend","TASK_DEFINITION":str(paths[0]),"ROLLBACK_TASK_DEFINITION":str(paths[1])},clear=True):
                pause.main()
            self.assertEqual(json.loads(paths[0].read_text()),pause.pause_worker(fixture()))
            self.assertEqual(paths[0].read_text(),paths[1].read_text())

    def test_invalid_rollback_leaves_both_files_unchanged(self):
        with tempfile.TemporaryDirectory() as directory:
            primary=Path(directory)/"primary.json";rollback=Path(directory)/"rollback.json"
            primary.write_text(json.dumps(fixture()));rollback.write_text('{}')
            before=primary.read_text()
            with patch.dict(os.environ,{"SERVICE":"next-target-backend","TASK_DEFINITION":str(primary),"ROLLBACK_TASK_DEFINITION":str(rollback)},clear=True), self.assertRaises(ValueError):
                pause.main()
            self.assertEqual(primary.read_text(),before)
            self.assertEqual(rollback.read_text(),'{}')

    def test_paused_config_boots_without_a_worker_database(self):
        root=os.environ.get("VAYADA_WORKER_IMAGE_FIXTURE_ROOT")
        if not root:self.skipTest("Pass compiled app path for cross-repo config check")
        config=(Path(root)/"apps/api/dist/config.js").as_uri()
        routing=(Path(root)/"apps/api/dist/channexManagementDatabaseRouting.js").as_uri()
        env={e["name"]:e["value"] for e in pause.pause_worker(fixture())["containerDefinitions"][0]["environment"]}
        env.update({"CHANNEX_API_BASE_URL":"https://app.channex.io","CHANNEX_API_KEY":"synthetic","TARGET_DATABASE_URL":"postgresql://general@localhost/test","PMS_OPERATIONS_SOURCE":"target"})
        code=f"import {{loadConfig}} from {json.dumps(config)}; import {{resolveChannexManagementDatabaseRouting as route}} from {json.dumps(routing)}; const c=loadConfig({json.dumps(env)}).channexManagement; if(c.workerEnabled || Object.keys(route({{config:c,commandsMutating:true}})).length) throw Error('Worker must stay paused');"
        result=subprocess.run(["node","--input-type=module","-e",code],capture_output=True,text=True)
        self.assertEqual(result.returncode,0,result.stderr)

    def test_terraform_matches_deployment_pause(self):
        terraform=(ROOT/"infra/ecs.tf").read_text()
        for key,value in pause.PAUSED_ENV.items():
            if key in pause.CONNECTION_ENV or key in pause.CLAIMED_BOOKING_ENV or key in pause.CLAIMED_ARI_ENV:continue
            self.assertIn(f'{{ name = "{key}", value = "{value}" }}',terraform)
        # VAY-2108: booking sync and the claimed settings follow channex_claimed_scope only.
        self.assertIn('{ name = "PMS_CHANNEX_BOOKING_SYNC_MODE", value = var.channex_claimed_scope == "off" ? "observe_only" : "mutating" }',terraform)
        # VAY-2108 P2: ARI and provisioning follow the booking_ari stage only, always together.
        for key in pause.CLAIMED_ARI_ENV:
            self.assertIn(f'{{ name = "{key}", value = var.channex_claimed_scope == "booking_ari" ? "mutating" : "observe_only" }}',terraform)
        self.assertEqual(terraform.count('var.channex_claimed_scope == "booking_ari"'),2)
        self.assertIn('], var.channex_claimed_scope == "off" ? [] : [\n        { name = "PMS_CHANNEX_SCOPE", value = "claimed" },\n        { name = "PMS_CHANNEX_OWNED_PROPERTY_IDS", value = join(",", var.channex_owned_property_ids) },\n        { name = "CHANNEX_ADMIN_MANUAL_BOOKING_SYNC_MODE", value = "target-owned" },\n        { name = "PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED", value = tostring(var.channex_offer_ari_delivery_enabled) },\n        # VAY-2565: only while a hotel is listed, so an empty list leaves the task definition as it is.\n        ], length(var.channex_availability_batch_property_ids) == 0 ? [] : [\n        { name = "PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS", value = join(",", var.channex_availability_batch_property_ids) },\n        # VAY-2605: Booking.com and Airbnb messages in the PMS Inbox; each list only while it names a hotel.\n        ], length(var.channex_message_property_ids) == 0 ? [] : [\n        { name = "PMS_CHANNEX_MESSAGE_PROPERTY_IDS", value = join(",", var.channex_message_property_ids) },\n        ], length(var.channex_message_reply_property_ids) == 0 ? [] : [\n        { name = "PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS", value = join(",", var.channex_message_reply_property_ids) },\n        # VAY-2654: ownership from claims; "list" leaves the task definition as it is.\n        ], var.channex_claimed_scope == "off" || var.channex_claimed_ownership == "list" ? [] : [\n        { name = "PMS_CHANNEX_OWNERSHIP", value = "claims" },\n        # VAY-2656: self-serve set-up for the pilot hotels; off leaves the task definition as it is.\n        ], !var.channex_self_serve ? [] : [\n        { name = "PMS_CHANNEX_SELF_SERVE", value = "true" },\n        ], !var.channex_self_serve || length(var.channex_self_serve_property_ids) == 0 ? [] : [\n        { name = "PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS", value = join(",", var.channex_self_serve_property_ids) },\n        # VAY-2652: every hotel owner instead of the pilot list; off leaves the task definition as it is.\n        ], !var.channex_self_serve || !var.channex_self_serve_all_owners ? [] : [\n        { name = "PMS_CHANNEX_SELF_SERVE_ALL_OWNERS", value = "true" },\n        # VAY-2679: only when switched off; on is the app\'s default and leaves the task definition as it is.\n        ], var.channex_self_serve_batch ? [] : [\n        { name = "PMS_CHANNEX_SELF_SERVE_BATCH", value = "false" },\n        # VAY-2684: only when it isn\'t the app\'s default, so the default leaves the task definition as it is.\n        ], var.channex_free_rooms_first == "self_serve" ? [] : [\n        { name = "PMS_CHANNEX_FREE_ROOMS_FIRST", value = var.channex_free_rooms_first },\n        # VAY-2675: only when switched on, so the default (off) leaves the task definition as it is.\n        ], var.channex_offer_auto_update == "off" ? [] : [\n        { name = "PMS_CHANNEX_OFFER_AUTO_UPDATE", value = var.channex_offer_auto_update },\n      ])',terraform)
        # VAY-2656: self-serve only with booking_ari, claims ownership and the connection worker; the pilot list
        # needs the switch and never names an owned or reserved hotel (the pause keeps the same shape).
        self.assertIn('contains(["booking_ari"], var.channex_claimed_scope) && var.channex_claimed_ownership == "claims" &&',terraform)
        self.assertIn('var.channex_self_serve || length(var.channex_self_serve_property_ids) == 0',terraform)
        for reserved in pause.RESERVED_PROPERTY_IDS:self.assertIn(f'"{reserved}"',terraform)
        # VAY-2654: claims ownership only with the claimed scope.
        self.assertIn('var.channex_claimed_ownership == "list" || var.channex_claimed_scope != "off"',terraform)
        self.assertIn('contains(["list", "claims"], var.channex_claimed_ownership)',(ROOT/"infra/channex_claimed_scope.tf").read_text())
        # VAY-2565: a batch list names only owned hotels and only with booking_ari.
        self.assertIn('contains(["booking_ari"], var.channex_claimed_scope) &&\n        length(setsubtract(toset(var.channex_availability_batch_property_ids), toset(var.channex_owned_property_ids))) == 0',terraform)
        # D3: delivery is declared only inside the claimed settings and only with booking_ari.
        self.assertIn('!var.channex_offer_ari_delivery_enabled || contains(["booking_ari"], var.channex_claimed_scope)',terraform)
        self.assertIn('var.channex_claimed_scope == "off" || var.channex_connection_worker_enabled',terraform)
        self.assertIn('{ name = "CHANNEX_WEBHOOK_INTAKE_MODE", value = "observe_only" }',terraform)
        variables=(ROOT/"infra/channex_claimed_scope.tf").read_text()
        self.assertIn('contains(["off", "booking", "booking_ari"], var.channex_claimed_scope)',variables)
        for reserved in pause.RESERVED_PROPERTY_IDS:self.assertIn(f'"{reserved}"',variables)
        # VAY-2055: only the worker flag and connection mode follow the reviewed variables.
        self.assertIn('{ name = "PMS_CHANNEX_WORKER_ENABLED", value = tostring(var.channex_connection_worker_enabled) }',terraform)
        self.assertIn('{ name = "PMS_CHANNEX_CONNECTION_MODE", value = var.channex_connection_worker_enabled ? "mutating" : "observe_only" }',terraform)
        self.assertIn('(var.channex_connection_worker_secret_mapped || var.channex_connection_worker_enabled) ? [\n        { name = "PMS_CHANNEX_MANAGEMENT_DATABASE_URL", valueFrom = "/vayada/prod/target-database-channex-management-worker-url" },',terraform)
        self.assertIn('!var.channex_connection_worker_enabled || var.channex_connection_worker_secret_mapped',terraform)

    def connection_fixture(self,secret=pause.WORKER_SECRET_PARAMETER):
        task=fixture()
        container=task["containerDefinitions"][0]
        container["environment"]+=[{"name":"PMS_CHANNEX_WORKER_ENABLED","value":"true"}]
        if secret:container["secrets"].append({"name":pause.WORKER_SECRET_NAME,"valueFrom":secret})
        return task

    def test_declared_connection_scope_is_preserved_and_everything_else_stays_paused(self):
        for secret in (pause.WORKER_SECRET_PARAMETER,"arn:aws:ssm:eu-west-1:269416271598:parameter"+pause.WORKER_SECRET_PARAMETER):
            task=self.connection_fixture(secret)
            task["containerDefinitions"][0]["environment"].append({"name":"PMS_CHANNEX_ARI_SYNC_MODE","value":"mutating"})
            env={e["name"]:e["value"] for e in pause.pause_worker(task)["containerDefinitions"][0]["environment"]}
            self.assertEqual(env,{"PMS_CHANNEX_REVIEWS_MODE":"mutating",**pause.PAUSED_ENV,**pause.CONNECTION_ENV})
            once=pause.pause_worker(copy.deepcopy(task));self.assertEqual(once,pause.pause_worker(copy.deepcopy(once)))

    def test_mapped_secret_alone_or_partial_declaration_stays_paused(self):
        for mutate in (lambda c:c["environment"].remove({"name":"PMS_CHANNEX_WORKER_ENABLED","value":"true"}),
                       lambda c:c["environment"].remove({"name":"PMS_CHANNEX_CONNECTION_MODE","value":"mutating"})):
            task=self.connection_fixture();mutate(task["containerDefinitions"][0])
            env={e["name"]:e["value"] for e in pause.pause_worker(task)["containerDefinitions"][0]["environment"]}
            self.assertEqual(env,{"PMS_CHANNEX_REVIEWS_MODE":"mutating",**pause.PAUSED_ENV})

    def test_connection_scope_without_or_with_wrong_secret_is_paused_or_rejected(self):
        env={e["name"]:e["value"] for e in pause.pause_worker(self.connection_fixture(None))["containerDefinitions"][0]["environment"]}
        self.assertEqual(env,{"PMS_CHANNEX_REVIEWS_MODE":"mutating",**pause.PAUSED_ENV})
        for secret in ("/vayada/prod/target-database-runtime-url","/vayada/prod/target-database-url"):
            with self.assertRaises(ValueError):pause.pause_worker(self.connection_fixture(secret))
        task=self.connection_fixture();task["containerDefinitions"][0]["secrets"].append({"name":pause.WORKER_SECRET_NAME,"valueFrom":pause.WORKER_SECRET_PARAMETER})
        with self.assertRaises(ValueError):pause.pause_worker(task)
        task=self.connection_fixture();task["containerDefinitions"][0]["environment"].append({"name":"PMS_CHANNEX_WORKER_ENABLED","value":"false"})
        env={e["name"]:e["value"] for e in pause.pause_worker(task)["containerDefinitions"][0]["environment"]}
        self.assertEqual(env,{"PMS_CHANNEX_REVIEWS_MODE":"mutating",**pause.PAUSED_ENV})

    OWNED="0f0e2b9c-1d3a-4c5b-8e7f-1a2b3c4d5e6f,7a6b5c4d-3e2f-4a1b-9c8d-7e6f5a4b3c2d"

    def claimed_fixture(self,owned=OWNED):
        task=self.connection_fixture()
        task["containerDefinitions"][0]["environment"]+=[
            {"name":"PMS_CHANNEX_SCOPE","value":"claimed"},{"name":"PMS_CHANNEX_BOOKING_SYNC_MODE","value":"mutating"},
            {"name":"CHANNEX_ADMIN_MANUAL_BOOKING_SYNC_MODE","value":"target-owned"},
            {"name":"PMS_CHANNEX_OWNED_PROPERTY_IDS","value":owned},{"name":"CHANNEX_WEBHOOK_INTAKE_MODE","value":"observe_only"}]
        return task

    def env(self,task):
        return {e["name"]:e["value"] for e in pause.pause_worker(task)["containerDefinitions"][0]["environment"]}

    def test_declared_claimed_booking_scope_is_preserved_on_the_connection_scope(self):
        base={"PMS_CHANNEX_REVIEWS_MODE":"mutating","CHANNEX_WEBHOOK_INTAKE_MODE":"observe_only",**pause.PAUSED_ENV,**pause.CONNECTION_ENV}
        for owned in (self.OWNED,""):
            task=self.claimed_fixture(owned)
            task["containerDefinitions"][0]["environment"].append({"name":"PMS_CHANNEX_ARI_SYNC_MODE","value":"mutating"})
            self.assertEqual(self.env(task),{**base,**pause.CLAIMED_BOOKING_ENV,"PMS_CHANNEX_OWNED_PROPERTY_IDS":owned})
            once=pause.pause_worker(copy.deepcopy(task));self.assertEqual(once,pause.pause_worker(copy.deepcopy(once)))

    def test_anything_short_of_the_exact_claimed_shape_falls_back_without_claimed_settings(self):
        def set_env(name,value):
            def mutate(c):
                c["environment"]=[e for e in c["environment"] if e["name"]!=name]+([{"name":name,"value":value}] if value is not None else [])
            return mutate
        cases=[set_env("PMS_CHANNEX_SCOPE",None),set_env("PMS_CHANNEX_SCOPE","staging"),
               set_env("PMS_CHANNEX_BOOKING_SYNC_MODE","observe_only"),set_env("CHANNEX_ADMIN_MANUAL_BOOKING_SYNC_MODE","legacy-owned"),
               set_env("CHANNEX_WEBHOOK_INTAKE_MODE","mutating"),set_env("PMS_CHANNEX_OWNED_PROPERTY_IDS",None),
               set_env("PMS_CHANNEX_STAGING_RESTRICTIONS_PROPERTY_ID","65f6b2fc-c783-4963-9d6b-a85f82319769"),
               lambda c:c["environment"].append({"name":"PMS_CHANNEX_OWNED_PROPERTY_IDS","value":""})]
        first,second=self.OWNED.split(",")
        for owned in (f"{first},{first}",first.upper(),f"{first}, {second}",f"{first},","65f6b2fc-c783-4963-9d6b-a85f82319769","not-a-uuid"):
            cases.append(set_env("PMS_CHANNEX_OWNED_PROPERTY_IDS",owned))
        for mutate in cases:
            task=self.claimed_fixture();mutate(task["containerDefinitions"][0])
            env=self.env(task)
            self.assertEqual({k:env[k] for k in pause.PAUSED_ENV},{**pause.PAUSED_ENV,**pause.CONNECTION_ENV})
            self.assertFalse({"PMS_CHANNEX_SCOPE","PMS_CHANNEX_OWNED_PROPERTY_IDS","CHANNEX_ADMIN_MANUAL_BOOKING_SYNC_MODE"}&env.keys())
        # Without the connection scope the claimed declaration is paused with everything else.
        task=self.claimed_fixture();set_env("PMS_CHANNEX_WORKER_ENABLED","false")(task["containerDefinitions"][0])
        env=self.env(task)
        self.assertEqual({k:env[k] for k in pause.PAUSED_ENV},pause.PAUSED_ENV)
        self.assertFalse({"PMS_CHANNEX_SCOPE","PMS_CHANNEX_OWNED_PROPERTY_IDS"}&env.keys())

    def test_offer_ari_delivery_is_kept_only_next_to_a_kept_booking_ari_pair(self):
        delivery={"name":"PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED","value":"true"}
        def fixture_with(*extra):
            task=self.claimed_fixture()
            task["containerDefinitions"][0]["environment"]+=list(extra)
            return task
        pair=[{"name":"PMS_CHANNEX_ARI_SYNC_MODE","value":"mutating"},{"name":"PMS_CHANNEX_PROVISIONING_MODE","value":"mutating"}]
        env=self.env(fixture_with(*pair,delivery))
        self.assertEqual(env["PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED"],"true")
        self.assertEqual({k:env[k] for k in pause.CLAIMED_ARI_ENV},pause.CLAIMED_ARI_ENV)
        once=pause.pause_worker(fixture_with(*pair,delivery));self.assertEqual(once,pause.pause_worker(copy.deepcopy(once)))
        # Without the pair (booking only, half a pair) or with any other value, delivery is dropped (off).
        for extra in ([delivery],[pair[0],delivery],[*pair,{"name":"PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED","value":"1"}],
                      [*pair,{"name":"PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED","value":"false"}],[*pair,delivery,{"name":"PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED","value":"false"}]):
            self.assertNotIn("PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED",self.env(fixture_with(*extra)),extra)
        # A secret may not set it.
        task=fixture_with(*pair);task["containerDefinitions"][0]["secrets"].append({"name":"PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED","valueFrom":"x"})
        with self.assertRaises(ValueError):pause.pause_worker(task)

    def test_availability_batch_is_kept_only_next_to_a_kept_booking_ari_pair_for_owned_hotels(self):
        # VAY-2565: the batch list survives a deploy only with the booking_ari pair and only for owned hotels.
        first,second=self.OWNED.split(",")
        def batch(value):return {"name":"PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS","value":value}
        def fixture_with(*extra):
            task=self.claimed_fixture()
            task["containerDefinitions"][0]["environment"]+=list(extra)
            return task
        pair=[{"name":"PMS_CHANNEX_ARI_SYNC_MODE","value":"mutating"},{"name":"PMS_CHANNEX_PROVISIONING_MODE","value":"mutating"}]
        for value in (first,f"{second},{first}"):
            env=self.env(fixture_with(*pair,batch(value)))
            self.assertEqual(env["PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS"],value)
            self.assertEqual({k:env[k] for k in pause.CLAIMED_ARI_ENV},pause.CLAIMED_ARI_ENV)
        once=pause.pause_worker(fixture_with(*pair,batch(first)));self.assertEqual(once,pause.pause_worker(copy.deepcopy(once)))
        # Without the pair (booking only, half a pair), naming a hotel that isn't owned, a duplicate, nothing,
        # a malformed list or two declarations: dropped, so no hotel is listed.
        other="1b2c3d4e-5f60-4718-9a0b-1c2d3e4f5a6b"
        for extra in ([batch(first)],[pair[0],batch(first)],[*pair,batch(other)],[*pair,batch(f"{first},{other}")],
                      [*pair,batch(f"{first},{first}")],[*pair,batch("")],[*pair,batch(first.upper())],[*pair,batch(f"{first},")],
                      [*pair,batch(first),batch(second)]):
            self.assertNotIn("PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS",self.env(fixture_with(*extra)),extra)
        # A secret may not set it.
        task=fixture_with(*pair,batch(first));task["containerDefinitions"][0]["secrets"].append({"name":"PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS","valueFrom":"x"})
        with self.assertRaises(ValueError):pause.pause_worker(task)

    def test_message_lists_are_kept_only_next_to_a_kept_claimed_booking_shape_for_owned_hotels(self):
        # VAY-2605: the PMS Inbox message lists survive a deploy only with the claimed booking shape and only
        # for owned hotels, replies only for message hotels; otherwise both are dropped (no hotel listed).
        first,second=self.OWNED.split(",")
        def messages(value):return {"name":"PMS_CHANNEX_MESSAGE_PROPERTY_IDS","value":value}
        def replies(value):return {"name":"PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS","value":value}
        def fixture_with(*extra):
            task=self.claimed_fixture()
            task["containerDefinitions"][0]["environment"]+=list(extra)
            return task
        env=self.env(fixture_with(messages(f"{first},{second}"),replies(first)))
        self.assertEqual((env["PMS_CHANNEX_MESSAGE_PROPERTY_IDS"],env["PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS"]),(f"{first},{second}",first))
        env=self.env(fixture_with(messages(first)))
        self.assertEqual(env["PMS_CHANNEX_MESSAGE_PROPERTY_IDS"],first);self.assertNotIn("PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS",env)
        once=pause.pause_worker(fixture_with(messages(first),replies(first)));self.assertEqual(once,pause.pause_worker(copy.deepcopy(once)))
        other="1b2c3d4e-5f60-4718-9a0b-1c2d3e4f5a6b"
        for extra in ([replies(first)],[messages(other)],[messages(f"{first},{other}")],[messages(f"{first},{first}")],
                      [messages("")],[messages(first.upper())],[messages(f"{first},")],[messages(first),messages(second)],
                      [messages(first),replies(second)],[messages(first),replies(first),replies(second)]):
            env=self.env(fixture_with(*extra))
            self.assertFalse({"PMS_CHANNEX_MESSAGE_PROPERTY_IDS","PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS"}&env.keys(),extra)
        # Without the claimed booking shape (the pause drops the scope), both lists go with it.
        task=fixture_with(messages(first),replies(first))
        task["containerDefinitions"][0]["environment"]=[e for e in task["containerDefinitions"][0]["environment"] if e["name"]!="PMS_CHANNEX_SCOPE"]
        env=self.env(task)
        self.assertFalse({"PMS_CHANNEX_SCOPE","PMS_CHANNEX_MESSAGE_PROPERTY_IDS","PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS"}&env.keys())
        # A secret may not set either.
        for name in ("PMS_CHANNEX_MESSAGE_PROPERTY_IDS","PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS"):
            task=fixture_with(messages(first));task["containerDefinitions"][0]["secrets"].append({"name":name,"valueFrom":"x"})
            with self.assertRaises(ValueError):pause.pause_worker(task)

    def test_claims_ownership_is_kept_only_next_to_a_kept_claimed_booking_shape(self):
        # VAY-2654: PMS_CHANNEX_OWNERSHIP=claims survives a deploy only with the claimed booking shape, declared
        # once; otherwise it is dropped and next-api owns exactly the owned list.
        def ownership(value):return {"name":"PMS_CHANNEX_OWNERSHIP","value":value}
        def fixture_with(*extra):
            task=self.claimed_fixture()
            task["containerDefinitions"][0]["environment"]+=list(extra)
            return task
        self.assertEqual(self.env(fixture_with(ownership("claims")))["PMS_CHANNEX_OWNERSHIP"],"claims")
        once=pause.pause_worker(fixture_with(ownership("claims")));self.assertEqual(once,pause.pause_worker(copy.deepcopy(once)))
        for extra in ([ownership("list")],[ownership("CLAIMS")],[ownership("")],[ownership("claims"),ownership("list")]):
            self.assertNotIn("PMS_CHANNEX_OWNERSHIP",self.env(fixture_with(*extra)),extra)
        task=fixture_with(ownership("claims"))
        task["containerDefinitions"][0]["environment"]=[e for e in task["containerDefinitions"][0]["environment"] if e["name"]!="PMS_CHANNEX_SCOPE"]
        self.assertFalse({"PMS_CHANNEX_SCOPE","PMS_CHANNEX_OWNERSHIP"}&self.env(task).keys())
        task=fixture_with(ownership("claims"));task["containerDefinitions"][0]["secrets"].append({"name":"PMS_CHANNEX_OWNERSHIP","valueFrom":"x"})
        with self.assertRaises(ValueError):pause.pause_worker(task)

    def test_self_serve_is_kept_only_with_booking_ari_claims_ownership_and_the_connection_scope(self):
        # VAY-2656: self-serve set-up and its pilot list survive a deploy only next to a kept booking_ari pair,
        # kept ownership from claims and the connection scope (the app refuses it otherwise); else both dropped.
        pilot="2656aaaa-0000-4000-8000-000000000001"
        def e(name,value):return {"name":name,"value":value}
        full=[e("PMS_CHANNEX_ARI_SYNC_MODE","mutating"),e("PMS_CHANNEX_PROVISIONING_MODE","mutating"),
              e("PMS_CHANNEX_OWNERSHIP","claims"),e("PMS_CHANNEX_SELF_SERVE","true"),
              e("PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS",pilot)]
        def fixture_with(entries):
            task=self.claimed_fixture()
            task["containerDefinitions"][0]["environment"]+=list(entries)
            return task
        kept=self.env(fixture_with(full))
        self.assertEqual((kept["PMS_CHANNEX_SELF_SERVE"],kept["PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS"]),("true",pilot))
        once=pause.pause_worker(fixture_with(full));self.assertEqual(once,pause.pause_worker(copy.deepcopy(once)))
        # On without a pilot list stays on (no hotel may start).
        without=[x for x in full if x["name"]!="PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS"]
        env=self.env(fixture_with(without));self.assertEqual(env["PMS_CHANNEX_SELF_SERVE"],"true");self.assertNotIn("PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS",env)
        # VAY-2652: every owner survives exactly as "true" with no pilot list; anything else turns self-serve off.
        every="PMS_CHANNEX_SELF_SERVE_ALL_OWNERS"
        env=self.env(fixture_with(without+[e(every,"true")]))
        self.assertEqual((env["PMS_CHANNEX_SELF_SERVE"],env[every]),("true","true"));self.assertNotIn("PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS",env)
        for odd in ([e(every,"TRUE")],[e(every,"true"),e(every,"false")],[e(every,"false")]):
            self.assertFalse({"PMS_CHANNEX_SELF_SERVE",every}&self.env(fixture_with(without+odd)).keys())
        self.assertFalse({"PMS_CHANNEX_SELF_SERVE",every,"PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS"}&self.env(fixture_with(full+[e(every,"true")])).keys())
        self.assertNotIn(every,self.env(fixture_with([x for x in without if x["name"]!="PMS_CHANNEX_OWNERSHIP"]+[e(every,"true")])))
        task=fixture_with(without+[e(every,"true")]);task["containerDefinitions"][0]["secrets"].append({"name":every,"valueFrom":"x"})
        with self.assertRaises(ValueError):pause.pause_worker(task)
        # VAY-2679: batches off stays off across a deploy, also when declared oddly; on is never written.
        batch="PMS_CHANNEX_SELF_SERVE_BATCH"
        self.assertNotIn(batch,kept)
        self.assertNotIn(batch,self.env(fixture_with(full+[e(batch,"true")])))
        for odd in ([e(batch,"false")],[e(batch,"true"),e(batch,"false")],[e(batch,"")]):
            off=self.env(fixture_with(full+odd));self.assertEqual((off[batch],off["PMS_CHANNEX_SELF_SERVE"]),("false","true"))
        self.assertEqual(self.env(fixture_with(without+[e(batch,"false")]))[batch],"false")
        # VAY-2684: the pause doesn't manage this one: a deploy carries it as it is.
        order=self.env(fixture_with(full+[e("PMS_CHANNEX_FREE_ROOMS_FIRST","all")]));self.assertEqual(order["PMS_CHANNEX_FREE_ROOMS_FIRST"],"all")
        # VAY-2675: nor this one: the meals switch goes through a deploy as it is.
        meals=self.env(fixture_with(full+[e("PMS_CHANNEX_OFFER_AUTO_UPDATE","self_serve")]));self.assertEqual(meals["PMS_CHANNEX_OFFER_AUTO_UPDATE"],"self_serve")
        # Off also without self-serve: connected hotels keep syncing while new set-ups are off.
        self.assertEqual(self.env(fixture_with([x for x in full if x["name"]!="PMS_CHANNEX_SELF_SERVE"]+[e(batch,"false")]))[batch],"false")
        owned_first=self.OWNED.split(",")[0]
        for name,changed in (("no ARI pair",[x for x in full if x["name"]!="PMS_CHANNEX_ARI_SYNC_MODE"]),
                             ("ownership from the list",[x for x in full if x["name"]!="PMS_CHANNEX_OWNERSHIP"]),
                             ("switch not exactly true",[x if x["name"]!="PMS_CHANNEX_SELF_SERVE" else e("PMS_CHANNEX_SELF_SERVE","TRUE") for x in full]),
                             ("switch twice",full+[e("PMS_CHANNEX_SELF_SERVE","false")]),
                             ("owned hotel on the pilot list",[x if x["name"]!="PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS" else e(x["name"],owned_first) for x in full]),
                             ("reserved test hotel",[x if x["name"]!="PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS" else e(x["name"],"65f6b2fc-c783-4963-9d6b-a85f82319769") for x in full]),
                             ("duplicate pilot",[x if x["name"]!="PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS" else e(x["name"],f"{pilot},{pilot}") for x in full]),
                             ("not a UUID",[x if x["name"]!="PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS" else e(x["name"],"TEST-ONLY") for x in full])):
            with self.subTest(name):
                self.assertFalse({"PMS_CHANNEX_SELF_SERVE","PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS"}&self.env(fixture_with(changed)).keys())
        # Without the connection scope (worker secret missing) nothing of the claimed shape is kept.
        task=fixture_with(full);task["containerDefinitions"][0]["secrets"]=[]
        self.assertFalse({"PMS_CHANNEX_SELF_SERVE","PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS"}&self.env(task).keys())
        for name in ("PMS_CHANNEX_SELF_SERVE","PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS",batch):
            task=fixture_with(full);task["containerDefinitions"][0]["secrets"].append({"name":name,"valueFrom":"x"})
            with self.assertRaises(ValueError):pause.pause_worker(task)

    def test_booking_ari_pair_is_kept_only_when_both_are_declared_on_the_exact_booking_shape(self):
        base={"PMS_CHANNEX_REVIEWS_MODE":"mutating","CHANNEX_WEBHOOK_INTAKE_MODE":"observe_only",**pause.PAUSED_ENV,**pause.CONNECTION_ENV,
              **pause.CLAIMED_BOOKING_ENV,"PMS_CHANNEX_OWNED_PROPERTY_IDS":self.OWNED}
        def ari_fixture(**modes):
            task=self.claimed_fixture()
            c=task["containerDefinitions"][0]
            c["environment"]=[e for e in c["environment"] if e["name"] not in modes]+[{"name":k,"value":v} for k,v in modes.items() if v is not None]
            return task
        task=ari_fixture(PMS_CHANNEX_ARI_SYNC_MODE="mutating",PMS_CHANNEX_PROVISIONING_MODE="mutating")
        self.assertEqual(self.env(task),{**base,**pause.CLAIMED_ARI_ENV})
        once=pause.pause_worker(copy.deepcopy(task));self.assertEqual(once,pause.pause_worker(copy.deepcopy(once)))
        # Markups and messaging never follow, even next to a declared pair.
        task=ari_fixture(PMS_CHANNEX_ARI_SYNC_MODE="mutating",PMS_CHANNEX_PROVISIONING_MODE="mutating",PMS_CHANNEX_MARKUPS_MODE="mutating")
        self.assertEqual(self.env(task),{**base,**pause.CLAIMED_ARI_ENV})
        # Half a pair, a duplicate, or an unknown value: both paused, booking kept.
        for modes in ({"PMS_CHANNEX_ARI_SYNC_MODE":"mutating"},{"PMS_CHANNEX_PROVISIONING_MODE":"mutating"},
                      {"PMS_CHANNEX_ARI_SYNC_MODE":"mutating","PMS_CHANNEX_PROVISIONING_MODE":"on"}):
            self.assertEqual(self.env(ari_fixture(**modes)),base,modes)
        task=ari_fixture(PMS_CHANNEX_ARI_SYNC_MODE="mutating",PMS_CHANNEX_PROVISIONING_MODE="mutating")
        task["containerDefinitions"][0]["environment"].append({"name":"PMS_CHANNEX_ARI_SYNC_MODE","value":"observe_only"})
        self.assertEqual(self.env(task),base)
        # A pair without the exact booking shape loses the pair with the claimed settings.
        task=ari_fixture(PMS_CHANNEX_ARI_SYNC_MODE="mutating",PMS_CHANNEX_PROVISIONING_MODE="mutating",PMS_CHANNEX_BOOKING_SYNC_MODE="observe_only")
        env=self.env(task)
        self.assertEqual({k:env[k] for k in pause.PAUSED_ENV},{**pause.PAUSED_ENV,**pause.CONNECTION_ENV})
        self.assertFalse({"PMS_CHANNEX_SCOPE","PMS_CHANNEX_OWNED_PROPERTY_IDS"}&env.keys())

    def test_claimed_settings_cannot_come_from_a_secret(self):
        for name in ("PMS_CHANNEX_SCOPE","PMS_CHANNEX_OWNED_PROPERTY_IDS","CHANNEX_ADMIN_MANUAL_BOOKING_SYNC_MODE"):
            task=self.claimed_fixture();task["containerDefinitions"][0]["secrets"].append({"name":name,"valueFrom":"unsafe"})
            with self.assertRaises(ValueError):pause.pause_worker(task)


if __name__ == "__main__":unittest.main()
