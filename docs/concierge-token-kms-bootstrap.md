# Concierge token KMS bootstrap (VAY-2539)

Concierge stores each connected Instagram account's Page token encrypted with its own KMS key
(`infra/concierge.tf`). The platform deploy role can't create KMS keys: it has no `kms:CreateKey`,
`kms:TagResource` or `kms:CreateAlias`, on purpose (see the KMS section of `environments.md`).
Platform #757 tried to create this key in Terraform and stopped every apply. So an AWS
administrator creates the key once with a script, and Terraform imports it.

The PR plan and the production apply both run `scripts/guard-kms-key-creates.sh`. Any plan that
would create a KMS key or alias fails in the PR plan, not after the merge.

## The one admin step

Who can run it: an AWS administrator in account `269416271598`, for example the `vayada` profile
(IAM user in the `AdministratorAccess` group). The GitHub deploy and plan roles can't. It needs no
Terraform login and no production `TF_VAR_*` values. Run it when no platform Terraform Apply is
running, because it adds the key to the plan role's policy, which Terraform also writes.

```bash
cd vayada-platform    # the PR branch, or main once merged
for v in $(env | grep -o '^AWS_[A-Z_]*'); do unset $v; done
aws sts get-caller-identity --profile vayada    # must show account 269416271598
mkdir -p ~/.vayada-operator-state
AWS_PROFILE=vayada ./scripts/bootstrap-concierge-token-kms.sh v1 ~/.vayada-operator-state/concierge-token-kms-v1.json
```

If it stops partway, fix the reported cause and run the same command with the same state file.
It finds the key it created by the `bootstrap=<id>` marker in the key description and never creates
a second one. It refuses to continue if a Concierge-tagged key or the alias exists that its state
file doesn't own.

What it does:

1. Takes a one-hour lease in `vayada-terraform-lock` (one run at a time).
2. Creates the symmetric key `Concierge channel token v1; bootstrap=<id>` with the six Terraform
   tags (`Purpose=concierge-channel-token`), turns on yearly rotation and creates
   `alias/vayada/prod/concierge-token-current`.
3. Installs `docs/concierge-token-kms-steady-state-policy.template.json`, with this key's exact ARN,
   as the customer-managed policy `vayada-platform-concierge-token-kms-v1` and attaches it to
   `vayada-github-actions-platform-deploy`. The deploy role's inline policies are at the AWS size
   limit, so this is a managed policy, like `vayada-platform-finance-bank-transfer-kms-v1`. It lets
   the deploy role manage only this key and alias: no key creation and no encrypt or decrypt. It
   denies disabling the key, turning off rotation and scheduling deletion.
4. Adds the key ARN to the `ExactKeyMetadata` list of the plan role's `vayada-platform-plan`
   policy, so PR plans can read the key. `infra/platform_writer_boundary.tf` builds the same list,
   so the next apply leaves it as it is.
5. Prints the key id and the two `import {}` blocks for `infra/concierge.tf`.

Admin permissions it uses:

- `sts:GetCallerIdentity`
- `kms:ListKeys`, `DescribeKey`, `ListResourceTags`, `CreateKey`, `TagResource`, `EnableKeyRotation`,
  `GetKeyRotationStatus`, `ListAliases`, `CreateAlias`
- `iam:ListPolicies`, `CreatePolicy`, `GetPolicy`, `GetPolicyVersion`, and `AttachRolePolicy` and
  `ListAttachedRolePolicies` on the deploy role
- `iam:GetRolePolicy` and `PutRolePolicy` on the plan role
- `dynamodb:PutItem` and `DeleteItem` on `vayada-terraform-lock`

## After the script

Paste the printed `import {}` blocks into `infra/concierge.tf` in a PR. Its plan imports the key and
the alias and updates the key policy in place (the bootstrap created the key with the default
policy; Terraform sets the reviewed one, which denies cryptographic use to everyone but next-api's
task role). It also creates next-api's `concierge-token-kms-access` task-role policy. The apply
needs nothing beyond the managed policy above. Until next-api is configured (Meta app secret,
login configuration id, hotel list), its task definition doesn't change.

Nothing in this lane holds secrets: the state file has the key id and ARN only.
