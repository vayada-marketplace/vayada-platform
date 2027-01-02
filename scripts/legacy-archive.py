#!/usr/bin/env python3
"""VAY-1363: archive the old booking system's databases and photos, and prove a restore.

  legacy-archive.py backup <name>        dump the three old databases into databases/<name>/archive.tar
  legacy-archive.py restore-test <name>  restore that archive into a throwaway server and compare row counts
  legacy-archive.py photos               copy the old photos and compare every object

Run it from the operator's machine with the `vayada` AWS profile (docs/legacy-archive.md). Production
databases are only read. Each database step is one disposable ECS task without a task role: it gets one
presigned URL for one object, valid for an hour, and nothing else in the bucket.
"""
import datetime
import hashlib
import hmac
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path
from urllib.parse import quote

ACCOUNT = "269416271598"
REGION = "eu-west-1"
BUCKET = f"vayada-legacy-archive-{ACCOUNT}"
TASK_CLUSTER = "vayada-target-database-runtime-preflight"
# The mirror of postgres:17 (docs/ci-image-mirror.md); production runs PostgreSQL 17.
POSTGRES_IMAGE = "ghcr.io/vayada-marketplace/ci-postgres:17@sha256:00bac32e99d4924150fa2a55aa5ae7ef0cea493b04f9484af55219ca20152a57"
CA_SHA256 = "f5c5f92ae025987c76dc49bdb1ace8556fdf332b4788d719a923bc274779d869"
LOG_GROUP = "/ecs/vayada-pms-backend"
DATABASE_SECRETS = {"PMS_URL": "db-pms-url", "BOOKING_URL": "db-booking-url", "AUTH_URL": "db-auth-url"}
# The folders the old databases' photo links point to. Creator photos and the new system's files stay out.
PHOTO_SOURCE = "vayada-uploads-prod"
PHOTO_PREFIXES = ("rooms/", "listings/")
ROOT = Path(__file__).resolve().parent.parent

# Runs in the pms-backend image (it has Python); the postgres image has no HTTPS client.
TRANSFER = """
import os, sys, urllib.request
path, url = '/work/archive.tar', os.environ['ARCHIVE_URL']
try:
    if sys.argv[1] == 'upload':
        with open(path, 'rb') as body:
            headers = {'Content-Length': str(os.path.getsize(path)), 'Content-Type': 'application/x-tar'}
            urllib.request.urlopen(urllib.request.Request(url, data=body, method='PUT', headers=headers), timeout=900).close()
    else:
        with urllib.request.urlopen(url, timeout=900) as response, open(path, 'wb') as out:
            while chunk := response.read(1 << 20):
                out.write(chunk)
except Exception as error:  # never the URL: it is a credential
    sys.exit(f'TRANSFER_FAILED: {type(error).__name__} {getattr(error, "code", "")}')
print('TRANSFER_COMPLETE', sys.argv[1], os.path.getsize(path))
"""


def presign(method, host, key, access_key, secret_key, expires, now, region=REGION, token=None):
    """AWS Signature Version 4 in the query string (the AWS CLI can presign GET only)."""
    stamp, day = now.strftime("%Y%m%dT%H%M%SZ"), now.strftime("%Y%m%d")
    scope = f"{day}/{region}/s3/aws4_request"
    query = {
        "X-Amz-Algorithm": "AWS4-HMAC-SHA256",
        "X-Amz-Credential": f"{access_key}/{scope}",
        "X-Amz-Date": stamp,
        "X-Amz-Expires": str(expires),
        "X-Amz-SignedHeaders": "host",
    }
    if token:
        query["X-Amz-Security-Token"] = token
    encoded = "&".join(f"{quote(k, safe='')}={quote(v, safe='')}" for k, v in sorted(query.items()))
    path = "/" + quote(key, safe="/")
    request = "\n".join([method, path, encoded, f"host:{host}", "", "host", "UNSIGNED-PAYLOAD"])
    to_sign = "\n".join(["AWS4-HMAC-SHA256", stamp, scope, hashlib.sha256(request.encode()).hexdigest()])
    signing_key = f"AWS4{secret_key}".encode()
    for part in (day, region, "s3", "aws4_request"):
        signing_key = hmac.new(signing_key, part.encode(), hashlib.sha256).digest()
    signature = hmac.new(signing_key, to_sign.encode(), hashlib.sha256).hexdigest()
    return f"https://{host}{path}?{encoded}&X-Amz-Signature={signature}"


