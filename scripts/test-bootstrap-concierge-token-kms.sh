#!/usr/bin/env bash
# Offline checks for scripts/bootstrap-concierge-token-kms.sh with a mocked aws CLI.
set -euo pipefail

test_dir="$(mktemp -d /tmp/vayada-concierge-kms-test.XXXXXX)"
case "${test_dir}" in /tmp/vayada-concierge-kms-test.*) ;; *) exit 1 ;; esac
trap 'rm -rf "${test_dir}"' EXIT
export MOCK_DIR="${test_dir}/mock" MOCK_LOG="${test_dir}/commands.log" TMPDIR="${test_dir}"
export MOCK_KEY_ID="11111111-2222-3333-4444-555555555555"
key_arn="arn:aws:kms:eu-west-1:269416271598:key/${MOCK_KEY_ID}"
policy_arn="arn:aws:iam::269416271598:policy/vayada-platform-concierge-token-kms-v1"
other_key="arn:aws:kms:eu-west-1:269416271598:key/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
script="scripts/bootstrap-concierge-token-kms.sh"
template="docs/concierge-token-kms-steady-state-policy.template.json"

# The policy template allows managing exactly one key and its alias: no key creation, no crypto.
jq --arg exact "arn:aws:kms:eu-west-1:269416271598:key/00000000-0000-0000-0000-000000000000" -e '
  ([.Statement[] | [.Resource] | flatten[] | select(startswith("arn:aws:kms:") and contains(":key/"))] | all(. == $exact))
  and ([.Statement[] | select(.Effect == "Allow") | [.Action] | flatten[]] | all(IN("kms:DescribeKey", "kms:GetKeyPolicy",
    "kms:PutKeyPolicy", "kms:GetKeyRotationStatus", "kms:EnableKeyRotation", "kms:ListResourceTags", "kms:TagResource",
    "kms:UntagResource", "kms:UpdateAlias", "kms:ListAliases")))
  and ([.Statement[] | select(.Resource == "*") | .Action] == ["kms:ListAliases"])
  and any(.Statement[]; .Effect == "Deny" and .Resource == $exact and ([.Action] | flatten | contains(["kms:DisableKey", "kms:ScheduleKeyDeletion"])))
' "${template}" >/dev/null || { echo "Steady policy template breaks the exact-key contract." >&2; exit 1; }

