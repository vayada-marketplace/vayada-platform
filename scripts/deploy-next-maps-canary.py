"""VAY-1480: CI-only staging API, routed exclusively to the reusable test hotel."""
import argparse
import copy
import json
import re
import subprocess
import time
import urllib.request

REGION = "eu-west-1"
ACCOUNT = "269416271598"
CLUSTER = "vayada-backend-cluster"
SERVICE = "vayada-next-maps-canary-service"
FAMILY = "vayada-next-maps-canary"
GROUP = "vayada-next-maps-canary"
LISTENER = f"arn:aws:elasticloadbalancing:{REGION}:{ACCOUNT}:listener/app/vayada-backend-alb/d0816fa04cda80b4/40f3e72670746dc7"
PROPERTY = "65f6b2fc-c783-4963-9d6b-a85f82319769"
SLUG = "codex-test-hotel-not-bookable"
SECRET = f"arn:aws:ssm:{REGION}:{ACCOUNT}:parameter/vayada/prod/next-google-places-server-test"
CHANNEX_SECRET = f"arn:aws:ssm:{REGION}:{ACCOUNT}:parameter/vayada/staging/next-channex-test-api-key"
CHANNEX_WEBHOOK_SECRET = f"arn:aws:ssm:{REGION}:{ACCOUNT}:parameter/vayada/staging/next-channex-webhook-token"
TAGS = [{"key": "Task", "value": "VAY-1480"}]


def target_group_config(source):
    return {key: source[key] for key in (
        "Protocol", "Port", "VpcId", "TargetType", "HealthCheckEnabled",
        "HealthCheckProtocol", "HealthCheckPort", "HealthCheckPath",
        "HealthCheckIntervalSeconds", "HealthCheckTimeoutSeconds",
        "HealthyThresholdCount", "UnhealthyThresholdCount", "Matcher",
    )}


def matching_conditions(actual, expected):
    # ALB repeats host/path values at the top level in describe-rules responses.
    normalized = []
    for condition in actual:
        item = dict(condition)
        config = {"host-header": "HostHeaderConfig", "path-pattern": "PathPatternConfig"}.get(item.get("Field"))
        if config and "Values" in item:
            if item["Values"] != item.get(config, {}).get("Values"):
                return False
            del item["Values"]
        normalized.append(item)
    return sorted(map(lambda c: json.dumps(c, sort_keys=True), normalized)) == sorted(
        map(lambda c: json.dumps(c, sort_keys=True), expected)
    )



PROBE_PATH = f"/api/ai/hotels/{SLUG}"


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def verify_active_publication():
    request = urllib.request.Request("https://next-api.vayada.com" + PROBE_PATH,
                                     headers={"Cache-Control": "no-cache", "Accept": "application/json"})
    with urllib.request.build_opener(NoRedirect).open(request, timeout=15) as response:
        if response.status != 200 or "no-store" not in response.headers.get("Cache-Control", "").lower().split(", "):
            raise RuntimeError("Current publication probe must return uncached HTTP 200")
        raw = response.read(1024 * 1024 + 1)
        if len(raw) > 1024 * 1024:
            raise RuntimeError("Current publication probe exceeded size limit")
        profile = json.loads(raw)
    hotel = profile.get("hotel", {})
    if not (profile.get("contractVersion") == "public-bookability.v1"
            and profile.get("publicVisibility") == "public_safe"
            and hotel.get("propertyId") == PROPERTY and hotel.get("slug") == SLUG
            and hotel.get("trust", {}).get("bookabilityStatus") == "bookable"
            and profile.get("freshness", {}).get("status") == "fresh"):
        raise RuntimeError("Test hotel has no current, fresh active publication")


def activate_guest(existing, group, owned_rules, conditions, digest):
    if not (group and existing and len(owned_rules) == len(conditions)):
        raise RuntimeError("Deploy all scoped canary routes before activation")
    primary = next(d for d in existing[0]["deployments"] if d["status"] == "PRIMARY")
    assert len(existing[0]["deployments"]) == 1
    assert primary["taskDefinition"] == existing[0]["taskDefinition"] and primary.get("rolloutState") == "COMPLETED"
    deployed = aws("ecs", "describe-task-definition", taskDefinition=existing[0]["taskDefinition"])["taskDefinition"]
    container = next(c for c in deployed["containerDefinitions"] if c["name"] == "vayada-next-api")
    assert container["image"].endswith("@" + digest)
    for name, value in [("API_BACKGROUND_WORKERS_ENABLED", "false"), ("PUBLIC_HOTEL_PROFILE_SOURCE", "active_publication"), ("GOOGLE_NEARBY_ENABLED", "true")]:
        assert {"name": name, "value": value} in container["environment"]
    health = aws("elbv2", "describe-target-health", TargetGroupArn=group["TargetGroupArn"])["TargetHealthDescriptions"]
    assert health and all(t["TargetHealth"]["State"] == "healthy" for t in health)
    probe_condition = next(c for c in conditions if any(PROBE_PATH in item.get("PathPatternConfig", {}).get("Values", []) for item in c))
    probe = [r for r in owned_rules if matching_conditions(r["Conditions"], probe_condition)]
    guest = [r for r in owned_rules if matching_conditions(r["Conditions"], conditions[2])]
    assert len(probe) == len(guest) == 1
    # A separate public-profile route reaches the same active-publication repository
    # as booking-web, without activating guest traffic or relying on old publish attempts.
    assert len(probe[0]["Actions"]) == 1
    action = probe[0]["Actions"][0]
    assert action["Type"] == "forward" and action.get("TargetGroupArn") == group["TargetGroupArn"]
    forwards = action.get("ForwardConfig", {}).get("TargetGroups", [])
    assert not forwards or (len(forwards) == 1 and forwards[0]["TargetGroupArn"] == group["TargetGroupArn"] and forwards[0].get("Weight", 1) > 0)
    verify_active_publication()
    aws("elbv2", "modify-rule", RuleArn=guest[0]["RuleArn"], Actions=[{"Type": "forward", "TargetGroupArn": group["TargetGroupArn"]}])
    print(json.dumps({"guestActivated": SLUG, "imageDigest": digest, "currentPublicationVerified": True}))


def aws(aws_service, operation, **values):
    result = subprocess.run(
        ["aws", aws_service, operation, "--region", REGION, "--output", "json",
         "--cli-input-json", json.dumps(values)],
        check=True, capture_output=True, text=True,
    )
    return json.loads(result.stdout) if result.stdout.strip() else {}


def verify_reviewed_digest(actual, reviewed, required=False):
    if required and not reviewed:
        raise ValueError("Worker database mapping requires the reviewed image digest")
    if reviewed and (not re.fullmatch(r"sha256:[a-f0-9]{64}", reviewed) or actual != reviewed):
        raise ValueError("ECR image digest differs from the reviewed image digest")


