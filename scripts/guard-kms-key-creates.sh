#!/usr/bin/env bash
# The platform deploy role can't create KMS keys or aliases (no kms:CreateKey, kms:TagResource or
# kms:CreateAlias; docs/environments.md, KMS). A plan that would create one fails here, in the PR
# plan, instead of in the production apply after merge (platform #757). New keys come from an
# administrator bootstrap and are imported, e.g. docs/concierge-token-kms-bootstrap.md.
set -euo pipefail

plan_file="${1:?usage: guard-kms-key-creates.sh <tfplan>}"
creates="$(terraform show -json "${plan_file}" | jq -r '
  .resource_changes[]? | select((.type=="aws_kms_key" or .type=="aws_kms_alias") and (.change.actions | index("create"))) | .address')"
if [[ -n "${creates}" ]]; then
  echo "::error::Terraform would create KMS resources the deploy role can't create: $(paste -sd ',' - <<<"${creates}"). Create them with an administrator bootstrap and import them (docs/concierge-token-kms-bootstrap.md)." >&2
  exit 1
fi
echo "No KMS key or alias creates."
