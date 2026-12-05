#!/usr/bin/env bash
set -euo pipefail

terraform() { printf '%s\n' "${MOCK_PLAN}"; }
export -f terraform
change() { jq -cn --arg type "$1" --arg name "$2" --argjson actions "$3" --argjson importing "${4:-null}" \
  '{address:"\($type).\($name)",type:$type,name:$name,change:({actions:$actions} + if $importing then {importing:$importing} else {} end)}'; }
plan() { jq -cs '{resource_changes:.}'; }
accept() { MOCK_PLAN="$1" bash scripts/guard-kms-key-creates.sh tfplan >/dev/null || { echo "Guard refused $2." >&2; exit 1; }; }
reject() { if MOCK_PLAN="$1" bash scripts/guard-kms-key-creates.sh tfplan >/dev/null 2>&1; then echo "Guard accepted $2." >&2; exit 1; fi; }

accept '{}' "a plan without changes"
accept "$(change aws_s3_bucket media '["create"]' | plan)" "an unrelated create"
accept "$(change aws_kms_key concierge_token '["no-op"]' | plan)" "a steady key"
accept "$({ change aws_kms_key concierge_token '["update"]' '{"id":"11111111-2222-3333-4444-555555555555"}'
  change aws_kms_alias concierge_token_current '["no-op"]' '{"id":"alias/vayada/prod/concierge-token-current"}'; } | plan)" "an imported key and alias"
reject "$(change aws_kms_key concierge_token '["create"]' | plan)" "a key create"
reject "$(change aws_kms_key concierge_token '["delete","create"]' | plan)" "a key replacement"
reject "$({ change aws_kms_key concierge_token '["update"]' '{"id":"x"}'; change aws_kms_alias concierge_token_current '["create"]'; } | plan)" "an alias create"
output="$(MOCK_PLAN="$({ change aws_kms_key a '["create"]'; change aws_kms_key b '["create"]'; } | plan)" bash scripts/guard-kms-key-creates.sh tfplan 2>&1 || true)"
[[ "${output}" == *"aws_kms_key.a,aws_kms_key.b"* ]] || { echo "Guard didn't name every create." >&2; exit 1; }

grep -Fq 'guard-kms-key-creates.sh tfplan' .github/workflows/tf-plan.yml
grep -Fq 'guard-kms-key-creates.sh tfplan' .github/workflows/tf-apply.yml
echo "KMS create guard: creates and replacements refused, imports and steady keys accepted"