arg() { local name="$1"; shift; while [[ $# -gt 1 ]]; do [[ "$1" == "${name}" ]] && { printf '%s' "$2"; return; }; shift; done; return 1; }
aws() {
  printf '%s\n' "$*" >>"${MOCK_LOG}"
  case "$1 $2" in
    'configure get') echo eu-west-1 ;;
    'sts get-caller-identity') jq -cn --arg a "${MOCK_ACCOUNT:-269416271598}" '{Account:$a,Arn:("arn:aws:iam::"+$a+":user/admin")}' ;;
    'kms list-keys') [[ -f "${MOCK_DIR}/description" ]] && echo "${MOCK_KEY_ID}" || echo None ;;
    'kms describe-key')
      jq -cn --arg id "${MOCK_KEY_ID}" --arg description "$(cat "${MOCK_DIR}/description")" \
        '{KeyMetadata:{KeyId:$id,Arn:("arn:aws:kms:eu-west-1:269416271598:key/"+$id),AWSAccountId:"269416271598",KeyManager:"CUSTOMER",KeySpec:"SYMMETRIC_DEFAULT",KeyUsage:"ENCRYPT_DECRYPT",Enabled:true,KeyState:"Enabled",Description:$description}}' ;;
    'kms list-resource-tags')
      jq -cn '{Tags:[{TagKey:"Name",TagValue:"vayada-concierge-token-v1"},{TagKey:"Project",TagValue:"vayada"},{TagKey:"Environment",TagValue:"production"},{TagKey:"Purpose",TagValue:"concierge-channel-token"},{TagKey:"Version",TagValue:"v1"},{TagKey:"ManagedBy",TagValue:"terraform"}]}' ;;
    'kms create-key')
      arg --description "$@" >"${MOCK_DIR}/description"
      [[ "${MOCK_CREATE_CRASH:-}" != 1 ]] || return 1
      jq -cn --arg id "${MOCK_KEY_ID}" '{KeyMetadata:{KeyId:$id}}' ;;
    'kms enable-key-rotation') : ;;
    'kms get-key-rotation-status') echo True ;;
    'kms list-aliases') [[ -f "${MOCK_DIR}/alias" ]] && cat "${MOCK_DIR}/alias" || echo None ;;
    'kms create-alias') arg --target-key-id "$@" >"${MOCK_DIR}/alias" ;;
    'iam list-policies') [[ -f "${MOCK_DIR}/policy" ]] && echo "${policy_arn}" || echo None ;;
    'iam create-policy') path="$(arg --policy-document "$@")"; cp "${path#file://}" "${MOCK_DIR}/policy" ;;
    'iam get-policy') echo v1 ;;
    'iam get-policy-version') cat "${MOCK_DIR}/policy" ;;
    'iam attach-role-policy') arg --policy-arn "$@" >"${MOCK_DIR}/attached" ;;
    'iam list-attached-role-policies') [[ -f "${MOCK_DIR}/attached" ]] && cat "${MOCK_DIR}/attached" || echo None ;;
    'iam get-role-policy') cat "${MOCK_DIR}/plan-policy" ;;
    'iam put-role-policy') arg --policy-document "$@" >"${MOCK_DIR}/plan-policy" ;;
    'dynamodb put-item')
      owner="$(arg --item "$@" | jq -r .Owner.S)"
      if mkdir "${MOCK_DIR}/lease" 2>/dev/null; then printf '%s' "${owner}" >"${MOCK_DIR}/lease/owner"
      else [[ "$(cat "${MOCK_DIR}/lease/owner")" == "${owner}" ]] || return 1; fi ;;
    'dynamodb delete-item') rm -r "${MOCK_DIR}/lease" ;;
    *) echo "Unexpected aws call: $*" >&2; return 1 ;;
  esac
}
export policy_arn
export -f aws arg

fresh() {
  rm -rf "${MOCK_DIR}" && mkdir -p "${MOCK_DIR}"
  jq -cn --arg other "${other_key}" '{Version:"2012-10-17",Statement:[{Sid:"TerraformLock",Effect:"Allow",Action:"dynamodb:GetItem",Resource:"*"},{Sid:"ExactKeyMetadata",Effect:"Allow",Action:["kms:DescribeKey"],Resource:[$other]}]}' >"${MOCK_DIR}/plan-policy"
}
count() { grep -c "^$1 " "${MOCK_LOG}" || true; }
refuses() { if bash "${script}" "${version:-v1}" "$1" >/dev/null 2>&1; then echo "Bootstrap accepted $2." >&2; exit 1; fi; }

# A first run creates the key, alias and policies; a second run changes nothing.
fresh
state="${test_dir}/run.json"
output="$(bash "${script}" v1 "${state}")"
jq -e --arg id "${MOCK_KEY_ID}" '.phase=="complete" and .keyId==$id' "${state}" >/dev/null
[[ "$(count 'kms create-key')" == 1 && "$(count 'kms create-alias')" == 1 && "$(count 'iam create-policy')" == 1 && "$(count 'iam put-role-policy')" == 1 ]]
for tag in Name Project Environment Purpose Version ManagedBy; do grep -Fq "TagKey=${tag}," "${MOCK_LOG}"; done
grep -Fq "bootstrap=$(jq -r .bootstrapId "${state}")" "${MOCK_DIR}/description"
[[ "$(cat "${MOCK_DIR}/alias")" == "${MOCK_KEY_ID}" ]]
[[ "$(cat "${MOCK_DIR}/attached")" == "${policy_arn}" ]]
grep -Fq -- "--role-name vayada-github-actions-platform-deploy --policy-arn ${policy_arn}" "${MOCK_LOG}"
jq -e --arg arn "${key_arn}" --slurpfile template "${template}" '. == ($template[0] | walk(if . == "arn:aws:kms:eu-west-1:269416271598:key/00000000-0000-0000-0000-000000000000" then $arn else . end))' "${MOCK_DIR}/policy" >/dev/null
jq -e --arg arn "${key_arn}" --arg other "${other_key}" '(.Statement[] | select(.Sid=="ExactKeyMetadata") | .Resource) == [$other, $arn] and (.Statement[] | select(.Sid=="TerraformLock") | .Resource) == "*"' "${MOCK_DIR}/plan-policy" >/dev/null
[[ "${output}" == *"id = \"${MOCK_KEY_ID}\""* && "${output}" == *'to = aws_kms_alias.concierge_token_current'* ]]
[[ ! -e "${MOCK_DIR}/lease" ]] || { echo "Lease was not released." >&2; exit 1; }
bash "${script}" v1 "${state}" >/dev/null
[[ "$(count 'kms create-key')" == 1 && "$(count 'kms create-alias')" == 1 && "$(count 'iam create-policy')" == 1 && "$(count 'iam put-role-policy')" == 1 ]]
echo "first run created everything once; rerun changed nothing"

