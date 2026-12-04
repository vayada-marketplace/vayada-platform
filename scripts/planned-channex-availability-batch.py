#!/usr/bin/env python3
"""VAY-2565: does the plan list hotels for batched Channex availability on next-api
(PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS)? tf-apply then reruns --preflight-channex-batch-worker
on the running image before the apply, so a missing batch grant or an image off the batch worker
list fails before the rollout instead of crash-looping the new task. Malformed/unknown plans must
fail closed."""
import json
import re
import sys

BATCH_IDS = "PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS"
UUID = r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"


def availability_batch(plan):
    resources = [r for r in plan["planned_values"]["root_module"]["resources"]
                 if r["address"] == 'aws_ecs_task_definition.services["next-target-backend"]']
    if len(resources) != 1:
        raise ValueError("expected one planned next-api definition")
    containers = [c for c in json.loads(resources[0]["values"]["container_definitions"])
                  if c["name"] == "vayada-next-api"]
    if len(containers) != 1:
        raise ValueError("expected one planned next-api container")
    values = [e["value"] for e in containers[0].get("environment", []) if e["name"] == BATCH_IDS]
    if len(values) > 1 or any(not re.fullmatch(rf"(?:{UUID}(?:,{UUID})*)?", value) for value in values):
        raise ValueError("unexpected batched availability list")
    return any(values)


if __name__ == "__main__":
    try:
        with open(sys.argv[1]) as source:
            print(str(availability_batch(json.load(source))).lower())
    except (KeyError, TypeError, ValueError, IndexError):
        sys.exit("Channex batch plan check failed: the plan is unreadable")
