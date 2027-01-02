#!/usr/bin/env bash
# VAY-1362: run one allow-listed legacy migration CLI as a one-off production ECS task,
# from the operator's machine with the vayada AWS profile, and only after Flamur's
# explicit go for that exact step and input file. See docs/legacy-migration-oneoff.md.
set -euo pipefail

usage() {
  echo "Usage: legacy-migration-oneoff.sh <command> <run-file.json> <run-file-sha256> <confirmation>" >&2
  echo "       legacy-migration-oneoff.sh watch <task-arn>" >&2
  echo "       legacy-migration-oneoff.sh readonly-counts-plan <counts.sql|none> <target-check.sql|none>" >&2
  echo "       legacy-migration-oneoff.sh readonly-counts <counts.sql|none> <target-check.sql|none> READONLY_COUNTS:<plan sha256>" >&2
  echo "       legacy-migration-oneoff.sh channex-handover-plan <handover-request.json>" >&2
  echo "       legacy-migration-oneoff.sh channex-handover <handover-request.json> CHANNEX_HANDOVER:<action>:<property>:<plan sha256>" >&2
  echo "       (actions: activate, attach, revoke, open-sales, close-sales)" >&2
  echo "       legacy-migration-oneoff.sh workos-user-resync-plan <approval-ref>" >&2
  echo "       legacy-migration-oneoff.sh workos-user-resync <approval-ref> WORKOS_USER_RESYNC:<plan sha256>" >&2
  echo "       legacy-migration-oneoff.sh channex-message-backfill-plan <approval-ref> <departing-from YYYY-MM-DD> <property-id[,property-id...]>" >&2
  echo "       legacy-migration-oneoff.sh channex-message-backfill <approval-ref> <departing-from> <property-ids> CHANNEX_MESSAGE_BACKFILL:<plan sha256>" >&2
  exit 2
}
[[ "$#" -ge 2 ]] || usage
command="$1"
evidence="${EVIDENCE_DIR:-}"
[[ -n "$evidence" && -d "$evidence" && "$(stat -c %a "$evidence" 2>/dev/null || stat -f %Lp "$evidence")" == 700 ]] || {
  echo "Set EVIDENCE_DIR to the run's 0700 evidence folder." >&2; exit 2;
}
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
account="269416271598"
region="eu-west-1"
cluster="vayada-target-database-runtime-preflight"
ca_sha256="f5c5f92ae025987c76dc49bdb1ace8556fdf332b4788d719a923bc274779d869"
umask 077

aws_() { aws --profile vayada --region "$region" "$@"; }

# Every disposable definition registered by this run is deregistered and deleted on exit.
# Deregistering never affects a running task.
registered_definitions=""
cleanup_definitions() {
  local arn
  for arn in $registered_definitions; do
    aws --profile vayada --region "$region" ecs deregister-task-definition --task-definition "$arn" >/dev/null 2>&1 || true
    aws --profile vayada --region "$region" ecs delete-task-definitions --task-definitions "$arn" >/dev/null 2>&1 || true
  done
}
trap cleanup_definitions EXIT

require_profile() {
  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE AWS_DEFAULT_PROFILE AWS_CONFIG_FILE AWS_SHARED_CREDENTIALS_FILE AWS_CA_BUNDLE
  local variable
  for variable in $(env | sed -n 's/^\(AWS_ENDPOINT_URL[A-Z0-9_]*\)=.*/\1/p'); do unset "$variable"; done
  [[ "$(aws_ sts get-caller-identity --query Account --output text)" == "$account" ]] || {
    echo "The vayada profile must resolve to account ${account}." >&2; exit 1;
  }
}

# Follows a started task from its record in the evidence folder: waits, saves the log
# and exits with the task's exit code. Survives transient AWS errors; never stops a task.
follow_task() {
  local record="$1" task_arn log_group log_stream log_file state="" token="" page next stopped exit_code
  task_arn="$(jq -r .taskArn "$record")" log_group="$(jq -r .logGroup "$record")"
  log_stream="$(jq -r .logStream "$record")" log_file="$(jq -r .logFile "$record")"
  local deadline=$((SECONDS + 14400))
  while (( SECONDS < deadline )); do
    state="$(aws_ ecs describe-tasks --cluster "$cluster" --tasks "$task_arn" --query 'tasks[0].lastStatus' --output text)" || {
      echo "AWS did not answer; retrying." >&2; sleep 15; continue;
    }
    [[ "$state" == STOPPED ]] && break
    sleep 15
  done
  [[ "$state" == STOPPED ]] || {
    echo "Task still running: ${task_arn}. Do not rerun the step; re-attach with: watch ${task_arn}" >&2; exit 1;
  }
  : > "$log_file"
  while :; do
    page="$(aws_ logs get-log-events --log-group-name "$log_group" --log-stream-name "$log_stream" \
      --start-from-head ${token:+--next-token "$token"} --output json)" || { echo "Task logs are unavailable." >&2; break; }
    jq -r '.events[].message' <<<"$page" | tee -a "$log_file"
    next="$(jq -r '.nextForwardToken' <<<"$page")"
    [[ -n "$next" && "$next" != "$token" ]] || break
    token="$next"
  done
  echo "Saved the task log to ${log_file}"
  stopped="$(aws_ ecs describe-tasks --cluster "$cluster" --tasks "$task_arn" --query 'tasks[0]' --output json)" || {
    echo "AWS did not answer; re-attach with: watch ${task_arn}" >&2; exit 1;
  }
  exit_code="$(jq -r '.containers[0].exitCode // empty' <<<"$stopped")"
  [[ "$exit_code" =~ ^[0-9]+$ ]] || { echo "Task stopped without an exit code: $(jq -r '.stoppedReason // "unknown"' <<<"$stopped")" >&2; exit 1; }
  echo "Task exit code: ${exit_code}"
  task_exit_code="$exit_code"
}

# Registers one disposable definition, runs it once, records the task in the evidence
# folder and follows it. Never call it in an || or && list.
run_oneoff() {
  local definition="$1" network="$2" log_file="$3" registered started task_arn record
  [[ "$(printf '%s' "$definition" | wc -c | tr -d ' ')" -le 60000 ]] || { echo "The one-off task definition exceeds 60 KB." >&2; exit 2; }
  registered="$(aws_ ecs register-task-definition --cli-input-json "$definition" --query taskDefinition.taskDefinitionArn --output text)"
  registered_definitions="${registered_definitions} ${registered}"
  started="$(aws_ ecs run-task --cluster "$cluster" --task-definition "$registered" --launch-type FARGATE \
    --network-configuration "$network" --started-by vay1362-oneoff --output json)"
  task_arn="$(jq -r '.tasks[0].taskArn // empty' <<<"$started")"
  [[ "$task_arn" =~ ^arn:aws:ecs:${region}:${account}:task/${cluster}/[0-9a-f]{32}$ ]] || {
    echo "ECS did not start the task: $(jq -c '.failures' <<<"$started")" >&2; exit 1;
  }
  record="${evidence}/task-${task_arn##*/}.json"
  jq -n --arg task "$task_arn" --arg file "$log_file" --argjson definition "$definition" '
    $definition.containerDefinitions[0] as $c
    | {taskArn: $task, logFile: $file, logGroup: $c.logConfiguration.options["awslogs-group"],
       logStream: "\($c.logConfiguration.options["awslogs-stream-prefix"])/\($c.name)/\($task | split("/") | last)"}' > "$record"
  echo "Started ${task_arn} (record: ${record})"
  follow_task "$record"
}

if [[ "$command" == watch ]]; then
  [[ "$#" -eq 2 && "$2" =~ ^arn:aws:ecs:${region}:${account}:task/${cluster}/([0-9a-f]{32})$ ]] || usage
  [[ -f "${evidence}/task-${BASH_REMATCH[1]}.json" ]] || { echo "No task record in the evidence folder." >&2; exit 2; }
  require_profile
  follow_task "${evidence}/task-${BASH_REMATCH[1]}.json"
  exit "$task_exit_code"
fi