def run_image_probe(digest, probe):
    """Probe compiled config without AWS/DB credentials or container networking."""
    image = f"{ACCOUNT}.dkr.ecr.{REGION}.amazonaws.com/vayada-next-api@{digest}"
    password = subprocess.run(["aws", "ecr", "get-login-password", "--region", REGION],
                              check=True, capture_output=True, text=True).stdout
    subprocess.run(["docker", "login", "--username", "AWS", "--password-stdin",
                    f"{ACCOUNT}.dkr.ecr.{REGION}.amazonaws.com"], input=password,
                   check=True, capture_output=True, text=True)
    subprocess.run(["docker", "pull", image], check=True, capture_output=True, text=True)
    subprocess.run(["docker", "run", "--rm", "--network", "none", "--read-only", "--cap-drop", "ALL",
                    "--entrypoint", "node", image, "--input-type=module", "-e", probe],
                   check=True, capture_output=True, text=True)


def verify_claimed_booking_image(digest):
    """VAY-2108: an older image accepts the claimed env in loadConfig and fails only at startup."""
    run_image_probe(digest, """import { loadConfig } from '/app/apps/api/dist/config.js';
const c = loadConfig({TARGET_DATABASE_URL:'postgresql://synthetic', PMS_OPERATIONS_SOURCE:'target',
CHANNEX_API_BASE_URL:'https://staging.channex.io', CHANNEX_API_KEY:'synthetic', PMS_CHANNEX_WORKER_ENABLED:'false',
API_BACKGROUND_WORKERS_ENABLED:'false', PMS_CHANNEX_SCOPE:'claimed', PMS_CHANNEX_OWNED_PROPERTY_IDS:'%s',
PMS_CHANNEX_BOOKING_SYNC_MODE:'mutating', CHANNEX_ADMIN_MANUAL_BOOKING_SYNC_MODE:'target-owned'});
if(c.channexManagement.scope !== 'claimed' || JSON.stringify(c.channexManagement.ownedPropertyIds) !== JSON.stringify(['%s']))
  throw new Error('Claimed-booking-capable image required');
""" % (PROPERTY, PROPERTY))


def verify_inventory_image(digest, closure=False, no_show=False, published_offers=False, worker_database=False):
    probe = """import { loadConfig } from '/app/apps/api/dist/config.js';
const c = loadConfig({TARGET_DATABASE_URL:'postgresql://synthetic', PMS_OPERATIONS_SOURCE:'target',
CHANNEX_API_BASE_URL:'https://staging.channex.io', CHANNEX_API_KEY:'synthetic', PMS_CHANNEX_WORKER_ENABLED:'false',
API_BACKGROUND_WORKERS_ENABLED:'false', PMS_CHANNEX_ARI_SYNC_MODE:'mutating',
PMS_CHANNEX_STAGING_RESTRICTIONS_PROPERTY_ID:'%s', PMS_CHANNEX_STAGING_INVENTORY_ENABLED:'true'});
if(c.channexManagement.stagingInventoryEnabled !== true) throw new Error('Inventory-capable image required');
""" % PROPERTY
    if closure:
        probe += """
if(loadConfig({}).pmsRoomClosureEnabled !== false) throw new Error('Closure must default off');
if(loadConfig({PMS_ROOM_CLOSURE_ENABLED:'true'}).pmsRoomClosureEnabled !== true) throw new Error('Closure-capable image required');
"""
    if no_show:
        probe = probe.replace("PMS_CHANNEX_STAGING_INVENTORY_ENABLED:'true'", "PMS_CHANNEX_STAGING_INVENTORY_ENABLED:'true', PMS_CHANNEX_STAGING_NO_SHOW_ENABLED:'true'")
        probe += "\nif(c.channexManagement.stagingNoShowEnabled !== true) throw new Error('No-show-capable image required');"
    if published_offers:
        probe = probe.replace("PMS_CHANNEX_STAGING_INVENTORY_ENABLED:'true'", "PMS_CHANNEX_STAGING_INVENTORY_ENABLED:'true', PMS_CHANNEX_PROVISIONING_MODE:'mutating', PMS_CHANNEX_STAGING_PUBLISHED_OFFERS_ENABLED:'true'")
        probe += "\nif(c.channexManagement.stagingPublishedOffersEnabled !== true) throw new Error('Published-offer-capable image required');"
    if worker_database:
        probe += "\nconst {CHANNEX_MANAGEMENT_WORKER_ROLE:r}=await import('/app/apps/api/dist/jobs/channexManagementWorkerPrivileges.js'); if(r!=='vayada_next_channex_management_worker') throw new Error('Worker boundary image required'); await import('/app/apps/api/dist/jobs/channexManagementWorkerStartup.js');"
    run_image_probe(digest, probe)


def configure_channex_staging(container, meals=False, worker_enabled="true", inventory=False, closure=False, no_show=False, published_offers=False):
    if closure and worker_enabled != "false":
        raise ValueError("Room closure requires a paused staging worker")
    settings = {
        "CHANNEX_API_BASE_URL": "https://staging.channex.io",
        "CHANNEX_REVIEW_WEBHOOK_INTAKE_MODE": "observe_only",
        "PMS_CHANNEX_STAGING_RESTRICTIONS_PROPERTY_ID": PROPERTY,
        "PMS_CHANNEX_WORKER_ENABLED": worker_enabled,
        "PMS_CHANNEX_ARI_SYNC_MODE": "mutating",
        "PMS_CHANNEX_STAGING_MEALS_ENABLED": "true" if meals else "false",
        **{f"PMS_CHANNEX_{mode}_MODE": "observe_only" for mode in
           ("CONNECTION", "PROVISIONING", "BOOKING_SYNC", "MARKUPS", "MESSAGING", "REVIEWS", "IFRAME")},
    }
    if closure:
        settings["PMS_ROOM_CLOSURE_ENABLED"] = "true"
    if no_show:
        settings["PMS_CHANNEX_STAGING_NO_SHOW_ENABLED"] = "true"
    if inventory:
        settings["PMS_CHANNEX_STAGING_INVENTORY_ENABLED"] = "true"
    if published_offers:
        settings["PMS_CHANNEX_STAGING_PUBLISHED_OFFERS_ENABLED"] = "true"
    if meals or published_offers:
        settings["PMS_CHANNEX_PROVISIONING_MODE"] = "mutating"
    container["environment"] = [e for e in container["environment"] if e["name"] not in settings and e["name"] not in {"CHANNEX_API_KEY", "PMS_CHANNEX_STAGING_INVENTORY_ENABLED", "PMS_CHANNEX_STAGING_PUBLISHED_OFFERS_ENABLED", "PMS_ROOM_CLOSURE_ENABLED", "PMS_CHANNEX_STAGING_NO_SHOW_ENABLED"}]
    container["environment"] += [{"name": k, "value": v} for k, v in settings.items()]
    container["secrets"] = [e for e in container.get("secrets", []) if e["name"] not in {*settings, "CHANNEX_API_KEY", "PMS_CHANNEX_STAGING_INVENTORY_ENABLED", "PMS_CHANNEX_STAGING_PUBLISHED_OFFERS_ENABLED", "PMS_ROOM_CLOSURE_ENABLED", "PMS_CHANNEX_STAGING_NO_SHOW_ENABLED"}]
    container["secrets"].append({"name": "CHANNEX_API_KEY", "valueFrom": CHANNEX_SECRET})


