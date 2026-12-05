#!/usr/bin/env bash
# VAY-2539: creates Concierge's token KMS key, run once by an AWS administrator. The platform deploy
# role can't create KMS keys (no kms:CreateKey or kms:TagResource; docs/environments.md, KMS), so
# Terraform imports this key and its alias instead (import blocks in infra/concierge.tf).
# Runbook: docs/concierge-token-kms-bootstrap.md. After a failure, run it again with the same state
# file: it finds the key it created by the bootstrap marker in the description and never makes a
# second one.
set -euo pipefail
umask 077

usage="usage: bootstrap-concierge-token-kms.sh v1 <state-file>"
version="${1:?${usage}}"
state_file="${2:?${usage}}"
[[ "${version}" == v1 ]] || { echo "Only v1: a new key version needs its own reviewed rotation lane." >&2; exit 2; }
[[ "${state_file}" = /* && ! -L "${state_file}" ]] || { echo "State file must be an absolute, non-symlink path." >&2; exit 2; }
for command_name in aws jq mktemp uuidgen; do command -v "${command_name}" >/dev/null || { echo "Missing ${command_name}." >&2; exit 2; }; done

account="269416271598"
region="eu-west-1"
deploy_role="vayada-github-actions-platform-deploy"
plan_role="vayada-github-actions-platform-plan"
plan_policy="vayada-platform-plan"
policy_name="vayada-platform-concierge-token-kms-${version}"
policy_arn="arn:aws:iam::${account}:policy/${policy_name}"
alias_name="alias/vayada/prod/concierge-token-current"
description_prefix="Concierge channel token ${version}"
placeholder="arn:aws:kms:${region}:${account}:key/00000000-0000-0000-0000-000000000000"
template="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/docs/concierge-token-kms-steady-state-policy.template.json"
expected_tags="$(jq -cn --arg v "${version}" '{Name:("vayada-concierge-token-"+$v),Project:"vayada",Environment:"production",Purpose:"concierge-channel-token",Version:$v,ManagedBy:"terraform"}')"

configured_region="${AWS_REGION:-${AWS_DEFAULT_REGION:-$(aws configure get region 2>/dev/null || true)}}"
[[ -z "${configured_region}" || "${configured_region}" == "${region}" ]] || { echo "Configured AWS region must be ${region}." >&2; exit 1; }
identity="$(aws sts get-caller-identity --region "${region}" --output json)"
[[ "$(jq -r .Account <<<"${identity}")" == "${account}" ]] || { echo "AWS account must be ${account}." >&2; exit 1; }

save_state() {
  local temporary
  temporary="$(mktemp "${state_file}.tmp.XXXXXX")"
  printf '%s\n' "$1" >"${temporary}"
  mv "${temporary}" "${state_file}"
}
alias_target() {
  local target
  target="$(aws kms list-aliases --region "${region}" --query "Aliases[?AliasName=='${alias_name}'].TargetKeyId | [0]" --output text)" || { echo "Alias lookup failed." >&2; return 1; }
  [[ "${target}" == None ]] && target=""
  printf '%s' "${target}"
}
# Customer keys carrying exactly the six tags this script sets: "<key id>\t<description>" lines.
matching_keys() {
  local candidate keys metadata tag_map
  keys="$(aws kms list-keys --region "${region}" --query 'Keys[].KeyId' --output text)" || return 1
  for candidate in ${keys}; do
    [[ "${candidate}" == None ]] && continue
    metadata="$(aws kms describe-key --region "${region}" --key-id "${candidate}" --output json)" || return 1
    [[ "$(jq -er .KeyMetadata.KeyManager <<<"${metadata}")" == CUSTOMER ]] || continue
    tag_map="$(aws kms list-resource-tags --region "${region}" --key-id "${candidate}" --output json | jq -Sce '.Tags | map({key:.TagKey,value:.TagValue}) | from_entries')" || return 1
    [[ "${tag_map}" == "$(jq -Sc . <<<"${expected_tags}")" ]] || continue
    printf '%s\t%s\n' "${candidate}" "$(jq -er .KeyMetadata.Description <<<"${metadata}")"
  done
}

if [[ -e "${state_file}" ]]; then
  [[ -f "${state_file}" ]] || { echo "State path is not a regular file." >&2; exit 1; }
  state="$(jq -c . "${state_file}")"
  jq -e --arg v "${version}" --arg a "${account}" --arg r "${region}" '.schema==1 and .version==$v and .account==$a and .region==$r and (.bootstrapId|type=="string")' <<<"${state}" >/dev/null || { echo "State file contract mismatch." >&2; exit 1; }
else
  state="$(jq -cn --arg v "${version}" --arg a "${account}" --arg r "${region}" --arg b "$(date -u +%Y%m%dT%H%M%SZ)-$$-${RANDOM}" '{schema:1,version:$v,account:$a,region:$r,bootstrapId:$b,phase:"unlocked"}')"
  save_state "${state}"
fi
bootstrap_id="$(jq -r .bootstrapId <<<"${state}")"

# One run at a time: a one-hour lease in the Terraform lock table, released on exit.
lock_id="concierge-token-kms/${account}/${region}/${version}"
session_id="${bootstrap_id}:$(uuidgen)"
hold_lock() {
  local now
  now="$(date +%s)"
  aws dynamodb put-item --region "${region}" --table-name vayada-terraform-lock \
    --item "$(jq -cn --arg id "${lock_id}" --arg owner "${session_id}" --arg expiry "$((now + 3600))" '{LockID:{S:$id},Owner:{S:$owner},LeaseUntil:{N:$expiry}}')" \
    --condition-expression 'attribute_not_exists(LockID) OR #owner = :owner OR LeaseUntil < :now' --expression-attribute-names '{"#owner":"Owner"}' \
    --expression-attribute-values "$(jq -cn --arg owner "${session_id}" --arg now "${now}" '{":owner":{S:$owner},":now":{N:$now}}')" >/dev/null
}
release_lock() {
  local status=$?
  trap - EXIT
  aws dynamodb delete-item --region "${region}" --table-name vayada-terraform-lock --key "$(jq -cn --arg id "${lock_id}" '{LockID:{S:$id}}')" \
    --condition-expression '#owner = :owner' --expression-attribute-names '{"#owner":"Owner"}' \
    --expression-attribute-values "$(jq -cn --arg owner "${session_id}" '{":owner":{S:$owner}}')" >/dev/null || { echo "Bootstrap lease release failed; wait for expiry." >&2; [[ "${status}" -ne 0 ]] || status=1; }
  exit "${status}"
}
hold_lock || { echo "Another Concierge KMS bootstrap lease is active." >&2; exit 1; }
trap release_lock EXIT

# 1. Nothing may exist yet that this run didn't make.
if [[ "$(jq -r .phase <<<"${state}")" == unlocked ]]; then
  matches="$(matching_keys)" || { echo "Key discovery failed; refusing CreateKey." >&2; exit 1; }
  [[ -z "${matches}" ]] || { echo "Refusing: a ${version} Concierge key this state file doesn't own already exists." >&2; exit 1; }
  existing_alias="$(alias_target)" || exit 1
  [[ -z "${existing_alias}" ]] || { echo "Refusing: ${alias_name} already exists." >&2; exit 1; }
  state="$(jq -c '.phase="planned"' <<<"${state}")"
  save_state "${state}"
fi

# 2. Create the key once; after a crash mid-create, recover it by its bootstrap marker.
response_file="${state_file}.create.json"
key_id="$(jq -r '.keyId // empty' <<<"${state}")"
if [[ -z "${key_id}" && "$(jq -r .phase <<<"${state}")" == creating ]]; then
  key_id="$(jq -r '.KeyMetadata.KeyId // empty' "${response_file}" 2>/dev/null || true)"
  if [[ -z "${key_id}" ]]; then
    matches="$(matching_keys)" || { echo "Recovery key discovery failed." >&2; exit 1; }
    recovered="$(awk -F '\t' -v marker="bootstrap=${bootstrap_id}" 'index($2, marker) { print $1 }' <<<"${matches}")"
    [[ -n "${recovered}" && "$(wc -l <<<"${recovered}" | tr -d ' ')" == 1 ]] || { echo "Creation outcome is ambiguous; retry later and never create another key." >&2; exit 1; }
    key_id="${recovered}"
  fi
fi
if [[ -z "${key_id}" ]]; then
  [[ "$(jq -r .phase <<<"${state}")" == planned ]] || { echo "State has no recoverable key ID." >&2; exit 1; }
  matches="$(matching_keys)" || { echo "Race-check key discovery failed." >&2; exit 1; }
  existing_alias="$(alias_target)" || exit 1
  [[ -z "${matches}" && -z "${existing_alias}" ]] || { echo "Key or alias state changed after preflight." >&2; exit 1; }
  hold_lock || { echo "Bootstrap lease was lost before CreateKey." >&2; exit 1; }
  state="$(jq -c '.phase="creating"' <<<"${state}")"
  save_state "${state}"
  [[ ! -e "${response_file}" && ! -L "${response_file}" ]] || { echo "Refusing an existing create response path." >&2; exit 1; }
  aws kms create-key --region "${region}" --key-spec SYMMETRIC_DEFAULT --key-usage ENCRYPT_DECRYPT \
    --description "${description_prefix}; bootstrap=${bootstrap_id}" \
    --tags "TagKey=Name,TagValue=vayada-concierge-token-${version}" TagKey=Project,TagValue=vayada TagKey=Environment,TagValue=production \
    TagKey=Purpose,TagValue=concierge-channel-token "TagKey=Version,TagValue=${version}" TagKey=ManagedBy,TagValue=terraform \
    --output json >"${response_file}"
  key_id="$(jq -er .KeyMetadata.KeyId "${response_file}")"
fi
metadata="$(aws kms describe-key --region "${region}" --key-id "${key_id}" --output json)"
key_arn="$(jq -er .KeyMetadata.Arn <<<"${metadata}")"
state="$(jq -c --arg id "${key_id}" --arg arn "${key_arn}" '.keyId=$id | .keyArn=$arn | .phase=(if .phase=="complete" then .phase else "created" end)' <<<"${state}")"
save_state "${state}"
[[ ! -f "${response_file}" ]] || unlink "${response_file}"

jq -e --arg id "${key_id}" --arg arn "${key_arn}" --arg account "${account}" --arg region "${region}" --arg description "${description_prefix}; bootstrap=${bootstrap_id}" '
  .KeyMetadata | .KeyId==$id and .Arn==$arn and .AWSAccountId==$account and .KeyManager=="CUSTOMER" and
  .KeySpec=="SYMMETRIC_DEFAULT" and .KeyUsage=="ENCRYPT_DECRYPT" and .Enabled==true and .KeyState=="Enabled" and
  .Description==$description and ($arn == "arn:aws:kms:"+$region+":"+$account+":key/"+$id)' <<<"${metadata}" >/dev/null || { echo "Key metadata differs from the bootstrap contract." >&2; exit 1; }
aws kms list-resource-tags --region "${region}" --key-id "${key_id}" --output json |
  jq -e --argjson expected "${expected_tags}" '(.Tags | map({key:.TagKey,value:.TagValue}) | from_entries) == $expected' >/dev/null || { echo "Key must have exactly the six reviewed tags." >&2; exit 1; }

# 3. Yearly rotation (Terraform: rotation_period_in_days = 365) and the current alias.
aws kms enable-key-rotation --region "${region}" --key-id "${key_id}"
[[ "$(aws kms get-key-rotation-status --region "${region}" --key-id "${key_id}" --query KeyRotationEnabled --output text)" == True ]] || { echo "Key rotation is not enabled." >&2; exit 1; }
current="$(alias_target)"
if [[ -z "${current}" ]]; then aws kms create-alias --region "${region}" --alias-name "${alias_name}" --target-key-id "${key_id}"; current="$(alias_target)"; fi
[[ "${current}" == "${key_id}" ]] || { echo "${alias_name} targets another key." >&2; exit 1; }

# 4. The deploy role manages exactly this key and alias. Its inline policies are at the aggregate
# size limit, so this is a customer-managed policy, like vayada-platform-finance-bank-transfer-kms-v1.
policy_file="${state_file}.policy.json"
[[ ! -L "${policy_file}" ]] || { echo "Policy output must not be a symlink." >&2; exit 1; }
jq --arg arn "${key_arn}" --arg placeholder "${placeholder}" 'walk(if . == $placeholder then $arn else . end)' "${template}" >"${policy_file}"
grep -Fq "${key_arn}" "${policy_file}" && ! grep -Fq '00000000-0000-0000-0000-000000000000' "${policy_file}" || { echo "Exact-ARN policy rendering failed." >&2; exit 1; }
if [[ "$(aws iam list-policies --scope Local --query "Policies[?PolicyName=='${policy_name}'].Arn | [0]" --output text)" != "${policy_arn}" ]]; then
  aws iam create-policy --policy-name "${policy_name}" --policy-document "file://${policy_file}" \
    --description "VAY-2539 exact Concierge token key management; no key creation or cryptographic access" >/dev/null
fi
default_version="$(aws iam get-policy --policy-arn "${policy_arn}" --query Policy.DefaultVersionId --output text)"
installed="$(aws iam get-policy-version --policy-arn "${policy_arn}" --version-id "${default_version}" --query PolicyVersion.Document --output json)"
[[ "$(jq -Sc . <<<"${installed}")" == "$(jq -Sc . "${policy_file}")" ]] || { echo "${policy_name} exists with another document; review it by hand." >&2; exit 1; }
aws iam attach-role-policy --role-name "${deploy_role}" --policy-arn "${policy_arn}"
[[ "$(aws iam list-attached-role-policies --role-name "${deploy_role}" --query "AttachedPolicies[?PolicyArn=='${policy_arn}'].PolicyArn | [0]" --output text)" == "${policy_arn}" ]] || { echo "${policy_name} is not attached to ${deploy_role}." >&2; exit 1; }

# 5. PR plans read the key: add it to the plan role's exact key list. Terraform keeps the same list
# (platform_writer_boundary.tf), so the next apply leaves it as it is.
plan_document="$(aws iam get-role-policy --role-name "${plan_role}" --policy-name "${plan_policy}" --query PolicyDocument --output json)"
jq -e '[.Statement[] | select(.Sid=="ExactKeyMetadata")] | length == 1' <<<"${plan_document}" >/dev/null || { echo "${plan_policy} has no single ExactKeyMetadata statement." >&2; exit 1; }
with_key() { jq -Sc --arg arn "${key_arn}" '(.Statement[] | select(.Sid=="ExactKeyMetadata") | .Resource) |= ([.] | flatten | if index($arn) then . else . + [$arn] end)'; }
wanted="$(with_key <<<"${plan_document}")"
if [[ "${wanted}" != "$(jq -Sc . <<<"${plan_document}")" ]]; then
  aws iam put-role-policy --role-name "${plan_role}" --policy-name "${plan_policy}" --policy-document "${wanted}"
fi
[[ "$(aws iam get-role-policy --role-name "${plan_role}" --policy-name "${plan_policy}" --query PolicyDocument --output json | jq -Sc .)" == "${wanted}" ]] || { echo "${plan_policy} changed while it was updated; run again." >&2; exit 1; }

state="$(jq -c '.phase="complete"' <<<"${state}")"
save_state "${state}"
cat <<EOF
Concierge token KMS ${version} ready.
Key: ${key_id}
Alias: ${alias_name}
Deploy-role policy: ${policy_name}
State: ${state_file}

Import blocks for infra/concierge.tf:
import {
  to = aws_kms_key.concierge_token["${version}"]
  id = "${key_id}"
}

import {
  to = aws_kms_alias.concierge_token_current
  id = "${alias_name}"
}
EOF