# Read-only counts: plan first, then run with the plan's SHA-256. One disposable task per
# database (legacy PMS, legacy Booking, production target), each holding only that database's
# secret, on the running pms-backend image digest with the pinned RDS CA. Not during deploys:
# pms-api and next-api run migrations when they start. See docs/legacy-migration-oneoff.md.
settled() {
  aws_ ecs describe-services --cluster vayada-backend-cluster --services "$1" --query 'services[0]' --output json |
    jq -e '.desiredCount == 1 and .runningCount == 1 and (.deployments | length) == 1 and .deployments[0].rolloutState == "COMPLETED"' >/dev/null || {
    echo "$1 must run exactly one task in one completed deployment; do not run during deploys." >&2; exit 1;
  }
}
# Prints "<task-arn> <digest>" of the single running pms-backend task. Once the old system is switched
# off (VAY-1363) no task runs: then the image its service would start, and the task definition's ARN.
pms_image() {
  local tasks digest service definition
  service="$(aws_ ecs describe-services --cluster vayada-backend-cluster --services vayada-pms-backend-service --query 'services[0]' --output json)"
  if jq -e '.desiredCount == 0 and .runningCount == 0' <<<"$service" >/dev/null; then
    definition="$(jq -r .taskDefinition <<<"$service")"
    digest="$(aws_ ecs describe-task-definition --task-definition "$definition" \
      --query "taskDefinition.containerDefinitions[?name=='vayada-pms-backend'].image | [0]" --output text)"
    [[ "$digest" =~ ^${account}\.dkr\.ecr\.${region}\.amazonaws\.com/vayada-pms-backend@(sha256:[0-9a-f]{64})$ ]] || {
      echo "The switched-off pms-backend does not name its image by digest." >&2; exit 1;
    }
    echo "${definition} ${BASH_REMATCH[1]}"
    return
  fi
  settled vayada-pms-backend-service
  tasks="$(aws_ ecs list-tasks --cluster vayada-backend-cluster --service-name vayada-pms-backend-service --desired-status RUNNING --output json)"
  [[ "$(jq '.taskArns | length' <<<"$tasks")" == 1 ]] || { echo "pms-backend must run exactly one task." >&2; exit 1; }
  digest="$(aws_ ecs describe-tasks --cluster vayada-backend-cluster --tasks "$(jq -r '.taskArns[0]' <<<"$tasks")" \
    --query "tasks[0].containers[?name=='vayada-pms-backend'].imageDigest | [0]" --output text)"
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "Could not resolve the running pms-backend image digest." >&2; exit 1; }
  echo "$(jq -r '.taskArns[0]' <<<"$tasks") ${digest}"
}
# One definition for one database kind: only that kind's secret and input.
counts_definition() {
  local counts_file="$2" target_file="$3"
  if [[ "$counts_file" == none ]]; then counts_file=/dev/null; fi
  if [[ "$target_file" == none ]]; then target_file=/dev/null; fi
  jq -cnS --arg kind "$1" --rawfile counts "$counts_file" --rawfile target "$target_file" --arg digest "$4" \
    --rawfile code "$root/scripts/legacy-readonly-counts.py" --rawfile ca "$root/rehearsal/rds-ca-rsa2048-g1.pem" \
    --arg account "$account" --arg region "$region" '
    {PMS: {secret: "DATABASE_URL", parameter: "db-pms-url", input: "COUNTS_SQL", value: $counts},
     BOOKING: {secret: "BOOKING_ENGINE_DATABASE_URL", parameter: "db-booking-url", input: "COUNTS_SQL", value: $counts},
     TARGET: {secret: "TARGET_DATABASE_URL", parameter: "target-database-url", input: "TARGET_CHECK_SQL", value: $target}}[$kind] as $k
    | {family: "vayada-legacy-readonly-counts-\($kind | ascii_downcase)", networkMode: "awsvpc", requiresCompatibilities: ["FARGATE"],
       cpu: "256", memory: "512", executionRoleArn: "arn:aws:iam::\($account):role/ecsTaskExecutionRole",
       containerDefinitions: [{name: "vayada-legacy-readonly-counts", essential: true,
         image: "\($account).dkr.ecr.\($region).amazonaws.com/vayada-pms-backend@\($digest)",
         entryPoint: ["python", "-I", "-c"], command: [$code],
         environment: [{name: "COUNTS_KIND", value: $kind}, {name: $k.input, value: $k.value}, {name: "VAYADA_DB_RDS_CA_BUNDLE", value: $ca}],
         secrets: [{name: $k.secret, valueFrom: "arn:aws:ssm:\($region):\($account):parameter/vayada/prod/\($k.parameter)"}],
         logConfiguration: {logDriver: "awslogs", options: {"awslogs-group": "/ecs/vayada-pms-backend",
           "awslogs-region": $region, "awslogs-stream-prefix": "legacy-readonly-counts"}}}]}'
}
if [[ "$command" == readonly-counts-plan || "$command" == readonly-counts ]]; then
  [[ ( "$command" == readonly-counts-plan && "$#" -eq 3 ) || ( "$command" == readonly-counts && "$#" -eq 4 ) ]] || usage
  # "none" for either file leaves out its tasks and its result: no legacy tasks, or no target task.
  [[ ( -f "$2" || "$2" == none ) && ( -f "$3" || "$3" == none ) && "$2 $3" != "none none" ]] || {
    echo "Each SQL file must exist or be none, and not both none." >&2; exit 2;
  }
  [[ "$(shasum -a 256 "$root/rehearsal/rds-ca-rsa2048-g1.pem" | cut -d' ' -f1)" == "$ca_sha256" ]] || { echo "The pinned RDS CA bundle changed." >&2; exit 2; }
  statements="$(python3 -I "$root/scripts/legacy-readonly-counts.py" --plan "$2" "$3")" || {
    echo "Only single read-only SELECTs with allow-listed functions are accepted." >&2; exit 2;
  }
  kinds="" results=""
  if [[ "$2" != none ]]; then
    kinds="$(python3 -I "$root/scripts/legacy-readonly-counts.py" --kinds "$2")"
    results="readonly-counts-result.md"
  fi
  if [[ "$3" != none ]]; then
    kinds="${kinds:+$kinds }TARGET"
    results="${results:+$results }predeploy-readonly-check-result.md"
  fi
  # A folder that holds a completed run keeps its plan and results: plan and run again in a new folder.
  for result in readonly-counts-result.md predeploy-readonly-check-result.md; do
    [[ ! -e "${evidence}/${result}" ]] || { echo "${result} already exists; use a new evidence folder." >&2; exit 2; }
  done
  if [[ "$command" == readonly-counts ]]; then
    [[ "$4" =~ ^READONLY_COUNTS:[0-9a-f]{64}$ ]] || { echo "Confirmation must be READONLY_COUNTS:<plan sha256>." >&2; exit 2; }
  fi
  require_profile
  settled vayada-next-api-service
  image="$(pms_image)"
  network="$(aws_ ecs describe-services --cluster vayada-backend-cluster --services vayada-pms-backend-service \
    --query 'services[0].networkConfiguration' --output json)"
  definitions="[]"
  for kind in $kinds; do
    definitions="$(jq -c --argjson definition "$(counts_definition "$kind" "$2" "$3" "${image#* }")" '. + [$definition]' <<<"$definitions")"
  done
  # The plan binds every definition (image, code, SQL, CA, secret, log group), the network and the cluster.
  plan="$(jq -cnS --argjson definitions "$definitions" --argjson network "$network" --arg cluster "$cluster" \
    --arg code "$(shasum -a 256 "$root/scripts/legacy-readonly-counts.py" | cut -d' ' -f1)" \
    '{cluster: $cluster, codeSha256: $code, definitions: $definitions, network: $network}')"
  plan_sha256="$(printf '%s' "$plan" | shasum -a 256 | cut -d' ' -f1)"
  if [[ "$command" == readonly-counts-plan ]]; then
    { echo "$statements"
      echo "Image from the running task: ${image% *}"
      jq -r '"Cluster: \(.cluster)", "Network: \(.network | tostring)", "Code sha256: \(.codeSha256)",
        (.definitions[] | .containerDefinitions[0] as $c | "Task \(.family): image \($c.image), execution role \(.executionRoleArn),"
          + " no task role, secret \($c.secrets[0].name) <- \($c.secrets[0].valueFrom | split(":parameter") | last),"
          + " environment \([$c.environment[].name] | join(", ")), log group \($c.logConfiguration.options["awslogs-group"])")' <<<"$plan"
      echo "Counts SQL sha256: $([[ "$2" == none ]] && echo none || shasum -a 256 "$2" | cut -d' ' -f1)"
      echo "Target check SQL sha256: $([[ "$3" == none ]] && echo none || shasum -a 256 "$3" | cut -d' ' -f1)"
      echo "Plan sha256: ${plan_sha256}"
      echo "Run after the go: readonly-counts $2 $3 READONLY_COUNTS:${plan_sha256}"
    } | tee "${evidence}/readonly-counts-plan.txt"
    exit 0
  fi
  [[ "$4" == "READONLY_COUNTS:${plan_sha256}" ]] || { echo "The plan changed since the go (image, SQL, code, CA or network). Re-plan." >&2; exit 2; }
  for kind in $kinds; do
    family="vayada-legacy-readonly-counts-$(tr '[:upper:]' '[:lower:]' <<<"$kind")"
    [[ "$(aws_ ecs list-tasks --cluster "$cluster" --family "$family" --query 'length(taskArns)' --output text)" == 0 ]] || {
      echo "A counts task is still running." >&2; exit 1;
    }
  done
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  index=0
  for kind in $kinds; do
    log="${evidence}/readonly-counts-$(tr '[:upper:]' '[:lower:]' <<<"$kind")-${stamp}.log"
    run_oneoff "$(jq -c ".[$index]" <<<"$definitions")" "$network" "$log"
    # Results are written only when every task exited 0 and completed its own kind.
    [[ "$task_exit_code" == 0 ]] && [[ "$(tail -n 1 "$log")" == "COUNTS_COMPLETE kind=${kind} "* ]] || {
      echo "The ${kind} counts did not complete; no result files written. Raw log: ${log}" >&2; exit 1;
    }
    index=$((index + 1))
  done
  if [[ "$2" != none ]]; then
    { echo "# VAY-1362 read-only counts (legacy PMS and Booking)"
      for kind in $kinds; do
        [[ "$kind" == TARGET ]] || grep -v '^COUNTS_COMPLETE ' "${evidence}/readonly-counts-$(tr '[:upper:]' '[:lower:]' <<<"$kind")-${stamp}.log"
      done
    } > "${evidence}/readonly-counts-result.md"
  fi
  if [[ "$3" != none ]]; then
    { echo "# Target checks: production target, counts only"
      grep -v '^COUNTS_COMPLETE ' "${evidence}/readonly-counts-target-${stamp}.log"
    } > "${evidence}/predeploy-readonly-check-result.md"
  fi
  echo "Saved ${results// / and }"
  exit 0
