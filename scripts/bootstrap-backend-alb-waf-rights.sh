#!/usr/bin/env bash
# VAY-2629: gives Terraform the rights for the backend load balancer's WAF (infra/waf.tf). Run once by
# an AWS administrator before the change that adds infra/waf.tf is merged; running it again changes
# nothing. The GitHub deploy and plan roles can't do either step themselves.
#   1. Deploy role: attaches vayada-platform-backend-alb-waf (wafv2 on the web ACL vayada-backend-alb
#      and the load balancer vayada-backend-alb, nothing else). elasticloadbalancing:SetWebAcl, which
#      associating a web ACL also needs, is already in vayada-platform-deploy-policy.
#      wafv2:GetWebACLForResource (Terraform's read of the association) is checked against
#      regional/webacl/*/*, not the web ACL's own ARN, so it has its own statement (policy v2; #796's
#      apply failed reading the association without it).
#   2. Plan role: adds the three WAF reads that PR plans need once the web ACL exists to its
#      vayada-platform-plan policy. Terraform writes the same list (infra/platform_plan_policy.json.tftpl),
#      so the apply then sees no change there; the deploy role has no iam:PutRolePolicy on the plan role.
# Check before merging: a fresh PR plan shows "2 to add, 0 to change, 0 to destroy".
set -euo pipefail
umask 077
for command_name in aws jq; do command -v "${command_name}" >/dev/null || { echo "Missing ${command_name}." >&2; exit 2; }; done

account="269416271598"
deploy_role="vayada-github-actions-platform-deploy"
plan_role="vayada-github-actions-platform-plan"
plan_policy="vayada-platform-plan"
policy_name="vayada-platform-backend-alb-waf"
policy_arn="arn:aws:iam::${account}:policy/${policy_name}"
plan_reads='["wafv2:GetWebACL","wafv2:GetWebACLForResource","wafv2:ListTagsForResource"]'

[[ "$(aws sts get-caller-identity --query Account --output text)" == "${account}" ]] || { echo "AWS account must be ${account}." >&2; exit 1; }

policy_document="$(jq -Sc . <<'EOF'
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "BackendAlbWebAcl",
      "Effect": "Allow",
      "Action": [
        "wafv2:CreateWebACL",
        "wafv2:GetWebACL",
        "wafv2:UpdateWebACL",
        "wafv2:DeleteWebACL",
        "wafv2:ListTagsForResource",
        "wafv2:AssociateWebACL",
        "wafv2:DisassociateWebACL",
        "wafv2:GetWebACLForResource"
      ],
      "Resource": [
        "arn:aws:wafv2:eu-west-1:269416271598:regional/webacl/vayada-backend-alb/*",
        "arn:aws:elasticloadbalancing:eu-west-1:269416271598:loadbalancer/app/vayada-backend-alb/*"
      ]
    },
    {
      "Sid": "BackendAlbWebAclLookup",
      "Effect": "Allow",
      "Action": [
        "wafv2:GetWebACLForResource"
      ],
      "Resource": [
        "arn:aws:wafv2:eu-west-1:269416271598:regional/webacl/*/*"
      ]
    }
  ]
}
EOF
)"

# 1. The deploy role's WAF rights.
if ! aws iam get-policy --policy-arn "${policy_arn}" >/dev/null 2>&1; then
  aws iam create-policy --policy-name "${policy_name}" --policy-document "${policy_document}" \
    --description "VAY-2629 WAF web ACL vayada-backend-alb on the backend load balancer only" >/dev/null
fi
default_version="$(aws iam get-policy --policy-arn "${policy_arn}" --query Policy.DefaultVersionId --output text)"
installed="$(aws iam get-policy-version --policy-arn "${policy_arn}" --version-id "${default_version}" --query PolicyVersion.Document --output json)"
[[ "$(jq -Sc . <<<"${installed}")" == "${policy_document}" ]] || { echo "${policy_name} exists with another document; review it by hand." >&2; exit 1; }
aws iam attach-role-policy --role-name "${deploy_role}" --policy-arn "${policy_arn}"
[[ "$(aws iam list-attached-role-policies --role-name "${deploy_role}" --query "AttachedPolicies[?PolicyArn=='${policy_arn}'].PolicyArn | [0]" --output text)" == "${policy_arn}" ]] || { echo "${policy_name} is not attached to ${deploy_role}." >&2; exit 1; }

# 2. The plan role's WAF reads, at the end of its ProviderInventory statement (as in the template).
plan_document="$(aws iam get-role-policy --role-name "${plan_role}" --policy-name "${plan_policy}" --query PolicyDocument --output json)"
jq -e '[.Statement[] | select(.Sid=="ProviderInventory")] | length == 1' <<<"${plan_document}" >/dev/null || { echo "${plan_policy} has no single ProviderInventory statement." >&2; exit 1; }
wanted="$(jq -Sc --argjson reads "${plan_reads}" '(.Statement[] | select(.Sid=="ProviderInventory") | .Action) |= ([.] | flatten | . + ($reads - .))' <<<"${plan_document}")"
if [[ "${wanted}" != "$(jq -Sc . <<<"${plan_document}")" ]]; then
  aws iam put-role-policy --role-name "${plan_role}" --policy-name "${plan_policy}" --policy-document "${wanted}"
fi
[[ "$(aws iam get-role-policy --role-name "${plan_role}" --policy-name "${plan_policy}" --query PolicyDocument --output json | jq -Sc .)" == "${wanted}" ]] || { echo "${plan_policy} changed while it was updated; run again." >&2; exit 1; }

echo "Backend load balancer WAF rights ready: ${policy_name} attached to ${deploy_role}; WAF reads in ${plan_policy}."