CHANNEX_WORKER_SECRET_NAME = "PMS_CHANNEX_MANAGEMENT_DATABASE_URL"
CHANNEX_WORKER_SECRET_PARAMETER = "/vayada/prod/target-database-channex-management-worker-url"
# VAY-2108: production next-api may carry the claimed booking scope for production
# hotels. Every canary copies that env, so each mode except claimed booking drops it.
CLAIMED_SETTINGS = {"PMS_CHANNEX_SCOPE", "PMS_CHANNEX_OWNED_PROPERTY_IDS", "CHANNEX_ADMIN_MANUAL_BOOKING_SYNC_MODE"}


def drop_claimed_scope(container):
    names = {*CLAIMED_SETTINGS, "PMS_CHANNEX_BOOKING_SYNC_MODE"}
    container["environment"] = [e for e in container["environment"] if e["name"] not in names]
    container["environment"].append({"name": "PMS_CHANNEX_BOOKING_SYNC_MODE", "value": "observe_only"})
    container["secrets"] = [e for e in container.get("secrets", []) if e["name"] not in names]


FINANCE_EXPORT_WORKER_SECRET_NAME = "FINANCE_EXPORT_WORKER_DATABASE_URL"


def disable_finance_export(container):
    """VAY-2108: a canary never runs Finance exports. Canaries run without background workers, and
    the app refuses an enabled export worker without them, so the flag is forced off and the export
    worker's credential is not mapped into the canary."""
    container["environment"] = [e for e in container["environment"] if e["name"] != "FINANCE_EXPORT_WORKER_ENABLED"]
    container["environment"].append({"name": "FINANCE_EXPORT_WORKER_ENABLED", "value": "false"})
    container["secrets"] = [e for e in container.get("secrets", [])
                            if e["name"] not in {"FINANCE_EXPORT_WORKER_ENABLED", FINANCE_EXPORT_WORKER_SECRET_NAME}]


def disable_offer_ari_delivery(container):
    """VAY-2108 D3: a canary never delivers Channex offer ARI. Production may carry the flag with
    booking_ari; most canary modes set ARI sync observe_only, and the app refuses the flag then."""
    container["environment"] = [e for e in container["environment"] if e["name"] != "PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED"]
    container["environment"].append({"name": "PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED", "value": "false"})
    container["secrets"] = [e for e in container.get("secrets", []) if e["name"] != "PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED"]


def disable_availability_batch(container):
    """VAY-2565: a canary never sends batched Channex availability. Production may list its hotels
    (PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS) with booking_ari; dropping the list means no hotel."""
    container["environment"] = [e for e in container["environment"] if e["name"] != "PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS"]
    container["secrets"] = [e for e in container.get("secrets", []) if e["name"] != "PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS"]


def disable_claims_ownership(container):
    """VAY-2654: a canary never owns hotels from claims. Production may read its owned hotels from the
    database (PMS_CHANNEX_OWNERSHIP=claims), which would hand a canary sharing that database every
    claimed hotel; dropping it keeps the canary's own owned list (or none)."""
    container["environment"] = [e for e in container["environment"] if e["name"] != "PMS_CHANNEX_OWNERSHIP"]
    container["secrets"] = [e for e in container.get("secrets", []) if e["name"] != "PMS_CHANNEX_OWNERSHIP"]


def disable_self_serve(container):
    """VAY-2656: a canary never runs the self-serve Channex set-up. Production may let pilot hotels
    connect themselves (PMS_CHANNEX_SELF_SERVE, PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS or
    PMS_CHANNEX_SELF_SERVE_ALL_OWNERS), which needs
    ownership from claims; dropping both turns it off."""
    names = {"PMS_CHANNEX_SELF_SERVE", "PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS",
             "PMS_CHANNEX_SELF_SERVE_ALL_OWNERS"}
    container["environment"] = [e for e in container["environment"] if e["name"] not in names]
    container["secrets"] = [e for e in container.get("secrets", []) if e["name"] not in names]


def disable_channex_messages(container):
    """VAY-2605: a canary never imports or sends Booking.com and Airbnb messages. Production may list its
    hotels (PMS_CHANNEX_MESSAGE_PROPERTY_IDS, PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS); the app refuses
    them without the claimed scope or for hotels outside the owned list, so both are dropped."""
    names = {"PMS_CHANNEX_MESSAGE_PROPERTY_IDS", "PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS"}
    container["environment"] = [e for e in container["environment"] if e["name"] not in names]
    container["secrets"] = [e for e in container.get("secrets", []) if e["name"] not in names]


def configure_channex_claimed_booking(container):
    """Pull-only booking sync for the synthetic property against staging Channex, no worker."""
    settings = {
        "CHANNEX_API_BASE_URL": "https://staging.channex.io",
        "CHANNEX_WEBHOOK_INTAKE_MODE": "observe_only",
        "CHANNEX_REVIEW_WEBHOOK_INTAKE_MODE": "observe_only",
        "PMS_CHANNEX_SCOPE": "claimed",
        "PMS_CHANNEX_OWNED_PROPERTY_IDS": PROPERTY,
        "CHANNEX_ADMIN_MANUAL_BOOKING_SYNC_MODE": "target-owned",
        "PMS_CHANNEX_WORKER_ENABLED": "false",
        "PMS_CHANNEX_BOOKING_SYNC_MODE": "mutating",
        **{f"PMS_CHANNEX_{mode}_MODE": "observe_only" for mode in
           ("CONNECTION", "PROVISIONING", "ARI_SYNC", "MARKUPS", "MESSAGING", "REVIEWS", "IFRAME")},
    }
    dropped = {*settings, "CHANNEX_API_KEY", "CHANNEX_WEBHOOK_SECRET", CHANNEX_WORKER_SECRET_NAME}
    container["environment"] = [e for e in container["environment"]
                                if e["name"] not in dropped and not e["name"].startswith("PMS_CHANNEX_STAGING_")]
    container["environment"] += [{"name": k, "value": v} for k, v in settings.items()]
    container["secrets"] = [e for e in container.get("secrets", [])
                            if e["name"] not in dropped and not e["name"].startswith("PMS_CHANNEX_STAGING_")]
    container["secrets"].append({"name": "CHANNEX_API_KEY", "valueFrom": CHANNEX_SECRET})
