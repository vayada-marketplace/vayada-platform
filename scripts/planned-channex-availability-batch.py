#!/usr/bin/env python3
"""VAY-2565: does the plan list hotels for batched Channex availability on next-api
(PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS)? tf-apply then reruns --preflight-channex-batch-worker
on the running image before the apply, so a missing batch grant or an image off the batch worker
list fails before the rollout instead of crash-looping the new task. Malformed/unknown plans must
fail closed.

With --held SERVING_TASK_DEFINITION (tf-apply passes it while next-api is held), the planned list must
equal the serving task's: a held API keeps serving its task definition and a resume copies it, so a
listing or its undo applied during a hold would never reach next-api while Terraform records it as
done. It fails before the apply instead: resume next-api first, then apply."""
import json
import re
import sys

BATCH_IDS = "PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS"
UUID = r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"


def listed(container):
    """The container's batch list ("" when it lists no hotel); malformed or repeated values fail."""
    values = [e["value"] for e in container.get("environment", []) if e["name"] == BATCH_IDS]
    if (len(values) > 1 or any(not re.fullmatch(rf"(?:{UUID}(?:,{UUID})*)?", value) for value in values)
            or any(s["name"] == BATCH_IDS for s in container.get("secrets", []))):
        raise ValueError("unexpected batched availability list")
    return values[0] if values else ""


def next_api(containers):
    matches = [c for c in containers if c["name"] == "vayada-next-api"]
    if len(matches) != 1:
        raise ValueError("expected one next-api container")
    return matches[0]


def planned_list(plan):
    resources = [r for r in plan["planned_values"]["root_module"]["resources"]
                 if r["address"] == 'aws_ecs_task_definition.services["next-target-backend"]']
    if len(resources) != 1:
        raise ValueError("expected one planned next-api definition")
    return listed(next_api(json.loads(resources[0]["values"]["container_definitions"])))


def availability_batch(plan):
    return planned_list(plan) != ""


if __name__ == "__main__":
    try:
        with open(sys.argv[1]) as source:
            plan = json.load(source)
        if len(sys.argv) == 2:
            print(str(availability_batch(plan)).lower())
        elif len(sys.argv) == 4 and sys.argv[2] == "--held":
            with open(sys.argv[3]) as source:
                serving = json.load(source)
            serving = serving.get("taskDefinition", serving)
            if planned_list(plan) != listed(next_api(serving["containerDefinitions"])):
                sys.exit("Channex batch plan check failed: next-api is held, so a changed batched availability list "
                         "would not reach it; resume next-api first, then apply")
            print("Channex batch plan check passed: the held next-api keeps its batched availability list")
        else:
            raise IndexError("usage: <plan.json> [--held <serving-task-definition.json>]")
    except (KeyError, TypeError, ValueError, IndexError, AttributeError):
        sys.exit("Channex batch plan check failed: the plan or the serving task definition is unreadable")