def task_definition(step, transfer_image, database_script, ca):
    """One disposable task: a postgres container and a transfer container that share /work."""
    def container(name, image, entry, command, essential, after=None, **extra):
        return {
            "name": name, "image": image, "essential": essential, "user": "0", "entryPoint": entry, "command": command,
            "mountPoints": [{"sourceVolume": "work", "containerPath": "/work"}],
            "logConfiguration": {"logDriver": "awslogs", "options": {
                "awslogs-group": LOG_GROUP, "awslogs-region": REGION, "awslogs-stream-prefix": f"legacy-archive-{step}"}},
            **({"dependsOn": [{"containerName": after, "condition": "SUCCESS"}]} if after else {}), **extra,
        }

    def postgres(mode, essential, after=None, **extra):
        # PostgreSQL's own tools refuse to run as root.
        return container("postgres", POSTGRES_IMAGE, ["bash", "-c"],
                         ['chown postgres /work && exec gosu postgres bash -c "$DATABASE_SCRIPT" legacy-archive ' + mode],
                         essential, after, **extra)

    if step == "backup":
        containers = [
            postgres("dump", False,
                     environment=[{"name": "DATABASE_SCRIPT", "value": database_script}, {"name": "RDS_CA", "value": ca}],
                     secrets=[{"name": name, "valueFrom": f"arn:aws:ssm:{REGION}:{ACCOUNT}:parameter/vayada/prod/{parameter}"}
                              for name, parameter in DATABASE_SECRETS.items()]),
            container("transfer", transfer_image, ["python", "-I", "-c"], [TRANSFER, "upload"], True, "postgres"),
        ]
    else:
        containers = [
            container("transfer", transfer_image, ["python", "-I", "-c"], [TRANSFER, "download"], False),
            postgres("restore", True, "transfer", environment=[{"name": "DATABASE_SCRIPT", "value": database_script}]),
        ]
    return {
        "family": f"vayada-legacy-archive-{step}", "networkMode": "awsvpc", "requiresCompatibilities": ["FARGATE"],
        "cpu": "1024", "memory": "2048", "executionRoleArn": f"arn:aws:iam::{ACCOUNT}:role/ecsTaskExecutionRole",
        "volumes": [{"name": "work"}], "containerDefinitions": containers,
    }


def aws(*arguments, check=True):
    environment = {k: v for k, v in os.environ.items() if not k.startswith("AWS_")}
    result = subprocess.run(["aws", "--profile", "vayada", "--region", REGION, "--output", "json", *arguments],
                            env=environment, capture_output=True, text=True)
    if check and result.returncode:
        # Only the command's name and AWS's own message: the arguments can hold a presigned URL.
        sys.exit(f"aws {' '.join(arguments[:2])} failed: {result.stderr.strip()[-400:]}")
    return json.loads(result.stdout) if result.returncode == 0 and result.stdout.strip() else None


def objects(bucket, prefix):
    listing = aws("s3api", "list-objects-v2", "--bucket", bucket, "--prefix", prefix,
                  "--query", "Contents[].[Key,Size,ETag]") or []
    return {key[len(prefix):]: (size, etag) for key, size, etag in listing}