fi

# VAY-2108 Channex handover: one audited action for one hotel. The plan is the CLI's own dry run
# (read-only) on the running reviewed next-api image. The go names the plan SHA-256, which covers
# the CLI's plan SHA and everything this script binds (request, arguments, image, network, code),
# so any change needs a new plan and a new go. The run passes --apply <CLI plan SHA>, and the CLI
# re-plans under row locks and refuses on any change. See docs/legacy-migration-oneoff.md.
handover_families="vayada-channex-handover-oneoff vayada-workos-user-resync-oneoff vayada-channex-message-backfill-oneoff vayada-legacy-migration-oneoff-target vayada-legacy-migration-oneoff-source"
# Prints the digest of the single running next-api task, which must be a reviewed image.
next_api_image() {
  local tasks digest
  settled vayada-next-api-service
  tasks="$(aws_ ecs list-tasks --cluster vayada-backend-cluster --service-name vayada-next-api-service --desired-status RUNNING --output json)"
  [[ "$(jq '.taskArns | length' <<<"$tasks")" == 1 ]] || { echo "next-api must run exactly one task." >&2; exit 1; }
  digest="$(aws_ ecs describe-tasks --cluster vayada-backend-cluster --tasks "$(jq -r '.taskArns[0]' <<<"$tasks")" \
    --query "tasks[0].containers[?name=='vayada-next-api'].imageDigest | [0]" --output text)"
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "Could not resolve the running next-api image digest." >&2; exit 1; }
  awk -v digest="$digest" '$2 == digest { found = 1 } END { exit !found }' "$root/scripts/next-api-split-compatible-images.txt" || {
    echo "The running next-api image is not a reviewed pair in scripts/next-api-split-compatible-images.txt." >&2; exit 1;
  }
  echo "$digest"
}
# A target-only definition: the migration secret, the pinned CA and TLS preload, no task role.
# $4 is the gzip+base64 input files blob (the attach manifest), empty for the other actions.
handover_definition() {
  jq -cnS --arg command "$1" --arg args "$2" --arg image "${account}.dkr.ecr.${region}.amazonaws.com/vayada-next-api@$3" --arg files "${4:-}" \
    --rawfile ca "$root/rehearsal/rds-ca-rsa2048-g1.pem" --rawfile tls "$root/scripts/legacy-migration-tls.cjs" \
    --rawfile code "$root/scripts/legacy-migration-oneoff.mjs" --arg account "$account" --arg region "$region" '
    {family: "vayada-channex-handover-oneoff", networkMode: "awsvpc", requiresCompatibilities: ["FARGATE"],
     cpu: "512", memory: "1024", executionRoleArn: "arn:aws:iam::\($account):role/ecsTaskExecutionRole",
     containerDefinitions: [{name: "vayada-channex-handover-oneoff", image: $image, essential: true,
       entryPoint: ["node", "--input-type=module", "--eval"], command: [$code, "target"],
       environment: ([{name: "AWS_REGION", value: $region}, {name: "LEGACY_MIGRATION_COMMAND", value: $command},
         {name: "LEGACY_MIGRATION_ARGS", value: $args}, {name: "VAYADA_DB_RDS_CA_BUNDLE", value: $ca},
         {name: "LEGACY_MIGRATION_TLS_PRELOAD", value: $tls}]
         + (if $files == "" then [] else [{name: "LEGACY_MIGRATION_FILES", value: $files}] end)),
       secrets: [{name: "TARGET_DATABASE_URL", valueFrom: "arn:aws:ssm:\($region):\($account):parameter/vayada/prod/target-database-url"}],
       logConfiguration: {logDriver: "awslogs", options: {"awslogs-group": "/ecs/vayada-next-api",
         "awslogs-region": $region, "awslogs-stream-prefix": "channex-handover"}}}]}'
}
# Prints the CLI's one JSON line that carries a planSha256 (empty when there is none or more than one).
handover_output() {
  local lines
  lines="$(jq -cR 'fromjson? | select(type == "object" and has("planSha256"))' "$1")"
  [[ -n "$lines" && "$(wc -l <<<"$lines" | tr -d ' ')" == 1 ]] && echo "$lines" || true
}
if [[ "$command" == channex-handover-plan || "$command" == channex-handover ]]; then
  [[ ( "$command" == channex-handover-plan && "$#" -eq 2 ) || ( "$command" == channex-handover && "$#" -eq 3 ) ]] || usage
  # Every input check runs before the first AWS call.
  request="$2"
  [[ -f "$request" ]] || { echo "Handover request not found." >&2; exit 2; }
  request_sha256="$(shasum -a 256 "$request" | cut -d' ' -f1)"
  action="$(jq -er '.action | select(type == "string" and test("^(activate|attach|revoke|open-sales|close-sales)\\z"))' "$request")" || {
    echo "The request action must be activate, attach, revoke, open-sales or close-sales." >&2; exit 2;
  }
  property="$(jq -er '.property | select(type == "string" and test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\z"))' "$request")" || {
    echo "The request property must be a lowercase UUID." >&2; exit 2;
  }
  # Attach (VAY-2108, a fresh property taking over an existing Channex property) also names the
  # Channex id and a reviewed manifest file in the evidence folder (the room and rate mapping).
  jq -e --arg action "$action" '
    ({activate: ["action", "approvalRef", "legacyDisabledAt", "legacyReadbackFile", "property"],
      attach: ["action", "approvalRef", "externalProperty", "legacyDisabledAt", "legacyReadbackFile", "manifestFile", "property"],
      revoke: ["action", "approvalRef", "property", "reason"]}[$action] // ["action", "approvalRef", "property"]) as $keys
    | keys == $keys and (.approvalRef | type == "string" and test("^[ -,.-?A-~][ -~]{2,199}\\z"))
      and (($action != "activate" and $action != "attach") or ((.legacyDisabledAt | type == "string"
            and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{1,6})?(Z|[+-][0-9]{2}:[0-9]{2})\\z"))
        and (.legacyReadbackFile | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._-]{0,127}\\z"))))
      and ($action != "attach" or ((.externalProperty | type == "string"
            and test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\z"))
        and (.manifestFile | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._-]{0,127}\\z"))))
      and ($action != "revoke" or (.reason | type == "string" and test("^[ -,.-?A-~][ -~]{2,499}\\z")))' "$request" >/dev/null || {
    echo "The request must hold exactly the ${action} fields, in the formats the CLI accepts." >&2; exit 2;
  }
  readback_sha256="" manifest_sha256="" files=""
  if [[ "$action" == activate || "$action" == attach ]]; then
    # The legacy-disable readback is evidence in this folder; the CLI records its SHA-256.
    readback="${evidence}/$(jq -r .legacyReadbackFile "$request")"
    [[ -f "$readback" && -s "$readback" && ! -L "$readback" ]] || { echo "The legacy readback file must be a non-empty regular file in the evidence folder." >&2; exit 2; }
    readback_sha256="$(shasum -a 256 "$readback" | cut -d' ' -f1)"
  fi
  if [[ "$action" == attach ]]; then
    # The manifest travels like a migration input file: one JSON object the launcher writes for the CLI.
    manifest="${evidence}/$(jq -r .manifestFile "$request")"
    # One snapshot of the bytes: the hash in the binding and the payload the task gets are the same.
    [[ -f "$manifest" && -s "$manifest" && ! -L "$manifest" && "$(wc -c <"$manifest" | tr -d ' ')" -le 65536 ]] || {
      echo "The manifest file must be a non-empty regular file under 64 KB in the evidence folder." >&2; exit 2;
    }
    manifest_json="$(cat "$manifest"; printf x)"; manifest_json="${manifest_json%x}"
    jq -es 'length == 1 and (.[0] | type) == "object"' <<<"$manifest_json" >/dev/null || {
      echo "The manifest file must hold exactly one JSON object." >&2; exit 2;
    }
    manifest_sha256="$(printf '%s' "$manifest_json" | shasum -a 256 | cut -d' ' -f1)"
    files="$(jq -c '{manifest: .}' <<<"$manifest_json" | gzip -n -9 | base64 | tr -d '\n')"
    # The task definition (CA bundle, TLS preload, launcher code, arguments) must stay under 60 KB.
    [[ "${#files}" -le 16384 ]] || { echo "The manifest compresses to more than 16 KB; split the hotel's rooms." >&2; exit 2; }
  fi
  args="$(jq -c --arg action "$action" --arg readback "$readback_sha256" '["--property", .property]
    + (if $action == "attach" then ["--external-property", .externalProperty] else [] end)
    + ["--approval-ref", .approvalRef]
    + (if $action == "activate" or $action == "attach" then ["--legacy-disabled-at", .legacyDisabledAt, "--legacy-readback-sha256", $readback] else [] end)
    + (if $action == "attach" then ["--manifest", "@manifest"]
       elif $action == "revoke" then ["--reason", .reason] else [] end)' "$request")"
  plan_record="${evidence}/channex-handover-${action}-${property}-plan.json"
  result_file="${evidence}/channex-handover-${action}-${property}-result.json"
  # A folder that holds this hotel's completed action keeps its plan and result: use a new folder.
  [[ ! -e "$result_file" ]] || { echo "${result_file##*/} already exists; use a new evidence folder." >&2; exit 2; }
  go_sha256="" cli_sha256=""
  if [[ "$command" == channex-handover ]]; then
    [[ "$3" =~ ^CHANNEX_HANDOVER:([a-z-]+):([0-9a-f-]{36}):([0-9a-f]{64})$ && "${BASH_REMATCH[1]}" == "$action" && "${BASH_REMATCH[2]}" == "$property" ]] || {
      echo "Confirmation must be CHANNEX_HANDOVER:${action}:${property}:<plan sha256>." >&2; exit 2;
    }
    go_sha256="${BASH_REMATCH[3]}"
    [[ -f "$plan_record" ]] || { echo "No plan for this action and hotel in the evidence folder; run channex-handover-plan first." >&2; exit 2; }
    jq -e --arg sha "$go_sha256" --arg request "$request_sha256" '.planSha256 == $sha and .requestSha256 == $request' "$plan_record" >/dev/null || {
      echo "The go names another plan, or the request changed since the plan. Re-plan." >&2; exit 2;
    }
    cli_sha256="$(jq -r .cliPlanSha256 "$plan_record")"
  fi
  [[ "$(shasum -a 256 "$root/rehearsal/rds-ca-rsa2048-g1.pem" | cut -d' ' -f1)" == "$ca_sha256" ]] || { echo "The pinned RDS CA bundle changed." >&2; exit 2; }
  require_profile
  image="$(next_api_image)"
  network="$(aws_ ecs describe-services --cluster vayada-backend-cluster --services vayada-next-api-service \
    --query 'services[0].networkConfiguration' --output json)"
  for family in $handover_families; do
    [[ "$(aws_ ecs list-tasks --cluster "$cluster" --family "$family" --query 'length(taskArns)' --output text)" == 0 ]] || {
      echo "A one-off task is still running. Inspect it before starting another." >&2; exit 1;
    }
  done
  # The binding covers what this script controls: request, exact arguments, image, network, cluster and code.
  binding="$(jq -cnS --arg action "$action" --arg property "$property" --arg request "$request_sha256" --argjson args "$args" \
    --arg manifest "$manifest_sha256" --arg image "$image" --argjson network "$network" --arg cluster "$cluster" \
    --arg launcher "$(shasum -a 256 "$root/scripts/legacy-migration-oneoff.mjs" | cut -d' ' -f1)" \
    --arg tls "$(shasum -a 256 "$root/scripts/legacy-migration-tls.cjs" | cut -d' ' -f1)" \
    --arg runner "$(shasum -a 256 "$root/scripts/legacy-migration-oneoff.sh" | cut -d' ' -f1)" \
    '{action: $action, property: $property, requestSha256: $request, args: $args, manifestSha256: $manifest, imageDigest: $image,
      network: $network, cluster: $cluster, launcherSha256: $launcher, tlsSha256: $tls, runnerSha256: $runner}')"
  binding_sha256="$(printf '%s' "$binding" | shasum -a 256 | cut -d' ' -f1)"
  cli_command="target:channex:handover:${action}"
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  if [[ "$command" == channex-handover-plan ]]; then
    log="${evidence}/channex-handover-${action}-${property}-plan-${stamp}.log"
    run_oneoff "$(handover_definition "$cli_command" "$args" "$image" "$files")" "$network" "$log"
    output="$(handover_output "$log")"
    [[ "$task_exit_code" == 0 && -n "$output" ]] &&
      jq -e '.applied == false and (.planSha256 | type == "string" and test("^[0-9a-f]{64}$"))' <<<"$output" >/dev/null || {
      echo "The dry run printed no single read-only plan; no plan recorded. Raw log: ${log}" >&2; exit 1;
    }
    cli_sha256="$(jq -r .planSha256 <<<"$output")"
    jq -nS --argjson binding "$binding" --arg binding_sha256 "$binding_sha256" --argjson output "$output" \
      --arg plan_sha256 "$(printf '%s' "${cli_sha256}:${binding_sha256}" | shasum -a 256 | cut -d' ' -f1)" '
      {action: $binding.action, property: $binding.property, requestSha256: $binding.requestSha256, planSha256: $plan_sha256,
       bindingSha256: $binding_sha256, binding: $binding, cliPlanSha256: $output.planSha256, cliPlan: $output.plan}' > "$plan_record"
    { echo "Channex handover plan: ${action} for property ${property}"
      jq -r '"Image: \(.binding.imageDigest)", "Arguments: \(.binding.args | tostring)", "Request sha256: \(.requestSha256)",
        "Binding sha256: \(.bindingSha256)", "CLI plan:", (.cliPlan | tostring), "CLI plan sha256: \(.cliPlanSha256)",
        "Plan sha256 (CLI plan and binding): \(.planSha256)"' "$plan_record"
      echo "Run after the go: channex-handover ${request} CHANNEX_HANDOVER:${action}:${property}:$(jq -r .planSha256 "$plan_record")"
    } | tee "${evidence}/channex-handover-${action}-${property}-plan.txt"
    exit 0
  fi
  [[ "$(printf '%s' "${cli_sha256}:${binding_sha256}" | shasum -a 256 | cut -d' ' -f1)" == "$go_sha256" ]] || {
    echo "The plan changed since the go (image, code, network or arguments). Re-plan and get a new go." >&2; exit 2;
  }
  log="${evidence}/channex-handover-${action}-${property}-apply-${stamp}.log"
  run_oneoff "$(handover_definition "$cli_command" "$(jq -c --arg sha "$cli_sha256" '. + ["--apply", $sha]' <<<"$args")" "$image" "$files")" "$network" "$log"
  output="$(handover_output "$log")"
  marker="$(grep '^CHANNEX_HANDOVER_COMPLETE ' "$log" || true)"
  # The result is written only when the CLI applied exactly this plan (a marker, when printed, must agree).
  [[ "$task_exit_code" == 0 && -n "$output" ]] &&
    jq -e --arg sha "$cli_sha256" '.applied == true and .planSha256 == $sha' <<<"$output" >/dev/null &&
    [[ -z "$marker" || "$marker" =~ ^CHANNEX_HANDOVER_COMPLETE\ action=${action}\ property=${property}\ planSha256=${cli_sha256}\ replayed=(true|false)$ ]] || {
    echo "The handover did not complete; no result written. Raw log: ${log}" >&2
    [[ "$task_exit_code" == 0 ]] && exit 1
    exit "$task_exit_code"
  }
  jq -S --arg go "$go_sha256" --arg binding_sha256 "$binding_sha256" --arg marker "$marker" \
    '. + {goPlanSha256: $go, bindingSha256: $binding_sha256, marker: $marker}' <<<"$output" > "$result_file"
  echo "Saved ${result_file}"
  exit 0
fi

# VAY-2479 WorkOS user resync: re-reads the users whose WorkOS user webhooks the legacy-owner guard
# dead-lettered (VAY-2478) and applies the webhook's own update, as the identity login. Same two steps
# as the Channex handover: the plan is the CLI's own dry run (read-only) on the running reviewed
# next-api image, the go names the plan SHA-256 (CLI plan and this script's binding), and the apply
# passes --apply <CLI plan SHA>; the CLI re-plans and refuses on any change. See docs/legacy-migration-oneoff.md.
# The definition holds the identity login and the WorkOS API key only: no migration secret, no task role.
resync_definition() {
  jq -cnS --arg args "$1" --arg image "${account}.dkr.ecr.${region}.amazonaws.com/vayada-next-api@$2" \
    --rawfile ca "$root/rehearsal/rds-ca-rsa2048-g1.pem" --rawfile tls "$root/scripts/legacy-migration-tls.cjs" \
    --rawfile code "$root/scripts/legacy-migration-oneoff.mjs" --arg account "$account" --arg region "$region" '
    def ssm($name): "arn:aws:ssm:\($region):\($account):parameter/vayada/prod/\($name)";
    {family: "vayada-workos-user-resync-oneoff", networkMode: "awsvpc", requiresCompatibilities: ["FARGATE"],
     cpu: "512", memory: "1024", executionRoleArn: "arn:aws:iam::\($account):role/ecsTaskExecutionRole",
     containerDefinitions: [{name: "vayada-workos-user-resync-oneoff", image: $image, essential: true,
       entryPoint: ["node", "--input-type=module", "--eval"], command: [$code, "identity"],
       environment: [{name: "AWS_REGION", value: $region}, {name: "LEGACY_MIGRATION_COMMAND", value: "identity:workos:user-resync"},
         {name: "LEGACY_MIGRATION_ARGS", value: $args}, {name: "VAYADA_DB_RDS_CA_BUNDLE", value: $ca},
         {name: "LEGACY_MIGRATION_TLS_PRELOAD", value: $tls}],
       secrets: [{name: "AUTH_DATABASE_URL", valueFrom: ssm("target-database-identity-runtime-url")},
         {name: "WORKOS_API_KEY", valueFrom: ssm("workos-api-key")}],
       logConfiguration: {logDriver: "awslogs", options: {"awslogs-group": "/ecs/vayada-next-api",
         "awslogs-region": $region, "awslogs-stream-prefix": "workos-user-resync"}}}]}'
}
if [[ "$command" == workos-user-resync-plan || "$command" == workos-user-resync ]]; then
  [[ ( "$command" == workos-user-resync-plan && "$#" -eq 2 ) || ( "$command" == workos-user-resync && "$#" -eq 3 ) ]] || usage
  # Every input check runs before the first AWS call.
  approval_ref="$2"
  [[ "$approval_ref" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]{1,63}$ ]] || {
    echo "The approval reference must be 2 to 64 letters, digits or . _ : - (for example VAY-2479)." >&2; exit 2;
  }
  plan_record="${evidence}/workos-user-resync-plan.json"
  result_file="${evidence}/workos-user-resync-result.json"
  # A folder that holds a completed resync keeps its plan and result: use a new folder.
  [[ ! -e "$result_file" ]] || { echo "${result_file##*/} already exists; use a new evidence folder." >&2; exit 2; }
  # An apply that stopped halfway keeps the plan it applied: a new plan goes in a new folder.
  if [[ "$command" == workos-user-resync-plan ]]; then
    for applied in "${evidence}"/workos-user-resync-apply-*.log; do
      [[ ! -e "$applied" ]] || { echo "An apply already ran from this evidence folder; plan again in a new folder." >&2; exit 2; }
    done
  fi
  go_sha256="" cli_sha256=""
  if [[ "$command" == workos-user-resync ]]; then
    [[ "$3" =~ ^WORKOS_USER_RESYNC:([0-9a-f]{64})$ ]] || { echo "Confirmation must be WORKOS_USER_RESYNC:<plan sha256>." >&2; exit 2; }
    go_sha256="${BASH_REMATCH[1]}"
    [[ -f "$plan_record" ]] || { echo "No plan in the evidence folder; run workos-user-resync-plan first." >&2; exit 2; }
    jq -e --arg sha "$go_sha256" --arg ref "$approval_ref" '.planSha256 == $sha and .approvalRef == $ref' "$plan_record" >/dev/null || {
      echo "The go names another plan, or the approval reference changed since the plan. Re-plan." >&2; exit 2;
    }
    cli_sha256="$(jq -r .cliPlanSha256 "$plan_record")"
  fi
  [[ "$(shasum -a 256 "$root/rehearsal/rds-ca-rsa2048-g1.pem" | cut -d' ' -f1)" == "$ca_sha256" ]] || { echo "The pinned RDS CA bundle changed." >&2; exit 2; }
  require_profile
  image="$(next_api_image)"
  network="$(aws_ ecs describe-services --cluster vayada-backend-cluster --services vayada-next-api-service \
    --query 'services[0].networkConfiguration' --output json)"
  for family in $handover_families; do
    [[ "$(aws_ ecs list-tasks --cluster "$cluster" --family "$family" --query 'length(taskArns)' --output text)" == 0 ]] || {
      echo "A one-off task is still running. Inspect it before starting another." >&2; exit 1;
    }
  done
  args="$(jq -cn --arg ref "$approval_ref" '["--approval-ref", $ref]')"
  # The binding covers what this script controls: arguments, image, network, cluster and code.
  binding="$(jq -cnS --arg ref "$approval_ref" --argjson args "$args" --arg image "$image" --argjson network "$network" \
    --arg cluster "$cluster" --arg launcher "$(shasum -a 256 "$root/scripts/legacy-migration-oneoff.mjs" | cut -d' ' -f1)" \
    --arg tls "$(shasum -a 256 "$root/scripts/legacy-migration-tls.cjs" | cut -d' ' -f1)" \
    --arg runner "$(shasum -a 256 "$root/scripts/legacy-migration-oneoff.sh" | cut -d' ' -f1)" \
    '{approvalRef: $ref, args: $args, imageDigest: $image, network: $network, cluster: $cluster,
      launcherSha256: $launcher, tlsSha256: $tls, runnerSha256: $runner}')"
  binding_sha256="$(printf '%s' "$binding" | shasum -a 256 | cut -d' ' -f1)"
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  if [[ "$command" == workos-user-resync-plan ]]; then
    log="${evidence}/workos-user-resync-plan-${stamp}.log"
    run_oneoff "$(resync_definition "$args" "$image")" "$network" "$log"
    output="$(handover_output "$log")"
    [[ "$task_exit_code" == 0 && -n "$output" ]] &&
      jq -e '.applied == false and (.planSha256 | type == "string" and test("^[0-9a-f]{64}$"))' <<<"$output" >/dev/null || {
      echo "The dry run printed no single read-only plan; no plan recorded. Raw log: ${log}" >&2; exit 1;
    }
    cli_sha256="$(jq -r .planSha256 <<<"$output")"
    jq -nS --argjson binding "$binding" --arg binding_sha256 "$binding_sha256" --argjson output "$output" \
      --arg plan_sha256 "$(printf '%s' "${cli_sha256}:${binding_sha256}" | shasum -a 256 | cut -d' ' -f1)" '
      {approvalRef: $binding.approvalRef, planSha256: $plan_sha256, bindingSha256: $binding_sha256, binding: $binding,
       cliPlanSha256: $output.planSha256, cliPlan: $output.plan}' > "$plan_record"
    { echo "WorkOS user resync plan (${approval_ref})"
      jq -r '"Image: \(.binding.imageDigest)", "Arguments: \(.binding.args | tostring)", "Binding sha256: \(.bindingSha256)",
        "CLI plan:", (.cliPlan | tostring), "CLI plan sha256: \(.cliPlanSha256)",
        "Plan sha256 (CLI plan and binding): \(.planSha256)"' "$plan_record"
      echo "Run after the go: workos-user-resync ${approval_ref} WORKOS_USER_RESYNC:$(jq -r .planSha256 "$plan_record")"
    } | tee "${evidence}/workos-user-resync-plan.txt"
    exit 0
  fi
  [[ "$(printf '%s' "${cli_sha256}:${binding_sha256}" | shasum -a 256 | cut -d' ' -f1)" == "$go_sha256" ]] || {
    echo "The plan changed since the go (image, code, network or arguments). Re-plan and get a new go." >&2; exit 2;
  }
  log="${evidence}/workos-user-resync-apply-${stamp}.log"
  run_oneoff "$(resync_definition "$(jq -c --arg sha "$cli_sha256" '. + ["--apply", $sha]' <<<"$args")" "$image")" "$network" "$log"
  output="$(handover_output "$log")"
  marker="$(grep '^WORKOS_USER_RESYNC_COMPLETE ' "$log" || true)"
  # The result is written only when the CLI applied exactly this plan and printed its completion marker.
  [[ "$task_exit_code" == 0 && -n "$output" ]] &&
    jq -e --arg sha "$cli_sha256" '.applied == true and .planSha256 == $sha' <<<"$output" >/dev/null &&
    [[ "$marker" =~ ^WORKOS_USER_RESYNC_COMPLETE\ planSha256=${cli_sha256}\ updated=[0-9]+\ resolved=[0-9]+\ acknowledged=[0-9]+\ skipped=[0-9]+$ ]] || {
    echo "The resync did not complete; no result written. Raw log: ${log}" >&2
    [[ "$task_exit_code" == 0 ]] && exit 1
    exit "$task_exit_code"
  }
  jq -S --arg go "$go_sha256" --arg binding_sha256 "$binding_sha256" --arg marker "$marker" \
    '. + {goPlanSha256: $go, bindingSha256: $binding_sha256, marker: $marker}' <<<"$output" > "$result_file"
  echo "Saved ${result_file}"
  exit 0
fi

# VAY-2605 Channex message backfill (decision 264): imports the older Booking.com and Airbnb
# conversations of current and upcoming stays into the PMS Inbox, as read, through the webhook
# import's own code. Same two steps as the WorkOS resync: the plan is the CLI's own dry run (Channex
# reads and read-only database reads) on the running reviewed next-api image, the go names the plan
# SHA-256 (CLI plan and this script's binding), and the apply passes --apply <CLI plan SHA>; the CLI
# re-plans and refuses on any change. Channex is only read and nothing is sent to a guest.
# The definition holds the next-api runtime login and the Channex API key only: no migration secret
# and no task role, so no media (the CLI leaves attachment-only messages out and counts them).
backfill_definition() {
  jq -cnS --arg args "$1" --arg image "${account}.dkr.ecr.${region}.amazonaws.com/vayada-next-api@$2" \
    --rawfile ca "$root/rehearsal/rds-ca-rsa2048-g1.pem" --rawfile tls "$root/scripts/legacy-migration-tls.cjs" \
    --rawfile code "$root/scripts/legacy-migration-oneoff.mjs" --arg account "$account" --arg region "$region" '
    def ssm($name): "arn:aws:ssm:\($region):\($account):parameter/vayada/prod/\($name)";
    {family: "vayada-channex-message-backfill-oneoff", networkMode: "awsvpc", requiresCompatibilities: ["FARGATE"],
     cpu: "512", memory: "1024", executionRoleArn: "arn:aws:iam::\($account):role/ecsTaskExecutionRole",
     containerDefinitions: [{name: "vayada-channex-message-backfill-oneoff", image: $image, essential: true,
       entryPoint: ["node", "--input-type=module", "--eval"], command: [$code, "pms"],
       environment: [{name: "AWS_REGION", value: $region}, {name: "LEGACY_MIGRATION_COMMAND", value: "pms:channex:message-backfill"},
         {name: "LEGACY_MIGRATION_ARGS", value: $args}, {name: "VAYADA_DB_RDS_CA_BUNDLE", value: $ca},
         {name: "LEGACY_MIGRATION_TLS_PRELOAD", value: $tls}, {name: "CHANNEX_API_BASE_URL", value: "https://app.channex.io"}],
       secrets: [{name: "TARGET_DATABASE_URL", valueFrom: ssm("target-database-runtime-url")},
         {name: "CHANNEX_API_KEY", valueFrom: ssm("channex-api-key")}],
       logConfiguration: {logDriver: "awslogs", options: {"awslogs-group": "/ecs/vayada-next-api",
         "awslogs-region": $region, "awslogs-stream-prefix": "channex-message-backfill"}}}]}'
}
if [[ "$command" == channex-message-backfill-plan || "$command" == channex-message-backfill ]]; then
  [[ ( "$command" == channex-message-backfill-plan && "$#" -eq 4 ) || ( "$command" == channex-message-backfill && "$#" -eq 5 ) ]] || usage
  # Every input check runs before the first AWS call.
  approval_ref="$2" departing_from="$3" property_ids="$4"
  [[ "$approval_ref" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]{1,63}$ ]] || {
    echo "The approval reference must be 2 to 64 letters, digits or . _ : - (for example VAY-2605)." >&2; exit 2;
  }
  [[ "$departing_from" =~ ^20[0-9]{2}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$ ]] || {
    echo "The departure date must be YYYY-MM-DD." >&2; exit 2;
  }
  uuid='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
  [[ "$property_ids" =~ ^${uuid}(,${uuid}){0,9}$ &&
     "$(tr ',' '\n' <<<"$property_ids" | sort -u | wc -l | tr -d ' ')" == "$(tr ',' '\n' <<<"$property_ids" | wc -l | tr -d ' ')" ]] || {
    echo "The property ids must be 1 to 10 different lowercase UUIDs, comma-separated." >&2; exit 2;
  }
  args="$(jq -cn --arg ref "$approval_ref" --arg from "$departing_from" --arg ids "$property_ids" \
    '["--approval-ref", $ref, "--departing-from", $from] + ([$ids | split(",") | sort[] | ["--property-id", .]] | add)')"
  plan_record="${evidence}/channex-message-backfill-plan.json"
  result_file="${evidence}/channex-message-backfill-result.json"
  # A folder that holds a completed backfill keeps its plan and result: use a new folder.
  [[ ! -e "$result_file" ]] || { echo "${result_file##*/} already exists; use a new evidence folder." >&2; exit 2; }
  # An apply that stopped halfway keeps the plan it applied: a new plan goes in a new folder.
  if [[ "$command" == channex-message-backfill-plan ]]; then
    for applied in "${evidence}"/channex-message-backfill-apply-*.log; do
      [[ ! -e "$applied" ]] || { echo "An apply already ran from this evidence folder; plan again in a new folder." >&2; exit 2; }
    done
  fi
  go_sha256="" cli_sha256=""
  if [[ "$command" == channex-message-backfill ]]; then
    [[ "$5" =~ ^CHANNEX_MESSAGE_BACKFILL:([0-9a-f]{64})$ ]] || {
      echo "Confirmation must be CHANNEX_MESSAGE_BACKFILL:<plan sha256>." >&2; exit 2;
    }
    go_sha256="${BASH_REMATCH[1]}"
    [[ -f "$plan_record" ]] || { echo "No plan in the evidence folder; run channex-message-backfill-plan first." >&2; exit 2; }
    jq -e --arg sha "$go_sha256" --argjson args "$args" '.planSha256 == $sha and .binding.args == $args' "$plan_record" >/dev/null || {
      echo "The go names another plan, or the arguments changed since the plan. Re-plan." >&2; exit 2;
    }
    cli_sha256="$(jq -r .cliPlanSha256 "$plan_record")"
  fi
  [[ "$(shasum -a 256 "$root/rehearsal/rds-ca-rsa2048-g1.pem" | cut -d' ' -f1)" == "$ca_sha256" ]] || { echo "The pinned RDS CA bundle changed." >&2; exit 2; }
  require_profile
  image="$(next_api_image)"
  network="$(aws_ ecs describe-services --cluster vayada-backend-cluster --services vayada-next-api-service \
    --query 'services[0].networkConfiguration' --output json)"
  for family in $handover_families; do
    [[ "$(aws_ ecs list-tasks --cluster "$cluster" --family "$family" --query 'length(taskArns)' --output text)" == 0 ]] || {
      echo "A one-off task is still running. Inspect it before starting another." >&2; exit 1;
    }
  done
  # The binding covers what this script controls: arguments, image, network, cluster and code.
  binding="$(jq -cnS --argjson args "$args" --arg image "$image" --argjson network "$network" \
    --arg cluster "$cluster" --arg launcher "$(shasum -a 256 "$root/scripts/legacy-migration-oneoff.mjs" | cut -d' ' -f1)" \
    --arg tls "$(shasum -a 256 "$root/scripts/legacy-migration-tls.cjs" | cut -d' ' -f1)" \
    --arg runner "$(shasum -a 256 "$root/scripts/legacy-migration-oneoff.sh" | cut -d' ' -f1)" \
    '{args: $args, imageDigest: $image, network: $network, cluster: $cluster,
      launcherSha256: $launcher, tlsSha256: $tls, runnerSha256: $runner}')"
  binding_sha256="$(printf '%s' "$binding" | shasum -a 256 | cut -d' ' -f1)"
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  if [[ "$command" == channex-message-backfill-plan ]]; then
    log="${evidence}/channex-message-backfill-plan-${stamp}.log"
    run_oneoff "$(backfill_definition "$args" "$image")" "$network" "$log"
    output="$(handover_output "$log")"
    [[ "$task_exit_code" == 0 && -n "$output" ]] &&
      jq -e '.applied == false and (.planSha256 | type == "string" and test("^[0-9a-f]{64}$"))' <<<"$output" >/dev/null || {
      echo "The dry run printed no single read-only plan; no plan recorded. Raw log: ${log}" >&2; exit 1;
    }
    cli_sha256="$(jq -r .planSha256 <<<"$output")"
    jq -nS --argjson binding "$binding" --arg binding_sha256 "$binding_sha256" --argjson output "$output" \
      --arg ref "$approval_ref" --arg from "$departing_from" \
      --arg plan_sha256 "$(printf '%s' "${cli_sha256}:${binding_sha256}" | shasum -a 256 | cut -d' ' -f1)" '
      {approvalRef: $ref, departingFrom: $from, planSha256: $plan_sha256, bindingSha256: $binding_sha256, binding: $binding,
       cliPlanSha256: $output.planSha256, cliPlan: $output.plan}' > "$plan_record"
    { echo "Channex message backfill plan (${approval_ref}), departing from ${departing_from}"
      jq -r '"Image: \(.binding.imageDigest)", "Arguments: \(.binding.args | tostring)", "Binding sha256: \(.bindingSha256)",
        "CLI plan:", (.cliPlan | tostring), "CLI plan sha256: \(.cliPlanSha256)",
        "Plan sha256 (CLI plan and binding): \(.planSha256)"' "$plan_record"
      echo "Run after the go: channex-message-backfill ${approval_ref} ${departing_from} ${property_ids} CHANNEX_MESSAGE_BACKFILL:$(jq -r .planSha256 "$plan_record")"
    } | tee "${evidence}/channex-message-backfill-plan.txt"
    exit 0
  fi
  [[ "$(printf '%s' "${cli_sha256}:${binding_sha256}" | shasum -a 256 | cut -d' ' -f1)" == "$go_sha256" ]] || {
    echo "The plan changed since the go (image, code, network or arguments). Re-plan and get a new go." >&2; exit 2;
  }
  log="${evidence}/channex-message-backfill-apply-${stamp}.log"
  run_oneoff "$(backfill_definition "$(jq -c --arg sha "$cli_sha256" '. + ["--apply", $sha]' <<<"$args")" "$image")" "$network" "$log"
  output="$(handover_output "$log")"
  marker="$(grep '^CHANNEX_MESSAGE_BACKFILL_COMPLETE ' "$log" || true)"
  # The result is written only when the CLI applied exactly this plan and printed its completion marker.
  [[ "$task_exit_code" == 0 && -n "$output" ]] &&
    jq -e --arg sha "$cli_sha256" '.applied == true and .planSha256 == $sha' <<<"$output" >/dev/null &&
    [[ "$marker" =~ ^CHANNEX_MESSAGE_BACKFILL_COMPLETE\ planSha256=${cli_sha256}\ threadsCreated=[0-9]+\ threadsExtended=[0-9]+\ messagesInserted=[0-9]+\ duplicates=[0-9]+$ ]] || {
    echo "The backfill did not complete; no result written. Raw log: ${log}" >&2
    [[ "$task_exit_code" == 0 ]] && exit 1
    exit "$task_exit_code"
  }
  jq -S --arg go "$go_sha256" --arg binding_sha256 "$binding_sha256" --arg marker "$marker" \
    '. + {goPlanSha256: $go, bindingSha256: $binding_sha256, marker: $marker}' <<<"$output" > "$result_file"
  echo "Saved ${result_file}"
  exit 0