GENERAL_RUNTIME_SECRET_PARAMETERS = {
    "/vayada/prod/target-database-runtime-url",
    f"arn:aws:ssm:{REGION}:{ACCOUNT}:parameter/vayada/prod/target-database-runtime-url",
}


def map_channex_worker_database(container):
    env = {e["name"]: e["value"] for e in container["environment"]}
    if (env.get("PMS_CHANNEX_WORKER_ENABLED") != "false" or
            env.get("CHANNEX_API_BASE_URL") != "https://staging.channex.io" or
            env.get("PMS_CHANNEX_STAGING_RESTRICTIONS_PROPERTY_ID") != PROPERTY):
        raise ValueError("Worker database mapping requires the paused scoped staging canary")
    if CHANNEX_WORKER_SECRET_NAME in env:
        raise ValueError("Worker database URL must come only from the reviewed secret")
    general = [x for x in container.get("secrets", []) if x["name"] == "TARGET_DATABASE_URL"]
    if len(general) != 1 or general[0].get("valueFrom") not in GENERAL_RUNTIME_SECRET_PARAMETERS:
        raise ValueError("General API runtime mapping must remain unchanged")
    container["secrets"] = [x for x in container["secrets"] if x["name"] != CHANNEX_WORKER_SECRET_NAME]
    container["secrets"].append({"name": CHANNEX_WORKER_SECRET_NAME, "valueFrom": CHANNEX_WORKER_SECRET_PARAMETER})


def verify_channex_worker_tasks(task_definition, digest):
    definition = aws("ecs", "describe-task-definition", taskDefinition=task_definition)["taskDefinition"]
    container = next(c for c in definition["containerDefinitions"] if c["name"] == "vayada-next-api")
    expected = copy.deepcopy(container)
    map_channex_worker_database(expected)
    if sorted(container["secrets"], key=lambda x: (x["name"], x["valueFrom"])) != sorted(expected["secrets"], key=lambda x: (x["name"], x["valueFrom"])):
        raise ValueError("Deployed worker secret mapping differs from the reviewed mapping")
    image = f"{ACCOUNT}.dkr.ecr.{REGION}.amazonaws.com/vayada-next-api@{digest}"
    if container["image"] != image:
        raise ValueError("Deployed worker image is not the reviewed immutable image")
    arns = aws("ecs", "list-tasks", cluster=CLUSTER, serviceName=SERVICE)["taskArns"]
    if not arns:
        raise ValueError("No running worker canary task")
    result = aws("ecs", "describe-tasks", cluster=CLUSTER, tasks=arns)
    if result.get("failures") or len(result["tasks"]) != len(arns):
        raise ValueError("Cannot attest every running worker canary task")
    for task in result["tasks"]:
        if task["taskDefinitionArn"] != task_definition or task["lastStatus"] != "RUNNING":
            raise ValueError("Worker canary rollout still contains another revision")
        actual = next(c for c in task["containers"] if c["name"] == "vayada-next-api")
        if actual.get("imageDigest") != digest or actual["image"] != image:
            raise ValueError("Running worker canary image differs from deployment")


def configure_channex_alerts(container):
    # Only the isolated receiver gets this token; all webhook families stay receipt-only.
    settings = {"CHANNEX_WEBHOOK_INTAKE_MODE": "observe_only", "CHANNEX_REVIEW_WEBHOOK_INTAKE_MODE": "observe_only"}
    container["environment"] = [e for e in container["environment"]
                                if e["name"] not in {*settings, "CHANNEX_WEBHOOK_SECRET"}]
    container["environment"] += [{"name": k, "value": v} for k, v in settings.items()]
    container["secrets"] = [e for e in container.get("secrets", [])
                            if e["name"] not in {*settings, "CHANNEX_WEBHOOK_SECRET"}]
    container["secrets"].append({"name": "CHANNEX_WEBHOOK_SECRET", "valueFrom": CHANNEX_WEBHOOK_SECRET})


def channex_alert_conditions():
    return [
        {"Field": "host-header", "HostHeaderConfig": {"Values": ["next-api.vayada.com"]}},
        {"Field": "path-pattern", "PathPatternConfig": {"Values": ["/webhooks/channex"]}},
        {"Field": "http-header", "HttpHeaderConfig": {
            "HttpHeaderName": "X-Vayada-Staging", "Values": ["operational-alerts"]}},
    ]



TASK_FIELDS = {"taskRoleArn", "executionRoleArn", "networkMode", "containerDefinitions", "volumes", "placementConstraints", "requiresCompatibilities", "cpu", "memory", "runtimePlatform", "ephemeralStorage", "pidMode", "ipcMode", "proxyConfiguration", "inferenceAccelerators", "enableFaultInjection", "family", "tags"}


def staging_worker_value(definition):
    container = next(c for c in definition["containerDefinitions"] if c["name"] == "vayada-next-api")
    values = [e["value"] for e in container.get("environment", []) if e["name"] == "PMS_CHANNEX_WORKER_ENABLED"]
    if len(values) != 1 or values[0] not in ("true", "false"):
        raise ValueError("Existing staging worker state is missing or ambiguous")
    return values[0]


def require_paused_closure_service(existing, definition, feature="Room closure"):
    if len(existing) != 1 or not definition:
        raise ValueError(f"{feature} requires an existing paused service")
    service = existing[0]
    deployments = service.get("deployments", [])
    if (len(deployments) != 1 or deployments[0].get("rolloutState") != "COMPLETED"
            or deployments[0].get("taskDefinition") != service.get("taskDefinition")
            or service.get("pendingCount") != 0 or service.get("runningCount", 0) < 1
            or service.get("runningCount") != service.get("desiredCount")
            or staging_worker_value(definition) != "false"):
        raise ValueError(f"{feature} requires a completed paused-service rollout")