# A crash after CreateKey (no response saved) recovers the same key by its marker.
fresh
state="${test_dir}/crash.json"
MOCK_CREATE_CRASH=1 refuses "${state}" "a failed CreateKey"
jq -e '.phase=="creating" and (has("keyId") | not)' "${state}" >/dev/null
bash "${script}" v1 "${state}" >/dev/null
jq -e --arg id "${MOCK_KEY_ID}" '.phase=="complete" and .keyId==$id' "${state}" >/dev/null
[[ "$(count 'kms create-key')" == 2 ]] || { echo "Recovery created another key." >&2; exit 1; }
echo "crash after CreateKey recovered without a second key"

# Refusals: a key this state file doesn't own, an existing alias, a drifted policy, the wrong
# account, a held lease. None of them creates a key.
creates="$(count 'kms create-key')"
fresh; echo "Concierge channel token v1; bootstrap=someone-else" >"${MOCK_DIR}/description"
refuses "${test_dir}/unowned.json" "an unowned tagged key"
printf '%s\n' '{"schema":1,"version":"v1","account":"269416271598","region":"eu-west-1","bootstrapId":"mine","phase":"creating"}' >"${test_dir}/foreign.json"
refuses "${test_dir}/foreign.json" "recovering a key with another bootstrap marker"
fresh; echo "99999999-0000-0000-0000-000000000000" >"${MOCK_DIR}/alias"
refuses "${test_dir}/alias.json" "an existing alias"
[[ "$(count 'kms create-key')" == "${creates}" ]] || { echo "A refused run created a key." >&2; exit 1; }
fresh; echo '{"Version":"2012-10-17","Statement":[]}' >"${MOCK_DIR}/policy"
refuses "${test_dir}/drift.json" "a managed policy with another document"
[[ ! -e "${MOCK_DIR}/attached" ]] || { echo "A drifted policy was attached." >&2; exit 1; }
creates="$(count 'kms create-key')"
fresh; MOCK_ACCOUNT=111111111111 refuses "${test_dir}/account.json" "another account"
[[ ! -e "${test_dir}/account.json" ]]
fresh; mkdir "${MOCK_DIR}/lease"; printf 'other-session' >"${MOCK_DIR}/lease/owner"
refuses "${test_dir}/lease.json" "a held lease"
version=v2 refuses "${test_dir}/v2.json" "a v2 key"
[[ "$(count 'kms create-key')" == "${creates}" && ! -e "${test_dir}/v2.json" ]] || { echo "A refused run created a key." >&2; exit 1; }
fresh; echo '{"Version":"2012-10-17","Statement":[{"Sid":"Other","Effect":"Allow","Action":"s3:ListBucket","Resource":"*"}]}' >"${MOCK_DIR}/plan-policy"
refuses "${test_dir}/plan-policy.json" "a plan policy without ExactKeyMetadata"
jq -e '[.Statement[].Sid] == ["Other"]' "${MOCK_DIR}/plan-policy" >/dev/null || { echo "A plan policy without ExactKeyMetadata was rewritten." >&2; exit 1; }
echo "unowned key, alias, policy drift, account, lease, plan policy and v2 refusals passed"