fi

[[ "$#" -eq 4 ]] || usage
input="$2" input_sha256="$3" confirmation="$4"
case "$command" in
  target:migration-status|target:cutover:abort) kind="target" ;;
  target:source:extract|target:cutover) kind="source" ;;
  *) echo "Command is not on the allow-list." >&2; exit 2 ;;
esac

# Migration commands: every input check runs before the first AWS call.
[[ -f "$input" ]] || { echo "Run file not found." >&2; exit 2; }
[[ "$(shasum -a 256 "$input" | cut -d' ' -f1)" == "$input_sha256" ]] || { echo "Run file SHA-256 differs from the approved one." >&2; exit 2; }
run_id="$(jq -er '.runId | select(type == "string" and test("^vay1360-[0-9a-f]{24}$"))' "$input")" || { echo "Run file needs a vay1360 runId." >&2; exit 2; }
source_run_id="$(jq -er '.sourceRunId | select(type == "string" and test("^vay1351-[0-9a-f]{24}$"))' "$input")" || {
  echo "Run file needs a vay1351 sourceRunId." >&2; exit 2;
}
pair="$(jq -er '"\(.sourceSha) \(.imageDigest)" | select(test("^[0-9a-f]{40} sha256:[0-9a-f]{64}$"))' "$input")" || {
  echo "Run file needs sourceSha and imageDigest." >&2; exit 2;
}
grep -Fxq -- "$pair" "$root/scripts/next-api-split-compatible-images.txt" || {
  echo "The image must be a reviewed pair in scripts/next-api-split-compatible-images.txt." >&2; exit 2;
}
[[ "$(shasum -a 256 "$root/rehearsal/rds-ca-rsa2048-g1.pem" | cut -d' ' -f1)" == "$ca_sha256" ]] || { echo "The pinned RDS CA bundle changed." >&2; exit 2; }
# Source tasks read the attested restore of the frozen legacy databases, never production legacy.
source_host="" source_user=""
if [[ "$kind" == source ]]; then
  source_host="$(jq -er '.sourceHost | select(type == "string" and test("^[a-z][a-z0-9-]{0,62}\\.c7eiqkoq4as4\\.eu-west-1\\.rds\\.amazonaws\\.com$"))' "$input")" &&
    [[ "$source_host" != vayada-database.c7eiqkoq4as4.eu-west-1.rds.amazonaws.com ]] &&
    source_user="$(jq -er '.sourceUser | select(type == "string" and test("^[a-z][a-z0-9_]{2,62}$"))' "$input")" || {
    echo "Source commands need the restore's sourceHost and the reader sourceUser in the run file." >&2; exit 2;
  }