def change_staging_worker(existing, definition, image_sha, state, meals, plan=False, inventory=False, no_show=False, reviewed_digest=None, mapped_worker_database=False):
    service = existing[0]
    primary = service["deployments"]
    assert len(primary) == 1 and primary[0]["rolloutState"] == "COMPLETED"
    assert primary[0]["taskDefinition"] == service["taskDefinition"]
    container = next(c for c in definition["containerDefinitions"] if c["name"] == "vayada-next-api")
    assert definition["family"] == FAMILY
    assert {"key": "Task", "value": "VAY-1480"} in definition["tags"]
    assert not (definition.keys() - TASK_FIELDS - {"taskDefinitionArn", "revision", "status", "requiresAttributes", "compatibilities", "registeredAt", "registeredBy", "deregisteredAt"}), "Unrecognized task settings require review"
    env = {e["name"]: e["value"] for e in container["environment"]}
    expected = {"environment": [], "secrets": []}
    # Workflow feature flags also preserve owned routes. Validate the deployed
    # task from its own exact settings so an atomic resume can quiesce a
    # producer and the subsequent pause can still preserve that route.
    configure_channex_staging(
        expected,
        meals=env.get("PMS_CHANNEX_STAGING_MEALS_ENABLED") == "true",
        worker_enabled=staging_worker_value(definition),
        inventory=inventory,
        no_show=env.get("PMS_CHANNEX_STAGING_NO_SHOW_ENABLED") == "true",
        published_offers=env.get("PMS_CHANNEX_STAGING_PUBLISHED_OFFERS_ENABLED") == "true",
    )
    for e in expected["environment"]:
        if e["name"] in {"PMS_CHANNEX_REVIEWS_MODE", "CHANNEX_REVIEW_WEBHOOK_INTAKE_MODE"} and e["name"] not in env:
            continue  # Older canaries default reviews to observe-only.
        assert [x for x in container["environment"] if x["name"] == e["name"]] == [e]
    assert [e for e in container["environment"] if e["name"] == "API_BACKGROUND_WORKERS_ENABLED"] == [{"name": "API_BACKGROUND_WORKERS_ENABLED", "value": "false"}]
    assert "CHANNEX_API_KEY" not in env
    assert [x for x in container["secrets"] if x["name"] == "CHANNEX_API_KEY"] == expected["secrets"]
    assert not any(x["name"] in {e["name"] for e in expected["environment"]} | {"API_BACKGROUND_WORKERS_ENABLED"} for x in container["secrets"])
    digest = aws("ecr", "describe-images", repositoryName="vayada-next-api", imageIds=[{"imageTag": image_sha}])["imageDetails"][0]["imageDigest"]
    assert re.fullmatch(r"sha256:[a-f0-9]{64}", digest)
    verify_reviewed_digest(digest, reviewed_digest, required=mapped_worker_database)
    assert container["image"] == f"{ACCOUNT}.dkr.ecr.{REGION}.amazonaws.com/vayada-next-api@{digest}", "Pause/resume must retain the deployed image"
    if state == "running" and env.get("PMS_ROOM_CLOSURE_ENABLED") == "true":
        raise ValueError("Disable room closure before resuming the staging worker")
    if state == "running" and env.get("PMS_CHANNEX_STAGING_PUBLISHED_OFFERS_ENABLED") != "true":
        raise ValueError("Enable scoped published offers before resuming the staging worker")
    value = "false" if state == "paused" else "true"
    summary = {"workerState": state, "previousTaskDefinition": service["taskDefinition"], "imageDigest": digest, "routesUnchanged": True,
               "auxiliaryProducersQuiesced": state == "running"}
    unchanged = staging_worker_value(definition) == value and (
        state == "paused" or (
            env.get("PMS_CHANNEX_STAGING_MEALS_ENABLED") == "false"
            and env.get("PMS_CHANNEX_STAGING_NO_SHOW_ENABLED") != "true"
        )
    )
    if plan or unchanged:
        print(json.dumps({**summary, "plan": plan, "unchanged": unchanged}))
        return
    payload = copy.deepcopy({k: v for k, v in definition.items() if k in TASK_FIELDS})
    target = next(c for c in payload["containerDefinitions"] if c["name"] == "vayada-next-api")
    next(e for e in target["environment"] if e["name"] == "PMS_CHANNEX_WORKER_ENABLED")["value"] = value
    if state == "running":
        # Saved-offer provisioning must remain enabled so the dedicated worker
        # can claim it. Quiesce unrelated meal/no-show producers atomically.
        next(e for e in target["environment"] if e["name"] == "PMS_CHANNEX_STAGING_MEALS_ENABLED")["value"] = "false"
        target["environment"] = [
            e for e in target["environment"]
            if e["name"] != "PMS_CHANNEX_STAGING_NO_SHOW_ENABLED"
        ]
    task = aws("ecs", "register-task-definition", **payload)["taskDefinition"]["taskDefinitionArn"]
    try:
        aws("ecs", "update-service", cluster=CLUSTER, service=SERVICE, taskDefinition=task)
        for _ in range(80):
            current = aws("ecs", "describe-services", cluster=CLUSTER, services=[SERVICE])["services"][0]
            deployment = next(d for d in current["deployments"] if d["status"] == "PRIMARY")
            if deployment.get("rolloutState") == "FAILED":
                raise RuntimeError("Worker state rollout failed")
            if len(current["deployments"]) == 1 and deployment["taskDefinition"] == task and deployment.get("rolloutState") == "COMPLETED":
                print(json.dumps({**summary, "taskDefinition": task}))
                return
            time.sleep(10)
        raise RuntimeError("Worker state rollout did not complete")
    except Exception:
        aws("ecs", "update-service", cluster=CLUSTER, service=SERVICE, taskDefinition=service["taskDefinition"])
        raise


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--image-sha", required=True)
    parser.add_argument("--image-digest")
    parser.add_argument("--plan", action="store_true")
    parser.add_argument("--remove", action="store_true")
    parser.add_argument("--activate-guest", action="store_true")
    parser.add_argument("--channex-staging", action="store_true")
    parser.add_argument("--channex-worker-database", action="store_true")
    parser.add_argument("--channex-staging-meals", action="store_true")
    parser.add_argument("--channex-staging-inventory", action="store_true")
    parser.add_argument("--channex-staging-published-offers", action="store_true")
    parser.add_argument("--disable-channex-staging-published-offers", action="store_true")
    parser.add_argument("--room-closure", action="store_true")
    parser.add_argument("--channex-staging-alerts", action="store_true")
    parser.add_argument("--channex-staging-no-show", action="store_true")
    parser.add_argument("--channex-worker-state", choices=("preserve", "paused", "running"), default="preserve")
    parser.add_argument("--channex-staging-booking", action="store_true")
    args = parser.parse_args()
    if args.channex_staging_booking and (
            args.channex_staging or args.channex_worker_database or args.channex_staging_meals
            or args.channex_staging_inventory or args.channex_staging_published_offers
            or args.disable_channex_staging_published_offers or args.room_closure or args.channex_staging_alerts
            or args.channex_staging_no_show or args.channex_worker_state != "preserve"
            or args.activate_guest or args.remove):
        raise ValueError("Claimed staging booking excludes the restrictions canary, guest activation and removal")
    if args.channex_worker_database and (not args.channex_staging or not args.channex_staging_inventory or args.channex_worker_state != "preserve"):
        raise ValueError("Worker database mapping requires scoped staging inventory and preserved pause")
    if args.room_closure and (not args.channex_staging or not args.channex_staging_inventory or args.channex_worker_state != "preserve"):
        raise ValueError("Room closure requires scoped inventory staging with worker state preserve")
    if args.channex_worker_state != "preserve" and not args.channex_staging:
        raise ValueError("Worker state changes require --channex-staging")
    if args.channex_staging_alerts and (not args.channex_staging or args.channex_worker_state != "preserve"):
        raise ValueError("Alert receiver setup requires staging and worker state preserve")
    if args.channex_staging_no_show and not args.channex_staging:
        raise ValueError("Staging no-show requires --channex-staging")
    if args.channex_staging_inventory and not args.channex_staging:
        raise ValueError("Staging inventory requires --channex-staging")
    if args.channex_staging_published_offers and args.disable_channex_staging_published_offers:
        raise ValueError("Published offers enable and disable are mutually exclusive")
    if (args.channex_staging_published_offers or args.disable_channex_staging_published_offers) and (not args.channex_staging or not args.channex_staging_inventory or args.channex_worker_state != "preserve"):
        raise ValueError("Published offers require scoped staging inventory and worker state preserve")
    if args.channex_staging_meals and not args.channex_staging:
        raise ValueError("Staging meals require --channex-staging")
    if args.channex_staging and (args.activate_guest or args.remove):
        raise ValueError("Channex setup cannot activate guests or remove the service")
    if args.activate_guest and args.remove:
        raise ValueError("Activation and removal are mutually exclusive")
    if not re.fullmatch(r"next-[a-f0-9]{40}", args.image_sha):
        raise ValueError("Expected immutable next-<40-character SHA> image tag")
    assert aws("sts", "get-caller-identity")["Account"] == ACCOUNT
    current = aws("ecs", "describe-services", cluster=CLUSTER,
                  services=["vayada-next-api-service"])["services"][0]
    definition = aws("ecs", "describe-task-definition", taskDefinition=current["taskDefinition"])["taskDefinition"]
    source = next(c for c in definition["containerDefinitions"] if c["name"] == "vayada-next-api")
    groups = aws("elbv2", "describe-target-groups")["TargetGroups"]
    group = next((g for g in groups if g["TargetGroupName"] == GROUP), None)
    if group:
        tags = aws("elbv2", "describe-tags", ResourceArns=[group["TargetGroupArn"]])["TagDescriptions"][0]["Tags"]
        assert {"Key": "Task", "Value": "VAY-1480"} in tags
    rules = aws("elbv2", "describe-rules", ListenerArn=LISTENER)["Rules"]
    owned_rules = [r for r in rules if group and any(a.get("TargetGroupArn") == group["TargetGroupArn"] or any(t["TargetGroupArn"] == group["TargetGroupArn"] for t in a.get("ForwardConfig", {}).get("TargetGroups", [])) for a in r["Actions"])]
    paths = [f"/api/hotel-setup/properties/{PROPERTY}", f"/api/booking/hotels/{PROPERTY}", f"/api/booking-web/hotels/{SLUG}", f"/api/booking/properties/{PROPERTY}"]
    conditions = [[
        {"Field": "host-header", "HostHeaderConfig": {"Values": ["next-api.vayada.com"]}},
        {"Field": "path-pattern", "PathPatternConfig": {"Values": [path, path + "/*"]}},
    ] for path in paths]
    conditions.append([conditions[0][0], {"Field": "path-pattern", "PathPatternConfig": {"Values": [f"/api/pms/properties/{PROPERTY}/pricing-source", f"/api/pms/properties/{PROPERTY}/mandatory-charge-confirmation"]}}])
    conditions.append([conditions[0][0], {"Field": "path-pattern", "PathPatternConfig": {"Values": [f"/api/pms/properties/{PROPERTY}/inventory-materialization"]}}])
    conditions.append([conditions[0][0], {"Field": "path-pattern", "PathPatternConfig": {"Values": [PROBE_PATH]}}])
    channex_condition = [conditions[0][0], {"Field": "path-pattern", "PathPatternConfig": {"Values": [f"/api/pms/properties/{PROPERTY}/channex", f"/api/pms/properties/{PROPERTY}/channex/*"]}}]
    closure_path = f"/api/pms/properties/{PROPERTY}/room-types/09bb6503-2e79-4ac4-8124-75fa8619da1d"
    closure_condition = [conditions[0][0], {"Field": "path-pattern", "PathPatternConfig": {"Values": [closure_path, closure_path + "/*"]}}]
    if args.room_closure or any(matching_conditions(rule["Conditions"], closure_condition) for rule in owned_rules):
        conditions.append(closure_condition)
    has_channex = any(matching_conditions(rule["Conditions"], channex_condition) for rule in owned_rules)
    if args.channex_staging or has_channex:
        conditions.append(channex_condition)
    alerts_condition = channex_alert_conditions()
    has_alerts = any(matching_conditions(rule["Conditions"], alerts_condition) for rule in owned_rules)
    if args.channex_staging_alerts or has_alerts:
        conditions.append(alerts_condition)
    no_show_condition = [conditions[0][0], {"Field": "path-pattern", "PathPatternConfig": {"Values": [f"/api/pms/properties/{PROPERTY}/reservations/*/no-show-report"]}}]
    has_no_show = any(matching_conditions(rule["Conditions"], no_show_condition) for rule in owned_rules)
    if args.channex_staging_no_show or has_no_show:
        conditions.append(no_show_condition)
    meal_condition = [conditions[0][0], {"Field": "path-pattern", "PathPatternConfig": {"Values": [f"/api/pms/properties/{PROPERTY}/room-types/*/flexible-rate-plan"]}}]
    has_meals = any(matching_conditions(rule["Conditions"], meal_condition) for rule in owned_rules)
    if args.channex_staging_meals or has_meals:
        conditions.append(meal_condition)
    # Claimed staging booking never inherits the restrictions canary's routes or settings.
    if args.channex_staging_booking and any(c in conditions for c in (closure_condition, channex_condition, alerts_condition, no_show_condition, meal_condition)):
        raise ValueError("Remove the restrictions canary (--remove) before claimed staging booking")
    if has_meals and not args.channex_staging_meals and not args.remove and not args.activate_guest:
        raise ValueError("Existing staging meals require --channex-staging-meals to preserve configuration")
    if any(not any(matching_conditions(rule["Conditions"], expected) for expected in conditions) for rule in owned_rules):
        raise ValueError("Existing API rule has unexpected conditions")
    baseline_rules = [r for r in rules if r not in owned_rules and any(c.get("Field") == "host-header" and "next-api.vayada.com" in c.get("HostHeaderConfig", {}).get("Values", []) for c in r["Conditions"])]
    existing = aws("ecs", "describe-services", cluster=CLUSTER, services=[SERVICE], include=["TAGS"])["services"]
    if existing and existing[0]["status"] != "INACTIVE":
        assert {"key": "Task", "value": "VAY-1480"} in existing[0].get("tags", [])
    else:
        existing = []
    print(json.dumps({"action": "remove" if args.remove else "deploy", "sourceDefinition": current["taskDefinition"],
                      "canaryService": SERVICE, "conditions": conditions, "sharedApiUnchanged": True}))
    if has_channex and not args.channex_staging and not args.remove and not args.activate_guest:
        raise ValueError("Existing Channex staging requires --channex-staging to preserve its configuration")
    staging_definition = None
    if has_channex and args.channex_staging:
        if not existing:
            raise ValueError("Existing staging routes require an existing service")
        described = aws("ecs", "describe-task-definition", taskDefinition=existing[0]["taskDefinition"], include=["TAGS"])
        staging_definition = {**described["taskDefinition"], "tags": described.get("tags", [])}
    mapped_worker_database = args.channex_worker_database
    has_published_offers = False
    if staging_definition:
        container = next(c for c in staging_definition["containerDefinitions"] if c["name"] == "vayada-next-api")
        mapped_worker_database |= any(x["name"] == CHANNEX_WORKER_SECRET_NAME for x in container.get("secrets", []))
        has_closure_config = any(e["name"] == "PMS_ROOM_CLOSURE_ENABLED" and e["value"] == "true" for e in container.get("environment", []))
        if args.channex_staging_alerts and has_closure_config and not args.room_closure:
            raise ValueError("Existing staging room closure requires --room-closure to preserve configuration")
        has_no_show_config = any(e["name"] == "PMS_CHANNEX_STAGING_NO_SHOW_ENABLED" and e["value"] == "true" for e in container.get("environment", []))
        if has_no_show_config and not args.channex_staging_no_show:
            raise ValueError("Existing staging no-show requires --channex-staging-no-show to preserve configuration")
        has_inventory = any(e["name"] == "PMS_CHANNEX_STAGING_INVENTORY_ENABLED" and e["value"] == "true" for e in container.get("environment", []))
        if has_inventory and not args.channex_staging_inventory:
            raise ValueError("Existing staging inventory requires --channex-staging-inventory to preserve configuration")
        has_published_offers = any(e["name"] == "PMS_CHANNEX_STAGING_PUBLISHED_OFFERS_ENABLED" and e["value"] == "true" for e in container.get("environment", []))
    published_offers = args.channex_staging_published_offers or (has_published_offers and not args.disable_channex_staging_published_offers)
    if published_offers and (not args.channex_staging or not args.channex_staging_inventory):
        raise ValueError("Preserving published offers requires scoped staging inventory")
    if mapped_worker_database:
        if args.channex_worker_state != "paused":
            require_paused_closure_service(existing, staging_definition, "Worker database mapping")
        if not args.image_digest and not args.remove:
            raise ValueError("Worker database mapping requires the reviewed image digest")
    if args.room_closure:
        require_paused_closure_service(existing, staging_definition)
    if (published_offers or args.disable_channex_staging_published_offers) and args.channex_worker_state != "paused":
        require_paused_closure_service(existing, staging_definition, "Published offers")
    if args.channex_worker_state != "preserve":
        if not staging_definition:
            raise ValueError("Pause/resume requires an existing configured staging service")
        change_staging_worker(existing, staging_definition, args.image_sha, args.channex_worker_state, args.channex_staging_meals, args.plan, inventory=args.channex_staging_inventory, no_show=args.channex_staging_no_show, reviewed_digest=args.image_digest, mapped_worker_database=mapped_worker_database)
        return
    if args.plan:
        return
    if args.remove:
        for rule in owned_rules:
            aws("elbv2", "delete-rule", RuleArn=rule["RuleArn"])
        if existing:
            aws("ecs", "update-service", cluster=CLUSTER, service=SERVICE, desiredCount=0)
            aws("ecs", "delete-service", cluster=CLUSTER, service=SERVICE, force=True)
        # Keep the empty target group and task revisions for diagnosis/reuse; no database rollback.
        return
    assert baseline_rules
    before = min(int(r["Priority"]) for r in baseline_rules)
    assert all(int(r["Priority"]) < before for r in owned_rules)
    assert any(e.get("name") == "PUBLIC_HOTEL_PROFILE_SOURCE" and e.get("value") in {"target", "active_publication"}
               for e in source["environment"])
    digest = aws("ecr", "describe-images", repositoryName="vayada-next-api",
                 imageIds=[{"imageTag": args.image_sha}])["imageDetails"][0]["imageDigest"]
    assert re.fullmatch(r"sha256:[a-f0-9]{64}", digest)
    verify_reviewed_digest(digest, args.image_digest, required=mapped_worker_database)
    if args.channex_staging_inventory or args.channex_staging_no_show or published_offers:
        verify_inventory_image(digest, closure=args.room_closure, no_show=args.channex_staging_no_show, published_offers=published_offers, worker_database=mapped_worker_database)
    if args.channex_staging_booking:
        verify_claimed_booking_image(digest)
    if args.activate_guest:
        activate_guest(existing, group, owned_rules, conditions, digest)
        return
    # Inspect metadata only. ECS injects the existing server credential; CI never retrieves its value.
    parameters = aws("ssm", "describe-parameters", ParameterFilters=[{"Key": "Name", "Option": "Equals", "Values": [SECRET.split(":parameter")[1]]}])["Parameters"]
    assert len(parameters) == 1 and parameters[0]["Type"] == "SecureString"
    # Every canary drops the production callback credential and review intake.
    # The alert receiver below explicitly installs its separate staging token.
    webhook_settings = {"CHANNEX_WEBHOOK_SECRET", "CHANNEX_REVIEW_WEBHOOK_INTAKE_MODE"}
    source["environment"] = [e for e in source["environment"] if e["name"] not in webhook_settings]
    source["environment"].append({"name": "CHANNEX_REVIEW_WEBHOOK_INTAKE_MODE", "value": "observe_only"})
    source["secrets"] = [e for e in source.get("secrets", []) if e["name"] not in webhook_settings]
    if args.channex_staging_booking:
        parameters = aws("ssm", "describe-parameters", ParameterFilters=[{"Key": "Name", "Option": "Equals", "Values": [CHANNEX_SECRET.split(":parameter")[1]]}])["Parameters"]
        assert len(parameters) == 1 and parameters[0]["Type"] == "SecureString"
        configure_channex_claimed_booking(source)
    else:
        drop_claimed_scope(source)
    if args.channex_staging:
        parameters = aws("ssm", "describe-parameters", ParameterFilters=[{"Key": "Name", "Option": "Equals", "Values": [CHANNEX_SECRET.split(":parameter")[1]]}])["Parameters"]
        assert len(parameters) == 1 and parameters[0]["Type"] == "SecureString"
        configure_channex_staging(source, meals=args.channex_staging_meals, inventory=args.channex_staging_inventory, no_show=args.channex_staging_no_show, published_offers=published_offers,
                                  worker_enabled=staging_worker_value(staging_definition) if staging_definition else "true", closure=args.room_closure)
    if mapped_worker_database:
        parameters = aws("ssm", "describe-parameters", ParameterFilters=[{"Key":"Name", "Option":"Equals", "Values":[CHANNEX_WORKER_SECRET_PARAMETER]}])["Parameters"]
        assert len(parameters) == 1 and parameters[0]["Type"] == "SecureString"
        map_channex_worker_database(source)
    if args.channex_staging_alerts or has_alerts:
        parameters = aws("ssm", "describe-parameters", ParameterFilters=[{"Key": "Name", "Option": "Equals", "Values": [CHANNEX_WEBHOOK_SECRET.split(":parameter")[1]]}])["Parameters"]
        assert len(parameters) == 1 and parameters[0]["Type"] == "SecureString"
        configure_channex_alerts(source)
    source["image"] = f"{ACCOUNT}.dkr.ecr.{REGION}.amazonaws.com/vayada-next-api@{digest}"
    disable_finance_export(source)
    disable_offer_ari_delivery(source)
    disable_availability_batch(source)
    disable_channex_messages(source)
    disable_claims_ownership(source)
    disable_self_serve(source)
    source["environment"] = [e for e in source["environment"] if e["name"] not in {"PUBLIC_HOTEL_PROFILE_SOURCE", "GOOGLE_NEARBY_ENABLED", "API_BACKGROUND_WORKERS_ENABLED"}]
    source["environment"] += [{"name": "PUBLIC_HOTEL_PROFILE_SOURCE", "value": "active_publication"}, {"name": "GOOGLE_NEARBY_ENABLED", "value": "true"}, {"name": "API_BACKGROUND_WORKERS_ENABLED", "value": "false"}]
    source["secrets"] = [e for e in source["secrets"] if e["name"] != "GOOGLE_PLACES_SERVER_API_KEY"]
    source["secrets"].append({"name": "GOOGLE_PLACES_SERVER_API_KEY", "valueFrom": SECRET})
    payload = {k: v for k, v in definition.items() if k in TASK_FIELDS}
    payload.update(family=FAMILY, tags=TAGS)
    task = aws("ecs", "register-task-definition", **payload)["taskDefinition"]["taskDefinitionArn"]
    if not group:
        source_group = next(g for g in groups if g["TargetGroupArn"] == current["loadBalancers"][0]["targetGroupArn"])
        group = aws("elbv2", "create-target-group", Name=GROUP,
                    **target_group_config(source_group), Tags=[{"Key": "Task", "Value": "VAY-1480"}])["TargetGroups"][0]
    baseline_group = current["loadBalancers"][0]["targetGroupArn"]
    previous_actions = {r["RuleArn"]: r["Actions"] for r in owned_rules}
    created_rules = []
    service_created = False
    previous_task = existing[0]["taskDefinition"] if existing else None
    try:
        # Zero canary weight associates the group with ALB while every request stays on the baseline.
        used = {int(r["Priority"]) for r in rules if r["Priority"].isdigit()}
        free = [p for p in range(1, before) if p not in used]
        for condition in conditions:
            desired_paths = condition[1]["PathPatternConfig"]["Values"]
            if any(any(c.get("PathPatternConfig", {}).get("Values") == desired_paths for c in r["Conditions"]) for r in owned_rules):
                continue
            assert free
            rule = aws("elbv2", "create-rule", ListenerArn=LISTENER, Priority=free.pop(0),
                Conditions=condition, Actions=[{"Type": "forward", "ForwardConfig": {"TargetGroups": [
                    {"TargetGroupArn": baseline_group, "Weight": 1},
                    {"TargetGroupArn": group["TargetGroupArn"], "Weight": 0},
                ]}}])["Rules"][0]
            created_rules.append(rule)
            owned_rules.append(rule)
        assert len(owned_rules) == len(conditions)
        if existing:
            aws("ecs", "update-service", cluster=CLUSTER, service=SERVICE, taskDefinition=task, desiredCount=1)
        else:
            aws("ecs", "create-service", cluster=CLUSTER, serviceName=SERVICE, taskDefinition=task,
                desiredCount=1, launchType="FARGATE", networkConfiguration=current["networkConfiguration"],
                loadBalancers=[{"targetGroupArn": group["TargetGroupArn"], "containerName": "vayada-next-api", "containerPort": 8003}],
                deploymentConfiguration={"deploymentCircuitBreaker": {"enable": True, "rollback": True}}, tags=TAGS)
            service_created = True
        for _ in range(80):
            service = aws("ecs", "describe-services", cluster=CLUSTER, services=[SERVICE])["services"][0]
            deployment = next(d for d in service["deployments"] if d["status"] == "PRIMARY")
            if deployment.get("rolloutState") == "FAILED":
                raise RuntimeError("Canary rollout failed")
            health = aws("elbv2", "describe-target-health", TargetGroupArn=group["TargetGroupArn"])["TargetHealthDescriptions"]
            if deployment["taskDefinition"] == task and deployment.get("rolloutState") == "COMPLETED" and any(t["TargetHealth"]["State"] == "healthy" for t in health):
                break
            time.sleep(10)
        else:
            raise RuntimeError("Canary did not become healthy")
        if mapped_worker_database:
            verify_channex_worker_tasks(task, digest)
        for rule in owned_rules:
            if matching_conditions(rule["Conditions"], conditions[2]):
                continue
            aws("elbv2", "modify-rule", RuleArn=rule["RuleArn"], Actions=[{"Type": "forward", "TargetGroupArn": group["TargetGroupArn"]}])
    except Exception:
        for arn, actions in previous_actions.items():
            aws("elbv2", "modify-rule", RuleArn=arn, Actions=actions)
        for rule in created_rules:
            aws("elbv2", "delete-rule", RuleArn=rule["RuleArn"])
        if previous_task:
            aws("ecs", "update-service", cluster=CLUSTER, service=SERVICE, taskDefinition=previous_task)
        elif service_created:
            aws("ecs", "update-service", cluster=CLUSTER, service=SERVICE, desiredCount=0)
            aws("ecs", "delete-service", cluster=CLUSTER, service=SERVICE, force=True)
        raise
    print(json.dumps({"taskDefinition": task, "imageDigest": digest, "rules": [r["RuleArn"] for r in owned_rules], "ownerPathsActivated": True, "existingGuestRoutingPreserved": bool(previous_actions)}))


if __name__ == "__main__":
    main()