def run_task(step, name):
    key = f"databases/{name}/archive.tar"
    exists = bool(objects(BUCKET, key))
    if exists == (step == "backup"):
        sys.exit(f"{key} {'already exists; pick a new name' if exists else 'does not exist'}.")
    ca = (ROOT / "rehearsal/rds-ca-rsa2048-g1.pem").read_text()
    if hashlib.sha256(ca.encode()).hexdigest() != CA_SHA256:
        sys.exit("The pinned RDS CA bundle changed.")
    # Read from the service, not from a running task: the final backup runs after the service is at 0.
    service = aws("ecs", "describe-services", "--cluster", "vayada-backend-cluster",
                  "--services", "vayada-pms-backend-service")["services"][0]
    image = aws("ecs", "describe-task-definition", "--task-definition", service["taskDefinition"],
                "--query", "taskDefinition.containerDefinitions[0].image")
    if not image.startswith(f"{ACCOUNT}.dkr.ecr.{REGION}.amazonaws.com/vayada-pms-backend"):
        sys.exit("Unexpected pms-backend image.")
    credentials = aws("configure", "export-credentials")
    url = presign("PUT" if step == "backup" else "GET", f"{BUCKET}.s3.{REGION}.amazonaws.com", key,
                  credentials["AccessKeyId"], credentials["SecretAccessKey"], 3600,
                  datetime.datetime.now(datetime.timezone.utc), token=credentials.get("SessionToken"))
    script = (ROOT / "scripts/legacy-archive-database.sh").read_text()
    registered = aws("ecs", "register-task-definition", "--cli-input-json",
                     json.dumps(task_definition(step, image, script, ca)))["taskDefinition"]["taskDefinitionArn"]
    try:
        started = aws("ecs", "run-task", "--cluster", TASK_CLUSTER, "--task-definition", registered,
                      "--launch-type", "FARGATE", "--started-by", "vay1363-legacy-archive",
                      "--network-configuration", json.dumps(service["networkConfiguration"]),
                      "--overrides", json.dumps({"containerOverrides": [
                          {"name": "transfer", "environment": [{"name": "ARCHIVE_URL", "value": url}]}]}))
        if not started["tasks"]:
            sys.exit(f"ECS did not start the task: {started['failures']}")
    finally:
        # Deregistering never affects a task that already started.
        aws("ecs", "deregister-task-definition", "--task-definition", registered, check=False)
        aws("ecs", "delete-task-definitions", "--task-definitions", registered, check=False)
    arn = started["tasks"][0]["taskArn"]
    print(f"Started {arn}", flush=True)
    deadline = time.monotonic() + 3600
    while True:
        described = aws("ecs", "describe-tasks", "--cluster", TASK_CLUSTER, "--tasks", arn, check=False)
        task = described["tasks"][0] if described and described["tasks"] else {}
        if task.get("lastStatus") == "STOPPED":
            break
        if time.monotonic() > deadline:
            sys.exit(f"The task still runs after an hour: {arn}")
        time.sleep(10)
    for container in ("postgres", "transfer"):
        events = aws("logs", "get-log-events", "--log-group-name", LOG_GROUP, "--start-from-head", "--log-stream-name",
                     f"legacy-archive-{step}/{container}/{arn.rsplit('/', 1)[1]}", check=False) or {"events": []}
        for event in events["events"]:
            print(f"[{container}] {event['message']}")
    codes = {c["name"]: c.get("exitCode") for c in task["containers"]}
    if codes != {"postgres": 0, "transfer": 0}:
        sys.exit(f"{step} FAILED: {codes} {task.get('stoppedReason', '')}")
    if step == "backup":
        print(f"Saved s3://{BUCKET}/{key}: {objects(BUCKET, key)}")
    print(f"{step} {name}: OK")


def photos():
    failed = False
    for prefix in PHOTO_PREFIXES:
        target = f"photos/{PHOTO_SOURCE}/{prefix}"
        # A copy inside S3; nothing is downloaded and the source is only read.
        environment = {k: v for k, v in os.environ.items() if not k.startswith("AWS_")}
        subprocess.run(["aws", "--profile", "vayada", "--region", REGION, "s3", "sync", "--only-show-errors",
                        f"s3://{PHOTO_SOURCE}/{prefix}", f"s3://{BUCKET}/{target}"], env=environment, check=True)
        source, copy = objects(PHOTO_SOURCE, prefix), objects(BUCKET, target)
        missing = [key for key, value in source.items() if copy.get(key) != value]
        failed |= bool(missing) or not source
        print(f"{prefix}: {len(source)} photos, {sum(s for s, _ in source.values())} bytes, {len(missing)} missing or different")
    sys.exit("photos FAILED" if failed else 0)


def main(arguments):
    if arguments == ["photos"]:
        check_account()
        photos()
    elif len(arguments) == 2 and arguments[0] in ("backup", "restore-test") and re.fullmatch(r"[0-9a-z][0-9a-z-]{0,39}", arguments[1]):
        check_account()
        run_task(*arguments)
    else:
        sys.exit(__doc__)


def check_account():
    if aws("sts", "get-caller-identity")["Account"] != ACCOUNT:
        sys.exit(f"The vayada profile must resolve to account {ACCOUNT}.")


if __name__ == "__main__":
    main(sys.argv[1:])