fi
case "$command" in
  target:migration-status) expected="MIGRATION_STATUS:${run_id}" ;;
  target:source:extract) expected="SOURCE_EXTRACT:${run_id}:${source_run_id}" ;;
  target:cutover) expected="PRODUCTION_CUTOVER:${run_id}:${source_run_id}" ;;
  target:cutover:abort) expected="ABORT_CUTOVER:${run_id}" ;;
esac
[[ "$confirmation" == "$expected" ]] || { echo "Confirmation must be exactly ${expected}." >&2; exit 2; }
# CLI arguments come only from the run file; this script adds the run ID, the
# confirmation (checked again by the CLI) and the JSON report format.
args="$(jq -ce --arg command "$command" --arg run "$run_id" --arg confirmation "$confirmation" '
  .args[$command] | select(type == "array" and all(.[]; type == "string"))
  | if $command == "target:source:extract" then .
    elif $command == "target:migration-status" then . + ["--run-id", $run, "--report", "json"]
    else . + ["--run-id", $run, "--confirmation", $confirmation, "--report", "json"] end' "$input")" || {
  echo "Run file has no string arguments for ${command}." >&2; exit 2;
}
jq -e '(.files // {}) | type == "object" and all(keys[]; test("^[a-z][a-z0-9-]{0,31}$"))' "$input" >/dev/null || {
  echo "Run file inputs must be an object of named JSON documents." >&2; exit 2;
}
files="$(jq -c '.files // {}' "$input" | gzip -n -9 | base64 | tr -d '\n')"

require_profile
for family in vayada-legacy-migration-oneoff-target vayada-legacy-migration-oneoff-source vayada-channex-handover-oneoff vayada-workos-user-resync-oneoff vayada-channex-message-backfill-oneoff; do
  [[ "$(aws_ ecs list-tasks --cluster "$cluster" --family "$family" --query 'length(taskArns)' --output text)" == 0 ]] || {
    echo "A one-off migration task is still running. Inspect it before starting another." >&2; exit 1;
  }
done
service="$(aws_ ecs describe-services --cluster vayada-backend-cluster --services vayada-next-api-service --query 'services[0]' --output json)"
next_api="$(aws_ ecs describe-task-definition --task-definition "$(jq -r .taskDefinition <<<"$service")" --query taskDefinition --output json)"
media="$(jq -c '[.containerDefinitions[] | select(.name == "vayada-next-api") | .environment[]
  | select(.name == "PLATFORM_MEDIA_BUCKET" or .name == "PLATFORM_MEDIA_CDN_BASE_URL")]
  + [{name: "LEGACY_PMS_MEDIA_BUCKET", value: "vayada-uploads-prod"},
     {name: "LEGACY_MEDIA_BUCKET_ALLOWLIST", value: "vayada-uploads-prod,vayada-creator-marketplace-images"}]' <<<"$next_api")"
[[ "$(jq length <<<"$media")" == 4 ]] || { echo "next-api does not expose the platform media settings." >&2; exit 1; }
definition="$(jq -cn --arg kind "$kind" --arg command "$command" --arg args "$args" --arg files "$files" --argjson media "$media" \
  --rawfile ca "$root/rehearsal/rds-ca-rsa2048-g1.pem" --rawfile tls "$root/scripts/legacy-migration-tls.cjs" \
  --arg source_host "$source_host" --arg source_user "$source_user" \
  --arg image "${account}.dkr.ecr.${region}.amazonaws.com/vayada-next-api@${pair#* }" --arg account "$account" --arg region "$region" \
  --rawfile code "$root/scripts/legacy-migration-oneoff.mjs" '
  def ssm($name): "arn:aws:ssm:\($region):\($account):parameter/vayada/prod/\($name)";
  {family: "vayada-legacy-migration-oneoff-\($kind)", networkMode: "awsvpc", requiresCompatibilities: ["FARGATE"],
   cpu: "1024", memory: "4096", executionRoleArn: "arn:aws:iam::\($account):role/ecsTaskExecutionRole",
   containerDefinitions: [{name: "vayada-legacy-migration-oneoff", image: $image, essential: true,
     entryPoint: ["node", "--input-type=module", "--eval"], command: [$code, $kind],
     environment: ([{name: "AWS_REGION", value: $region}, {name: "LEGACY_MIGRATION_COMMAND", value: $command},
       {name: "LEGACY_MIGRATION_ARGS", value: $args}, {name: "LEGACY_MIGRATION_FILES", value: $files},
       {name: "VAYADA_DB_RDS_CA_BUNDLE", value: $ca}, {name: "LEGACY_MIGRATION_TLS_PRELOAD", value: $tls}]
       + (if $kind == "source" then $media + [{name: "LEGACY_MIGRATION_SOURCE_HOST", value: $source_host},
           {name: "LEGACY_MIGRATION_SOURCE_USER", value: $source_user}] else [] end)),
     secrets: ([{name: "TARGET_DATABASE_URL", valueFrom: ssm("target-database-url")}]
       + (if $kind == "source" then [("auth", "booking", "marketplace", "pms")
           | {name: "\(ascii_upcase)_SOURCE_DATABASE_URL", valueFrom: ssm("legacy-migration-source-\(.)-url")}] else [] end)),
     logConfiguration: {logDriver: "awslogs", options: {"awslogs-group": "/ecs/vayada-next-api",
       "awslogs-region": $region, "awslogs-stream-prefix": "legacy-migration-oneoff"}}}]}
  + (if $kind == "source" then {taskRoleArn: "arn:aws:iam::\($account):role/vayada-next-api-media-task-role"} else {} end)')"
run_oneoff "$definition" "$(jq -c .networkConfiguration <<<"$service")" \
  "${evidence}/oneoff-${command//:/-}-${run_id}-$(date -u +%Y%m%dT%H%M%SZ).log"
exit "$task_exit_code"
