# Environments

How production is provisioned, deployed, and operated from this repository.

## Ownership boundary

This repository owns everything after an image is published to ECR:

| Concern                                         | Owner                                                                                         |
| ----------------------------------------------- | --------------------------------------------------------------------------------------------- |
| Application code, Docker builds, migrations     | `vayada` (app repo)                                                                           |
| ECR repository creation                         | `vayada-platform` (this repo)                                                                 |
| ECS task definition updates and service deploys | `vayada-platform` CI                                                                          |
| Production secrets and SSM parameters           | `vayada-platform` (`infra/ssm.tf`)                                                            |
| DNS, TLS certificates, load balancer config     | `vayada-platform` (`infra/route53.tf`, `infra/cloudflare.tf`, `infra/acm.tf`, `infra/alb.tf`) |
| CloudWatch log groups                           | `vayada-platform` (`infra/cloudwatch.tf`)                                                     |

## Production environment

### Infrastructure

All AWS resources are managed with Terraform in `infra/`. State is stored in S3:

```
bucket: vayada-terraform-state
key:    platform/terraform.tfstate
region: eu-west-1
```

Lock table: `vayada-terraform-lock` (DynamoDB).

### Services

| Service               | ECR repository                       | ECS service                          | Domain                     |
| --------------------- | ------------------------------------ | ------------------------------------ | -------------------------- |
| Next TypeScript API   | `vayada-next-api`                    | `vayada-next-api-service`            | `next-api.vayada.com`      |
| Legacy Booking API    | `vayada-booking-backend`             | `vayada-booking-backend-service`     | `booking-api.vayada.com`   |
| Booking Web           | `vayada-booking-frontend`            | `vayada-booking-frontend-service`    | `*.booking.vayada.com`     |
| Booking Admin         | `vayada-booking-admin-frontend`      | `vayada-booking-admin-service`       | `admin.booking.vayada.com` |
| Legacy PMS API        | `vayada-pms-backend`                 | `vayada-pms-backend-service`         | `pms-api.vayada.com`       |
| PMS Web               | `vayada-pms-frontend`                | `vayada-pms-frontend-service`        | `pms.vayada.com`           |
| Next PMS Web          | `vayada-next-pms-frontend`           | `vayada-next-pms-frontend-service`   | `next-pms.vayada.com`      |
| Landing               | `vayada-landing`                     | App Runner                           | (App Runner auto-deploy)   |

The old Python Marketplace API and its admin build were retired in VAY-2259: `api.vayada.com` answers 410, `admin.vayada.com` and `app.vayada.com` redirect to `next-admin.vayada.com` and Booking Admin, and their ECS services are gone.

All ECS services run on `vayada-backend-cluster` (Fargate) in `eu-west-1`, fronted by `vayada-backend-alb`. Public `vayada.com` DNS is authoritative in Cloudflare; Route 53 records remain for AWS-side aliases and certificate validation where used. Cloudflare DNS management is gated by `enable_cloudflare_dns`; only enable it after `TF_VAR_CLOUDFLARE_API_TOKEN` is a valid DNS edit token for the `vayada.com` zone.

Hotel websites (VAY-2422) are not on AWS: each `<slug>.site.vayada.com` is a DNS-only CNAME (`cloudflare_record.hotel_site` in `infra/cloudflare.tf`) to that hotel's Cloudflare Pages project, `vayada-site-<slug>.pages.dev`. The vayada repo's Deploy Hotel Sites workflow creates the project, attaches the address and publishes the files with a Pages-only token; this repo's token can't reach Pages.

### Connecting a hotel's own booking domain

A hotel on the new system can use its own domain for its booking page (VAY-2568). Checklist:

1. Confirm the hotel owns the domain, then list it in `infra/booking_custom_domains.auto.tfvars.json` with the hotel's property id and a free priority from 60 to 98 (see `infra/booking_custom_domains.tf`). Merge and apply.
2. The hotel connects the domain in Booking Admin. It shows "Connected" once the CNAME, the certificate and this route are all in place.
3. Add `https://<domain>/*` to the website restrictions of the Google Maps browser key that booking-web is built with (`NEXT_PUBLIC_GOOGLE_MAPS_API_KEY`), in Google Cloud console › APIs & Services › Credentials. Saving replaces the whole list, so keep every entry that is already there. Without this, Google refuses the key on the hotel's domain (`RefererNotAllowedMapError` in the browser console), and every map on the hotel's booking page turns into "The map couldn't load right now." about 20 seconds after it first draws (VAY-2589). To check, open a room's details on the hotel's domain, press "Show map", and confirm the map is still there a minute later.
4. Redirect the hotel's old hosts to the new domain only after it shows "Connected" (`next_booking_host_redirects`). Lift a hotel's pause hosts all together.

To drop a domain, remove it in Booking Admin first, then take it out of the list and out of the Maps key.

### Parallel next-stack hostname freeze

Next-stack rollout is parallel validation, not a production hostname cutover.
The existing production hostnames intentionally keep their current routing until
a separate cutover ticket says otherwise:

| Hostname | Current routing owner |
| --- | --- |
| `vayada.com` | Existing public site routing |
| `www.vayada.com` | 301 to `https://vayada.com` with path and query, at the load balancer (DNS-only CNAME to `vayada-backend-alb`), VAY-2669 |
| `app.vayada.com` | 302 to Booking Admin (`/setup*` → `/setup`, else `/login`), VAY-2259 |
| `api.vayada.com` | 410 at the load balancer (retired Marketplace API), VAY-2259 |
| `booking-api.vayada.com` | Legacy Booking API; its POST/DELETE `/admin/settings/custom-domain` answer 409 at the load balancer (old Booking Admin can't change domains), VAY-2579 |
| Hotels' own domains (Cloudflare for SaaS, CNAME to `custom.booking.vayada.com`) | Old-system hotels: `legacy_booking_custom_domains` (90-98) → existing Booking Web; every other domain: the catch-all (99) → Next Booking Web, which shows the hotel whose domain is verified in Booking Admin, or "domain not configured"; no per-domain rule, VAY-2579 |
| `booking.vayada.com` and `*.booking.vayada.com` | Existing Booking Web |
| `admin.booking.vayada.com` | Existing Booking Admin |
| `pms-api.vayada.com` | Legacy PMS API |
| `pms.vayada.com` | Existing PMS Web |
| `admin.vayada.com` | Existing Vayada Admin |

Next-stack changes must use only the `next-*` hostnames:
`next-api.vayada.com`, `next-pms.vayada.com`, `next-admin.vayada.com`,
`next-booking-admin.vayada.com`, `next-booking.vayada.com` and
`*.next-booking.vayada.com`.

`affiliate.vayada.com`, `next-affiliate.vayada.com` and
`next-marketplace.vayada.com` no longer exist: VAY-2209 retired the affiliate
portals, and VAY-2271 removed their services, the Marketplace web app, the
interim 302 redirects to `https://vayada.com/` and the DNS records
(2026-10-18, Flamur's decision to remove them at once).

Before merging platform changes, review `infra/alb.tf`, `infra/route53.tf`,
`infra/cloudflare.tf`, and `infra/ecs.tf` with `terraform plan`. The plan must
not repoint any existing production hostname above to a `next-*` target group,
Cloudflare record, Route 53 record, or next-stack ECS environment.

Provider dashboard/webhook endpoints also stay on the current legacy Python
production paths until an explicit provider cutover window. Do not move provider
callbacks to `next-api.vayada.com` during next-stack validation; preserve the
currently exported dashboard URLs, such as
`https://pms-api.vayada.com/webhooks/stripe`, or the existing legacy
`/webhooks/*` route for providers that are not currently active.

### Channex review sending on Next PMS

Next PMS uses the production Channex API for staff-triggered public review replies
and Airbnb guest reviews. The next-api task sets `PMS_CHANNEX_REVIEWS_MODE=mutating`
and references the existing `/vayada/prod/channex-api-key` secret. Other Channex
capabilities retain their observe-only defaults; this does not move provider
webhooks or production hostnames. The staging canary explicitly resets the reviews
mode to observe-only when deriving its configuration. Deploy an API image containing VAY-1532/VAY-1533
before activation. To disable sending, change only the reviews mode to
`observe_only` and apply through CI; saved review receipts remain readable.

### Platform media delivery

The TypeScript platform media service uses the private, encrypted, versioned
`vayada-media-production` bucket. Browser uploads use signed `PUT` requests to
`staging/*`; the `vayada-next-api-media-task-role` can read, publish, and delete
target objects only under `staging/*`, `public/*`, and `private/*`. For the
guarded legacy migration, the role also has read-only object access to
the `creators/*` and `listings/*` prefixes in `vayada-uploads-prod`, plus
`vayada-creator-marketplace-images`; it cannot list or mutate either legacy
bucket. Remove that legacy read access after retirement evidence is accepted.
The role may also create and read invalidations on the `images.vayada.com`
CloudFront distribution only, so deleted public media leaves the cache too.

Public media is served at `https://images.vayada.com`. CloudFront signs origin
requests with Origin Access Control and can read only `public/*`. Its `/public`
origin path maps a viewer request such as `/media/<id>/original_safe/<version>.webp`
to `public/media/<id>/original_safe/<version>.webp` in S3. The bucket blocks all
anonymous access, and CloudFront cannot read `private/*` or `staging/*`.

The bucket is versioned. Abandoned `staging/*` uploads expire after one day. Under
`public/*` and `private/*`, current objects never expire, but replaced or deleted
objects stay as old versions for 30 days and are then removed, together with the
delete markers left behind. After that, a deleted photo or PMS attachment cannot
be restored.

`next-api` receives the complete media serving contract:

```text
PLATFORM_MEDIA_BUCKET=vayada-media-production
PLATFORM_MEDIA_CDN_BASE_URL=https://images.vayada.com
PLATFORM_MEDIA_CDN_ORIGIN_HOST=vayada-media-production.s3.eu-west-1.amazonaws.com
PLATFORM_MEDIA_PUBLIC_PATH_PREFIX=media
PLATFORM_MEDIA_PUBLIC_CACHE_CONTROL=public, max-age=31536000, immutable
PLATFORM_MEDIA_PRIVATE_DOWNLOAD_TTL_SECONDS=300
PLATFORM_MEDIA_PRIVATE_DOWNLOAD_MAX_TTL_SECONDS=900
PLATFORM_MEDIA_CDN_DISTRIBUTION_ID=<images.vayada.com distribution ID>
PLATFORM_MEDIA_RETIRED_PURGE_ENABLED=false
```

`PLATFORM_MEDIA_RETIRED_PURGE_ENABLED` follows the Terraform variable
`platform_media_retired_purge_enabled` (default `false`). It switches on the
one-time VAY-2272 purge of retired Marketplace and creator media; turn it on only
with Flamur's yes and off again once the purge has finished.
`infra/platform_media_retired_purge.auto.tfvars.json` sets it for the purge
(`true`); the switch-off PR sets it back to `false`.

#### Rollout

1. Bootstrap the platform deploy role permissions described in [IAM](#iam).
2. Set `TF_VAR_ENABLE_CLOUDFLARE_DNS=true` and provide a Cloudflare token with
   DNS edit access. Cloudflare is authoritative for `vayada.com`, so this is
   required for the `us-east-1` ACM validation record and the DNS-only `images`
   CNAME.
3. Review `terraform plan`, then apply and wait for the certificate and
   CloudFront distribution to reach their issued/deployed states.
4. Deploy the durable upload code with required-photo flags still disabled, then
   upload a canary profile image through the signed browser flow.
5. Verify its browser preflight and `PUT`, confirm the anonymous S3 object URL is
   denied, and confirm the matching `https://images.vayada.com/media/...` URL
   succeeds (including HTTP-to-HTTPS redirect behavior).
6. Activate required-photo flags only in the separate data-cutover ticket.

#### Rollback and legacy safety

The legacy `vayada-uploads-prod` bucket, its guarded CDN policy, BIMI object, and
all stored direct URLs remain in place. If the new media path must be rolled back,
first deploy the previous `next-api` task definition or remove its
`PLATFORM_MEDIA_*` values. Keep the new bucket and CDN in place while references
may exist; do not delete media objects or use `terraform destroy` as rollback.

### Finance folio recipient encryption

Terraform injects the non-secret current full key ARN as
`FINANCE_FOLIO_RECIPIENT_KMS_CURRENT_KEY_ARN` and all retained full ARNs as the
comma-separated `FINANCE_FOLIO_RECIPIENT_KMS_ALLOWED_KEY_ARNS`. Only current can
encrypt; all allowed versions can decrypt/describe. The separate HMAC key ARN is
injected as `FINANCE_FOLIO_RECIPIENT_KMS_FINGERPRINT_KEY_ARN`; it can generate
only `HMAC_SHA_256` recipient fingerprints. Persist both full ARNs.

Encrypt/decrypt must supply exactly `purpose=finance-folio-recipient-v1`,
`propertyId=<UUID>`, `folioId=<UUID>`, and `revision=<positive decimal>`. The
task policy also requires `SYMMETRIC_DEFAULT`; the key policy denies cryptographic
use to every principal except the next-api task role, including the execution role.
Account root retains key-policy administration but is covered by that crypto deny.
IAM enforces UUID shape and nonempty revision text, rejecting `0` and `-*`; the
application enforces canonical UUIDs and positive safe integers before KMS calls.

For a full-key rotation (365-day automatic period), first land `vN` in the map while leaving current unchanged;
the apply guard pauses its unimported create. The stacked bootstrap lane then
creates/imports that declared address. Apply its policy/allowlist, validate, and
only then promote current separately. Retain old keys until inventory clears them.
The fingerprint HMAC key does not support AWS automatic rotation. Rotate it by
declaring and bootstrapping/importing a new version with the `fingerprint` lane,
but do not promote it from `finance_folio_recipient_fingerprint_current_key_version`
until separately reviewed application compatibility can verify retained-key
fingerprints or an explicitly approved re-fingerprinting migration has re-derived
and verified every stored fingerprint with a tested rollback. VAY-1132 bootstraps
only `v1`; creating or importing a future HMAC key never authorizes promotion.

### Deployment flow

1. App CI pushes a Docker image to ECR with a moving environment tag and
   `:<git-sha>`; legacy production deploys own `:latest`, next deploys own
   `:next-latest`
2. App CI fires a `repository_dispatch` event (`app-image-published`) to this repo
3. `.github/workflows/deploy.yml` picks up the event
4. Platform CI downloads the current ECS task definition, renders a new revision with the SHA-pinned image, and deploys it to the ECS service
5. The workflow waits for service stability before marking success
6. Auth-gateway-enabled frontends are probed through their public own-origin routes: session must return HTTP 401 `missing_session`, and Google auth start must return HTTP 302 to WorkOS
7. Next Booking Web waits for the exact deployed source SHA at `/api/health`, then verifies the configured persistent tenant's host resolution, public-bookability profile, and public page

   A failed Booking public smoke redeploys the pre-cutover task image automatically.

The legacy backends (`pms-backend`, `booking-backend`) no
longer deploy this way: their app-repo deploy workflows are disabled. Each legacy
deploy is an explicit `workflow_dispatch` of `deploy.yml` with an image digest
and Flamur's go; see [Legacy app deploys](legacy-pms-freeze.md#legacy-app-deploys).

The complete five-service receiver (six until the Marketplace removal, VAY-2271) is installed separately in
`.github/workflows/deploy-coordinated-release.yml` and remains in `legacy`
ownership mode until VAY-2029 activates it with an exact published manifest.
It then rejects delayed automatic per-image events for managed next services,
deploys the API before a parallel four-frontend stage, and persists holds,
checkpoints, desired state, and per-service provenance. See
[Coordinated next releases](coordinated-releases.md) for the trust contract,
activation boundary, manual resume, and crash-recovery behavior.

The Booking canary uses the repository variables `NEXT_BOOKING_CANARY_URL` and
`NEXT_BOOKING_CANARY_NAME`. The URL must be a dedicated, permanently published
tenant origin on `*.next-booking.vayada.com`; changing or retiring that tenant
requires updating both variables in the same operational change.

Gateway service names, origins, and surfaces come from
[`infra/auth-gateways.json`](../infra/auth-gateways.json). See the
[Auth Gateway Deployment Contract](auth-gateway-contract.md) for the required
app/platform release coordination and validation rules.

The Landing service is excluded — App Runner polls ECR for `:latest` and deploys automatically. No dispatch is needed.

ECS services use `lifecycle { ignore_changes = [task_definition] }` in Terraform, so `terraform apply` never rolls back in-flight CI deploys.
When Terraform registers newer task definitions for `vayada-next-api`,
`vayada-pms-backend`, `vayada-booking-frontend`, `vayada-booking-admin`, or the
frozen staging PMS runtime, `tf-apply.yml` rolls the corresponding service
forward. Production services retain their current container image; staging PMS
uses its Terraform-owned `latest` image reference. The production legacy PMS
freeze switches use this path; see [Production legacy PMS freeze](legacy-pms-freeze.md).

`next-api.vayada.com` is the TypeScript validation hostname. It is served by
`vayada-next-api-service` and reads production-owned target runtime secrets
from `/vayada/prod/*`, not `/vayada/staging/*`.

TypeScript platform media is written to `vayada-media-production` and served at
`https://images.vayada.com` through its Terraform-managed CloudFront
distribution. The `PLATFORM_MEDIA_BUCKET`, `PLATFORM_MEDIA_CDN_BASE_URL`, and
`PLATFORM_MEDIA_CDN_ORIGIN_HOST` values are injected directly into the
`next-api` task definition. `vayada-uploads-prod` and the separate
`vayada-platform-media` CloudFront distribution remain the legacy media path
during migration and rollback.

### Secrets

Runtime secrets are stored in AWS SSM Parameter Store under `/vayada/prod/`:

| Parameter                             | Used by                            |
| ------------------------------------- | ---------------------------------- |
| `/vayada/prod/db-booking-url`         | `booking-api`                      |
| `/vayada/prod/db-pms-url`             | `pms-api`                          |
| `/vayada/prod/db-pms-url-ssl`         | `pms-api`                          |
| `/vayada/prod/db-auth-url`            | all APIs                           |
| `/vayada/prod/db-auth-url-ssl`        | all APIs                           |
| `/vayada/prod/db-marketplace-url`     | RDS admin login (rotation, one-off admin tasks) |
| `/vayada/prod/jwt-secret-key`         | all APIs                           |
| `/vayada/prod/stripe-secret-key`      | `booking-api`                      |
| `/vayada/prod/stripe-webhook-secret`  | `booking-api`, `next-api`          |
| `/vayada/prod/smtp-username`          | `booking-api`                      |
| `/vayada/prod/smtp-password`          | `booking-api`                      |
| `/vayada/prod/anthropic-api-key`      | `pms-api`                          |
| `/vayada/prod/channex-api-key`        | `pms-api`                          |
| `/vayada/prod/firecrawl-api-key`      | `pms-api`                          |
| `/vayada/prod/cloudflare-api-token`   | platform Terraform, `booking-api`  |
| `/vayada/prod/next-api-cloudflare-hostnames-token` | `next-api` custom-domain checks: SSL and Certificates: Edit on `vayada.com` only; created outside Terraform (VAY-2578) |
| `/vayada/prod/next-api-custom-domain-proof-secret` | `next-api` custom-domain ownership codes (TXT `_vayada.<domain>`); 64 hex characters, created outside Terraform, never rotated (VAY-2579) |
| `/vayada/prod/target-database-url`    | `next-api` startup migrations      |
| `/vayada/prod/target-database-runtime-url` | `next-api` runtime            |
| `/vayada/prod/target-database-identity-runtime-url` | `next-api` `AUTH_DATABASE_URL` |
| `/vayada/prod/workos-api-key`         | `next-api`                         |
| `/vayada/prod/workos-client-id`       | `next-api`                         |
| `/vayada/prod/workos-webhook-secret`  | `next-api`                         |
| `/vayada/prod/auth-cookie-secret`     | `next-api`                         |
| `/vayada/prod/partner-webhook-signing-key` | `next-api`, partner app registration task (VAY-2438, VAY-2441); put into SSM outside Terraform |

The `next-api` task maps those SSM parameters to the backend's runtime
environment as:

| Backend env var | SSM parameter or Terraform variable |
| --- | --- |
| `TARGET_DATABASE_URL` | `/vayada/prod/target-database-runtime-url` |
| `AUTH_DATABASE_URL` | `/vayada/prod/target-database-identity-runtime-url` |
| `TARGET_DATABASE_MIGRATION_URL` | `/vayada/prod/target-database-url` |
| `WORKOS_CLIENT_ID` | `/vayada/prod/workos-client-id` |
| `WORKOS_WEBHOOK_SECRET` | `/vayada/prod/workos-webhook-secret` |
| `AUTH_COOKIE_SECRET` | `/vayada/prod/auth-cookie-secret` |
| `STRIPE_WEBHOOK_SECRET` | `/vayada/prod/stripe-webhook-secret` |
| `PARTNER_WEBHOOK_SIGNING_KEY` | `/vayada/prod/partner-webhook-signing-key`: base64 of 32 random bytes, never shown; each partner app's webhook signing secret is derived from it, so changing it changes them all (VAY-2438) |
| `CLOUDFLARE_API_TOKEN` (with `CLOUDFLARE_ZONE_ID`) | `/vayada/prod/next-api-cloudflare-hostnames-token` (VAY-2578); zone from `var.cloudflare_zone_id` (VAY-2568) |
| `BOOKING_CUSTOM_DOMAIN_PROOF_SECRET` | `/vayada/prod/next-api-custom-domain-proof-secret`: a hotel's domain is verified only with the hotel's TXT record `_vayada.<domain>` (and an active Cloudflare hostname); without the secret no domain is verified (VAY-2579) |
| `BOOKING_CUSTOM_DOMAIN_OLD_FRONTEND_HOSTS` | `local.legacy_booking_custom_domain_hosts` (`infra/legacy_booking_domains.auto.tfvars.json`), comma-separated, `none` when empty: the old system's hotel domains the ALB still sends to the old booking frontend; next-api never verifies them (VAY-2579) |
| `WORKOS_AUDIENCE`, `WORKOS_ISSUER`, `WORKOS_JWKS_URL` | Terraform variables from matching GitHub Actions secrets |

The existing `target-database-url` remains the migration-owner credential and
is available only to the startup migration child. The long-running API,
finance inventory, and Stripe smoke task use `target-database-runtime-url`.
`target-database-runtime-url` is provisioned outside Terraform so its database
principal and receipt-table privileges can be proved before this mapping is
applied. It must identify the exact restricted `vayada_next_api_runtime` role,
not merely contain a URL string different from the migration credential.

VAY-2038 prepares a separate `vayada_next_identity_runtime` principal for
`AUTH_DATABASE_URL`. `scripts/grant-target-database-identity-runtime.mjs` is an
explicit grant contract, not an automatic deployment step. It requires a
separately provisioned LOGIN role with `NOINHERIT NOBYPASSRLS`, no privileged
membership, object ownership, schema/database creation, or temporary-table
privilege. A database administrator must provision its password through a
dedicated protected parameter without printing or committing the value. The
shared-table RLS migration from app PR #2530 must be deployed first. The
grant runner refuses missing RLS or unrelated effective privileges and must
run only from a reviewed private-network migration-owner task with verified
RDS TLS. It also compares each shared table's permissive policies with the
text the app migrations create (for `platform.dead_letter_events`, the app
migration 0414 form that calls `platform.identity_runtime_dead_letter_webhook_scope`;
the helper's body is not compared, only that the login cannot call any
security-definer function), so an app migration that rewrites one of these
policies needs a matching grant-script and fixture change before the next run.
The identity credential may enqueue a PMS inbox reconciliation job
but may not read or update that PMS worker's rows. It may read only
`hotel_catalog.properties` outside the identity and shared platform tables so
staff access can be restricted to owned properties, plus the single
`owner_user_ids` column of `platform.legacy_owner_bootstrap_receipts`: the
VAY-2017 legacy-owner signup guard reads it before WorkOS webhooks, signup and
admin lifecycle changes touch an existing user (VAY-2478). Unlike the shared
platform tables, receipts are not row-scoped: the guard must see every receipt.
Any other receipt column, any receipt write, or a table-wide receipt grant
fails the grant contract. The two pricing-runtime
security-barrier views remain readable through their migration-owned PUBLIC
contract but return rows only for their assigned pricing login. The dedicated parameter is
mapped to `AUTH_DATABASE_URL` only after the role, grants, restricted-role
integration tests, and deployed-role canary pass.

After the #2530 migration is confirmed on an exact deployed next-api image,
use `python3 scripts/create-target-database-identity-secret.py --check` to
verify access and absence of the dedicated SSM parameter. `--create` requires
Python `boto3` with the same authorized AWS account and generates
one random password in process memory and writes only a `SecureString` identity
URL to `/vayada/prod/target-database-identity-runtime-url`; it never prints the
URL or passes it as a command argument. Run
`bash scripts/run-target-database-runtime-preflight.sh --provision-identity-role`
once, then `--grant-identity-runtime`. Both use a bounded, no-task-role ECS task
with only the credential required for that operation. Role provisioning uses
the existing protected `/vayada/prod/db-marketplace-url` RDS administrator
credential after validating its exact username, host, and source database; it
connects that administrator only to `vayada_target_prod` and receives the new
identity URL solely to set and verify the restricted login password. The grant
step uses only the target migration-owner URL.
Provisioning refuses to create the cluster-wide PostgreSQL role while PUBLIC
database ACLs would let it create or use temporary objects in the target, or
connect to any other database, including connectable templates. The new role
is atomically marked with a per-run nonce. If post-commit login verification fails,
the runner reconnects with the administrator, rechecks the role's restricted
attributes, nonce, and lack of membership or ownership, then removes it; unsafe or
incomplete cleanup fails closed for manual inspection.
The identity grant runner pins the current `rds-ca-rsa2048-g1` root from the
verified regional bundle to fit ECS overrides; recheck the RDS CA before use
after any certificate rotation.
The role-creation step refuses an existing role and does not rotate passwords.
`--grant-identity-runtime` is idempotent: a merged change to the grant set
reaches production only when an operator re-runs it against the existing role,
after the owner's go for that production change.
A failed step requires inspection rather than a blind retry. The restricted-role
canary and reviewed Terraform mapping change are required before live
`AUTH_DATABASE_URL` cutover.
`--inspect-identity-role` is a read-only owner-credential diagnostic for role
existence, role-creation ability, and database CONNECT grant authority; it
does not provision or grant anything.

If the protected marketplace administrator URL and the RDS master password
diverge, use the manually dispatched `Rotate RDS Administrator` workflow. Mode
`check` (the default) validates everything and logs in with the current
password through a one-off ECS task (`run-target-database-runtime-preflight.sh
--check-rds-admin-login`, read-only); it changes nothing. Mode `apply` needs the
exact `VAY-2038` confirmation. It runs under the shared
`production-ecs-mutations` lock, rotates only `vayada-database`, updates only
`/vayada/prod/db-marketplace-url`, then proves the new password with the same
one-off login. Nothing restarts: the legacy Marketplace API that used to consume
the URL is deleted (VAY-2259). An exact, tagged pending `SecureString` makes
interrupted runs retryable and is removed only after that login passes. The
workflow emits sanitized stage codes and never prints the password. Terraform owns the parameter metadata but
ignores its operationally rotated value so a later apply cannot restore an
older credential. After a successful run, synchronize the repository's
`TF_VAR_DB_MASTER_PASSWORD` secret from the protected parameter without putting
the value in arguments or logs.

Writes for the ordinary API login are granted by the single reviewed product
DML mode described in "Target database runtime role: product DML grant
(VAY-2054)" below; the per-incident `--grant-*` modes were retired with it.

The hotel setup relations `platform.hotel_setup_creation_scopes`,
`platform.hotel_setup_linked_properties`, and
`hotel_catalog.hotel_setup_effective_creation_scopes` were private to the
dedicated hotel setup authority, which VAY-2056 retired (see "Hotel setup native
services retired" below). They stay on the protected list until the application
migration of decommission step 6 drops them. Do **not** grant the ordinary API
runtime any reads or writes on them to satisfy deployment checks. Preflight
excludes them from required reads and rejects effective table/column reads
(including PUBLIC or inherited grants), as well as writes. Migration 0436
grants the setup scope role access to the scoped view; this does not change.

Roll out in two phases. First deploy application release
`8c2cdef397522740c9fe7803efc2ed36d637bac5` (or retain an already-split task),
then provision and prove the runtime role/SSM parameter before applying this
mapping. Hosted apply verifies both conditions and fails closed otherwise.
Do not activate receipt-protected owners while a pre-split task definition is a
rollback candidate. After activation, every rollback must retain the three
split bindings above; restoring the migration-owner URL to `TARGET_DATABASE_URL`
or `AUTH_DATABASE_URL` is prohibited. Production next-api deploys and rollbacks
must also use an immutable digest reviewed in
`scripts/next-api-split-compatible-images.txt`; add a digest only after its
launcher is proved to remove the migration credential before starting the API.

Set the required GitHub Actions repository secrets before merging or applying a
live `next-api` task definition: `TF_VAR_TARGET_DATABASE_URL`,
`TF_VAR_WORKOS_API_KEY`, `TF_VAR_WORKOS_WEBHOOK_SECRET`,
`TF_VAR_WORKOS_AUDIENCE`, `TF_VAR_WORKOS_ISSUER`, `TF_VAR_WORKOS_JWKS_URL`,
`TF_VAR_AUTH_COOKIE_SECRET`.

### Transactional email delivery

SES uses the `vayada-transactional` configuration set by default for the
`vayada.com` sending identity. Send, delivery, delay, rejection, bounce, and
complaint events are retained for 30 days in the
`/aws/events/vayada-ses-events` CloudWatch log group. Use the recipient address
or SES message ID to trace a specific email; an SMTP success only means SES
accepted the message, while `Email Delivered` confirms handoff to the
recipient's mail server.

The three SES DKIM CNAMEs are managed directly in the authoritative Cloudflare
zone because general Cloudflare Terraform ownership remains gated by
`enable_cloudflare_dns`. Do not remove them when rolling back event tracking.

The SES configuration set and event log group are protected from Terraform
destroy plans and by explicit deny statements in the external
`vayada-github-actions-platform-deploy` role's
`platform-ses-observability` inline policy. Keep those denies out of Terraform
so a configuration revert cannot remove the final safety boundary. To retire
event tracking without interrupting email, first clear the identity default,
then remove the protected resources from Terraform state before deleting their
declarations:

```bash
aws sesv2 put-email-identity-configuration-set-attributes \
  --region eu-west-1 \
  --email-identity vayada.com
terraform -chdir=infra state rm \
  aws_sesv2_configuration_set.transactional \
  aws_cloudwatch_log_group.ses_events
```

Only after the state removal and an explicit decommission decision should an
AWS administrator change the inline deny policy and delete the orphaned remote
resources.

Provider callback/API secrets remain outside the `next-api` task definition
while provider dashboard callbacks stay on accepted legacy production paths.
Add production-owned `/vayada/prod/*` names for those providers in the explicit
provider cutover ticket that first routes their traffic to the TypeScript API.

SSM parameters are referenced by ARN in ECS task definitions — containers read them at startup via the `ecsTaskExecutionRole`.

### Frozen staging PMS runtime

Terraform can create a dedicated staging PMS backend runtime for the
legacy scheduler-freeze proof. It was retired after VAY-794 acceptance: the
plan and apply workflows now pass `TF_VAR_enable_staging_pms_runtime: "false"`,
so re-enabling it needs a reviewed workflow change. It is disabled by default
and is controlled by:

```hcl
enable_staging_pms_runtime              = true
staging_pms_database_url                = "..."
staging_pms_auth_database_url           = "..." # optional; defaults to staging_pms_database_url
staging_pms_booking_engine_database_url = "..." # optional; defaults to staging_pms_database_url
```

When enabled, Terraform creates:

- `/vayada/staging/pms-database-url`;
- `/vayada/staging/pms-auth-database-url` and
  `/vayada/staging/pms-booking-engine-database-url`;
- no-op `/vayada/staging/pms-*` SMTP, Stripe API/webhook, Channex API,
  Anthropic, Firecrawl, and JWT secrets;
- ECS task definition/service `vayada-staging-pms-backend`;
- no ECS task role for the staging PMS container; only the execution role reads
  its SSM secrets and pulls the image;
- target group `staging-pms-backend-tg`;
- ALB listener rule and Route 53 alias for
  `https://staging-pms-api.vayada.com`;
- CloudWatch log group `/ecs/vayada-staging-pms-backend`.

The service uses the PMS backend image repository and starts with the legacy
scheduler frozen and legacy provider webhook modes set to
`ack_only_with_receipt`. Capture `https://staging-pms-api.vayada.com/health`
for the VAY-794 freeze evidence before inserting scheduler-freeze rows into the
target database.

Only enable this runtime for scheduler-freeze evidence when the auth and
booking URLs above point to staging databases or explicitly approved read-only
production credentials. If the auth or booking URL is omitted, Terraform uses
`staging_pms_database_url` so the runtime does not fall back to production.
SMTP, Stripe API, Channex API, Anthropic, Firecrawl,
S3, and booking API runtime values are no-op values in Terraform, and the
container has no ECS task role, so the frozen runtime cannot write to
production AWS resources or providers. With staging auth and booking URLs, the
only production dependency is the PMS backend image repository, which ECS pulls
read-only through the execution role. If either URL points at production, it
must use explicitly approved read-only credentials and is the only approved
production data dependency.

### Database alarms

Three CloudWatch alarms watch the production database `vayada-database`
(`infra/database_alarms.tf`, VAY-2688). Each one emails when it fires and again
when it clears, through the SNS topic `vayada-production-alarms`. If the database
stops reporting numbers, for example during a restart, no alarm email is sent;
an "OK" email can follow once the numbers are back.

| Alarm | Fires at | What it means |
| --- | --- | --- |
| `vayada-database-connections` | 120 or more in 2 of 3 minutes | Our apps can use 182. Above that, new requests fail with `remaining connection slots are reserved`. |
| `vayada-database-cpu` | 80% or more on average for 15 minutes | Every query gets slower. |
| `vayada-database-free-storage` | less than 4 GiB for 10 minutes | Something is filling the disk. RDS adds storage by itself at 10% free (2 GiB of today's 20), up to 1,000 GB, and that costs more every month. |

#### What to do when one fires

Start in the CloudWatch console: Database Insights, then `vayada-database`. It
shows the busiest queries, users and waits of the last 7 days.

- **Connections**
  1. Check whether an API rollout is running. The old and the new
     `vayada-next-api-service` task then hold connections side by side. If the
     new task isn't healthy, roll back.
  2. Look for lock waits in Database Insights and for
     `PostgreSQL runtime pool is saturated` in `/ecs/vayada-next-api`. Many
     requests waiting for one lock is a likely cause. Our Database Insights mode
     (standard) doesn't show who holds the lock; `pg_blocking_pids(pid)` on the
     waiting rows of `pg_stat_activity` does.
  3. If connections keep rising towards 182, restart the service that holds
     most of them. That frees them at once, but cuts off its running requests.
- **CPU**: find the top query in Database Insights and the job or release
  that started it. The highest 5-minute average in the 62 days before this alarm
  was 66% (19 November 2026).
- **Free storage**: compare the RDS metrics `TransactionLogsDiskUsage` and
  `ReplicationSlotDiskUsage` with the size of the largest tables. A replication
  slot that nobody reads keeps its logs until the disk is full. An "OK" email
  may only mean that RDS added storage. If it did, raise the alarm's threshold
  above 10% of the new size, or RDS grows the disk again before the alarm fires.

#### Recipient

The recipient is subscribed by hand, because this repository is public.
Terraform doesn't manage the subscription. To add one:

```bash
aws sns subscribe --region eu-west-1 --protocol email \
  --topic-arn arn:aws:sns:eu-west-1:269416271598:vayada-production-alarms \
  --notification-endpoint <address>
```

AWS then emails a confirmation link. Nothing arrives until it is clicked.

To test the path, force one alarm on. It clears by itself within a few minutes:

```bash
aws cloudwatch set-alarm-state --region eu-west-1 \
  --alarm-name vayada-database-connections \
  --state-value ALARM --state-reason "Test"
```

#### Rights

The deploy and plan roles can't give themselves rights, so an administrator adds
these before the first apply:

- `vayada-github-actions-platform-deploy`: the managed policy
  `vayada-platform-database-alarms`, from
  `docs/database-alarms-deploy-policy.json`. It is a managed policy because the
  role's inline policies have almost reached IAM's 10,240-character limit.
- `vayada-github-actions-platform-plan`: the inline policy
  `platform-database-alarms-read`, from `docs/database-alarms-plan-policy.json`.

Both name these three alarms and this topic. A new alarm needs its name added to
both first, or the apply fails with a 403.

### Uptime checks

Route 53 checks five addresses over HTTPS every 30 seconds, from several
regions (`infra/uptime_checks.tf`, VAY-2717). A check fails when 3 requests in
a row get no 2xx or 3xx answer within a few seconds. Each check has a
CloudWatch alarm in `us-east-1`. The alarm emails when nearly all checkers
(more than 82%) have seen the address fail for 2 minutes, and again when it
answers again, through the
SNS topic `vayada-production-alarms` in `us-east-1`. Route 53 reports its
numbers only in `us-east-1`, and an alarm can only send to a topic in its own
region, so this topic is separate from the database alarms' topic in
`eu-west-1`.

| Alarm | Address |
| --- | --- |
| `vayada-uptime-landing` | `https://vayada.com/` (served by Cloudflare) |
| `vayada-uptime-api` | `https://next-api.vayada.com/health` |
| `vayada-uptime-pms` | `https://next-pms.vayada.com/` |
| `vayada-uptime-sign-in` | `https://next-booking-admin.vayada.com/login` |
| `vayada-uptime-booking-pages` | `https://next-booking.vayada.com/api/health` |

The cost is about $7 a month: four HTTPS checks on the load balancer at $0.50
plus $1.00 for HTTPS each (AWS endpoints), and one on Cloudflare at $0.75 plus
$2.00. If AWS bills the load balancer's host names as non-AWS endpoints, it is
at most about $14. Check the first Route 53 bill. The alarms stay in
CloudWatch's free tier.

These checks only see that a page answers. Whether each hotel's booking page
shows a bookable room is a separate check (VAY-2718). Route 53's HTTPS checks
don't validate certificates, so an expired certificate doesn't send an email.
An alarm that gets numbers again after a gap can send an "OK" email without a
"broken" one before it.

#### What to do when one fires

- **All four AWS addresses at once**: the load balancer `vayada-backend-alb` or
  the whole region. Check the AWS Health Dashboard and the ALB's target groups.
- **One address**: its ECS service. Check whether a rollout is running and
  whether its tasks are healthy, then read its log group (`/ecs/vayada-next-api`,
  `/ecs/vayada-next-pms-frontend`, `/ecs/vayada-next-booking-admin` or
  `/ecs/vayada-next-booking-frontend`).
- **Only the landing page**: Cloudflare or the landing page's hosting. If
  Cloudflare starts to block Route 53's checkers, the page works in a browser
  but the check fails. A WAF custom rule or Super Bot Fight Mode can skip
  the checkers' user agent `Amazon-Route53-Health-Check-Service`. The free
  plan's Bot Fight Mode can't be skipped: turn it off instead.

#### Recipient

As with the database alarms, the recipient is subscribed by hand. Use the same
address:

```bash
aws sns subscribe --region us-east-1 --protocol email \
  --topic-arn arn:aws:sns:us-east-1:269416271598:vayada-production-alarms \
  --notification-endpoint <address>
```

AWS then emails a confirmation link. Nothing arrives until it is clicked.

To test the path, force one alarm on. It goes back to OK by itself within a
minute or two, and that sends the second email:

```bash
aws cloudwatch set-alarm-state --region us-east-1 \
  --alarm-name vayada-uptime-api \
  --state-value ALARM --state-reason "Test"
```

#### Rights

An administrator adds these before the first apply:

- `vayada-github-actions-platform-deploy`: the managed policy
  `vayada-platform-uptime-checks`, from `docs/uptime-checks-deploy-policy.json`.
  The role can already create Route 53 health checks.
- `vayada-github-actions-platform-plan`: the inline policy
  `platform-uptime-checks-read`, from `docs/uptime-checks-plan-policy.json`.

Both cover alarms named `vayada-uptime-*` and the `us-east-1` topic. A new
check needs no new rights as long as its alarm keeps that prefix.

### Error alarms

Three CloudWatch alarms count error lines in the production apps' logs
(`infra/error_alarms.tf`, VAY-2719). Each one emails when it fires and again
when it clears, through the database alarms' topic `vayada-production-alarms`
in `eu-west-1`. They catch sudden spikes only: a single new kind of error
doesn't send an email.

| Alarm | Fires at | Counts |
| --- | --- | --- |
| `vayada-errors-api` | 5 or more in 5 minutes | next-api log lines at level 50 or above (error, fatal) |
| `vayada-errors-api-5xx` | 5 or more in 5 minutes | next-api answers with status 500 or above (its "request completed" lines) |
| `vayada-errors-web` | 20 or more in 10 minutes | Next.js error lines (`⨯`) of the booking pages, PMS, booking admin and marketplace admin, together |

From 15 to 18 December 2026, next-api logged 1 error and no 5xx answer in 3
days. The web apps logged one burst of 12 identical errors in 15 seconds.
The counts are metrics in the namespace `Vayada/Errors`. The cost is about
$1.20 a month at most (3 custom metrics, 3 alarms). Nothing leaves AWS, and
the emails hold only alarm names and numbers.

#### What to do when one fires

- **`vayada-errors-api`**: read `/ecs/vayada-next-api` with the filter
  `{ $.level >= 50 }` for the time of the alarm. The `msg` and `err` fields
  name what failed.
- **`vayada-errors-api-5xx`**: read `/ecs/vayada-next-api` with
  `{ $.res.statusCode >= 500 }`. Many at once with the uptime alarm
  `vayada-uptime-api` usually means the database or a rollout. Check the
  database alarms and the ECS service.
- **`vayada-errors-web`**: read the four web log groups with the filter
  `"⨯"`. A Next.js `digest` that repeats is one error many times.
- **The database is down**: next-api logs that at `warn` and answers 503, so
  only `vayada-errors-api-5xx` fires (with 5 or more requests in 5 minutes),
  usually together with the database alarms. WorkOS being down also answers
  503.
- If an alarm fires again and again for something harmless, raise its
  threshold here rather than ignoring the emails.

Not counted: routes with `disableRequestLogging` (`apps/api/src/app.ts` in the
app repository: the booking lookup, booking-web events, agency prices, the
Concierge offer page, messaging threads and privacy records) write no access
line, so their failures don't reach either API alarm.

The first apply sends one "OK" email per alarm: they start without data and
turn OK at the first evaluation.

To test the path, force one alarm on. It goes back to OK at the next
evaluation, and that sends the second email:

```bash
aws cloudwatch set-alarm-state --profile vayada --region eu-west-1 \
  --alarm-name vayada-errors-api \
  --state-value ALARM --state-reason "Test"
```

To check that a filter still matches the apps' log lines (read-only):

```bash
aws logs test-metric-filter --profile vayada --region eu-west-1 \
  --filter-pattern '{ $.level >= 50 }' \
  --log-event-messages '{"level":50,"msg":"test"}' '{"level":30,"msg":"ok"}'
```

#### Rights

An administrator adds these before the first apply:

- `vayada-github-actions-platform-deploy`: the managed policy
  `vayada-platform-error-alarms`, from `docs/error-alarms-deploy-policy.json`.
- `vayada-github-actions-platform-plan`: the inline policy
  `platform-error-alarms-read`, from `docs/error-alarms-plan-policy.json`.

Both cover alarms named `vayada-errors-*` and metric filters on the five
`/ecs/vayada-next-*` log groups, named one by one. A new alarm needs no new rights as long as
its name keeps that prefix.

### Channex staging rehearsal

Every Monday at 08:00 UTC the Lambda `vayada-channex-staging-rehearsal`
(`infra/channex_staging_rehearsal.tf`, code in `infra/channex_staging_rehearsal/handler.py`,
VAY-2712) rehearses the Booking.com self-connect on Channex staging. It took over
from a laptop script on 29 December 2026; that script skipped every day the laptop slept.

One run does the whole rehearsal on a channel it creates in the same run, because
Channex staging removes our Booking.com channels within a day:

1. Create a switched-off Booking.com channel on the sandbox property
   `8f4c1e47-3de1-4150-8bde-ad031a013842` for the first free Channex test hotel
   (5868189, 4372137, 10485037, 10484818).
2. Load reservations while off; map two Booking.com rates on our one rate with
   "no sales" everywhere; try a rate that takes fewer guests and a derived rate if
   the hotel has them.
3. Switch on with "no sales", read it back, load reservations again.
4. Open the channel and the first rate.
5. Always, even after a failed step: "no sales" on the channel and every mapping,
   read back (up to 3 tries).

It writes only to `staging.channex.io`, only to the sandbox property, and after the
create only to the channel it made. It never deletes or switches anything off. The
key is read from SSM `/vayada/staging/next-channex-test-api-key` when it runs and
is never logged. A run takes 1 to 2 minutes; the cost is about $0.20 a month (two alarms).

Outcomes, in its log `/aws/lambda/vayada-channex-staging-rehearsal`:

| Last line | Meaning | Email |
| --- | --- | --- |
| `REHEARSAL OK` | Every step passed and the channel ends with no sales | No |
| `NO FREE TEST HOTEL` | All four test hotels are held by other Channex accounts; nothing rehearsed | No |
| `STOPPED: ... answers 404` | Channex staging removed the channel during the run | No |
| `STOPPED: <step>` and an error | A step failed; the pause still ran | Yes |
| `STAGING CHANNEL ... MAY BE OPEN FOR SALE` | The pause failed 3 times on a channel that is on and mapped | Yes |

A failed run emails through the alarm `vayada-errors-channex-staging-rehearsal`
on the database alarms' topic, and again when it clears an hour later. A failed
run is not repeated by itself. Any error during the rehearsal, also an answer of
an unexpected shape, still ends with the pause. The run stops rehearsing when 7
of its 15 minutes are left and keeps them for the pause.

A second alarm, `vayada-errors-channex-staging-rehearsal-not-run`, emails when
the function hasn't run for 7 days (a broken schedule or permission). It starts
in alarm after the first apply: run the rehearsal once by hand right after it
(below), and the alarm clears on the next daily evaluation.

"NO FREE TEST HOTEL" sends no email. Several Mondays in a row of it means the
rehearsal isn't testing anything: run it by hand on another day.

#### What to do when it fires

- Read the log of that run. The line before the error names the step and Channex's
  answer.
- **`-not-run`**: check that the rule `vayada-channex-staging-rehearsal` is enabled
  and targets the function, then run it by hand.
- **MAY BE OPEN FOR SALE**: in the Channex staging dashboard, open the channel
  named in the line on the sandbox property and put "stop sell" on the channel and
  its rates, or switch it off. It is a test hotel on staging, so no real guest can
  book, but the next self-serve rehearsal needs it closed.
- A step that fails twice in a row in the same place is probably a change on
  Channex's side that the self-serve flow (`packages/domain-pms-channex/src/selfServe.ts`
  in the app repository) needs to handle too.

To run it once by hand (it creates a new channel):

```bash
aws lambda invoke --profile vayada --region eu-west-1 \
  --function-name vayada-channex-staging-rehearsal --invocation-type Event /dev/null
```

#### Rights

An administrator adds these before the first apply:

- `vayada-github-actions-platform-deploy`: the managed policy
  `vayada-platform-channex-staging-rehearsal`, from
  `docs/channex-staging-rehearsal-deploy-policy.json`.
- `vayada-github-actions-platform-plan`: the inline policy
  `platform-channex-staging-rehearsal-read`, from
  `docs/channex-staging-rehearsal-plan-policy.json`.

Both cover only the role, function and schedule named
`vayada-channex-staging-rehearsal`. The alarms use the error alarms' rights (its
name starts with `vayada-errors-`), and the log group the deploy role's existing
log rights.

### Applying infrastructure changes

```bash
cd infra
terraform init
terraform plan    # review before applying
terraform apply
```

Requires AWS credentials with the permissions granted to `vayada-github-actions-platform-deploy`. In CI, `tf-plan.yml` runs on PRs and `tf-apply.yml` runs on merge to `main`.

### Triggering a manual deploy

Use `workflow_dispatch` on the deploy workflow:

```bash
gh workflow run deploy.yml \
  --repo vayada-marketplace/vayada-platform \
  --field service=<service-key> \
  --field ecr_repo=<ecr-repo-name> \
  --field image_sha=<full-40-char-sha> \
  --field environment=production
```

Service keys: `booking-backend`, `booking-frontend`, `booking-admin`, `pms-backend`, `pms-frontend`.

Parallel next-stack service keys: `next-target-backend`, `next-pms-frontend`.
`next-target-backend` serves `next-api.vayada.com`; `next-pms-frontend` remains
the parallel PMS frontend validation lane.

### Finance folio recipient inventory

Terraform publishes the inert, service-less
`vayada-next-api-finance-folio-recipient-inventory` task definition. It has no
listener, route, or task role; its default command does not connect. After apply
and before folio activation, run:

```bash
./scripts/run-finance-folio-recipient-inventory.sh
```

It reuses the next-api network and emits only counts grouped by scheme, recipient
key version, and fingerprint-key version from a repeatable-read, read-only
transaction. It never selects/logs ciphertext, PII, identifiers, or the DB URL.
Do not activate if a persisted recipient key version is outside the ARN allowlist.

### Stripe test-mode checkout smoke

Terraform also publishes the `vayada-next-api-stripe-test-smoke` task
definition. It is deliberately not attached to an ECS service, listener, or
public DNS name. Its default command exits immediately, so it cannot start the
API or duplicate target background workers by accident.

The task receives the restricted target database runtime URL for isolated QA
property checks and a dedicated restricted `rk_test_` Stripe credential from
`/vayada/staging/next-stripe-test-secret-key`. The restricted key must keep all
unrelated permissions at `None` and grant only these connected-account
permissions in the Stripe sandbox:

| Resource | Platform permission | Connect permission |
| --- | --- | --- |
| Balance Transaction Sources | None | Read |
| Charges and Refunds | None | Write |
| Payment Intents | Write | Write |

Edit the existing `VAY-1274 next checkout staging` key in place; do not rotate
it or create a broader replacement key.

Never point this task at a real property or use the production Stripe key. The
smoke program is hard-locked to the isolated QA property and refuses any key
that does not begin with `rk_test_`.

Run the one-off smoke from the platform repository:

```bash
./scripts/run-stripe-connect-smoke.sh
```

The launcher reuses the network configuration of
`vayada-next-api-service`, overrides the inert task command, waits for the task
to stop, and prints its CloudWatch log. A successful run reports the test
PaymentIntent, charge, and balance-transaction IDs plus exact gross, Stripe
fee, application fee, and net payout. It refunds the direct charge and its
application fee before reporting `PASS`. The program performs no target DB
writes and fails unless a final query verifies that zero `finance.payments`
rows reference its PaymentIntent. It logs the PaymentIntent ID immediately
after creation so an interrupted run can always be recovered.

If the task is interrupted after Stripe creates the PaymentIntent, copy the
`pi_...` identifier from the `stripe-test-smoke` CloudWatch stream and run:

```bash
./scripts/run-stripe-connect-smoke.sh --cleanup pi_test_payment_intent_id
```

Cleanup uses the same restricted key and connected-account context, refunds a
captured charge or cancels an uncaptured PaymentIntent, refuses live objects,
refuses PaymentIntents without this smoke's QA property metadata, and again
verifies that no target payment row remains. The task definition
remains unattached to an ECS service, listener, public route, or task role; its
default command remains inert.

## IAM

GitHub Actions authenticates via OIDC using the `vayada-github-actions-platform-deploy` role:

- **Trust**: `repo:vayada-marketplace/vayada-platform:*`
- **Permissions**: ECS deploy (RegisterTaskDefinition, CreateService, UpdateService, Describe\*), Terraform state (S3 + DynamoDB), ALB, ACM, Route53, CloudWatch, SSM, ECR management (create/describe repositories — not push)

Terraform owns the role trust policy and the
`vayada-platform-deploy-policy` base inline policy in
`infra/github_actions_iam.tf`. Other named inline policies are independent
bootstrap or safety boundaries; Terraform must not absorb or remove them. This
keeps the base permissions reviewable without letting the deploy role rewrite
its own trust or grant itself new permissions.

The first apply uses Terraform 1.5 declarative import blocks to adopt the live
role and base policy. The base policy update also removes the invalid
`s3:DeleteBucketCORS` action; the retained `s3:PutBucketCORS` action authorizes
both updating and deleting bucket CORS configuration. It additionally
limits SSM access to `/vayada/prod/*` and `/vayada/staging/*`, and restricts
`iam:PassRole` and IAM reads to the roles used by the platform task definitions.
`iam:PutRolePolicy` remains limited to `ecsTaskExecutionRole` because Terraform
manages that role's SSM secret-access inline policy. Do not broaden that write
target or the `iam:PassRole` list without a separate IAM threat review.
The rendered base policy deliberately omits optional `Sid` fields to preserve
room under IAM's aggregate inline-policy quota; the Terraform statement blocks
remain the review source.
The pull-request plan must show both resources as imports, one in-place update
to the base policy, and no IAM create or delete:

```text
aws_iam_role.github_actions_platform_deploy
aws_iam_role_policy.github_actions_platform_deploy
```

The role intentionally cannot update its own inline policy. An AWS
administrator must therefore run the one-time targeted import/update before
merge while platform applies are paused. Use non-secret placeholders for the
unrelated required Terraform variables, review the saved plan, and apply only
that plan:

```bash
export TF_VAR_db_master_password=not-used-by-vay-843-target
export TF_VAR_db_booking_password=not-used-by-vay-843-target
export TF_VAR_db_pms_password=not-used-by-vay-843-target
export TF_VAR_db_auth_password=not-used-by-vay-843-target
export TF_VAR_jwt_secret_key=not-used-by-vay-843-target

terraform -chdir=infra init
terraform -chdir=infra plan \
  -target=aws_iam_role.github_actions_platform_deploy \
  -target=aws_iam_role_policy.github_actions_platform_deploy \
  -out=/tmp/vay-843-import.tfplan
terraform -chdir=infra apply /tmp/vay-843-import.tfplan

unset TF_VAR_db_master_password TF_VAR_db_booking_password \
  TF_VAR_db_pms_password TF_VAR_db_auth_password TF_VAR_jwt_secret_key
rm /tmp/vay-843-import.tfplan
```

Compare the plan with read-only `aws iam get-role` and
`aws iam get-role-policy` results. Stop unless it contains exactly the two
imports and the reviewed base-policy tightening described above. Merge the
same reviewed commit before resuming platform applies so shared state never
runs against an older `main` configuration. Then rerun the normal
`Terraform Apply` workflow and verify the state without printing Terraform
state or policy values:

```bash
terraform -chdir=infra state list | grep '^aws_iam_role\.github_actions_platform_deploy$'
terraform -chdir=infra state list | grep '^aws_iam_role_policy\.github_actions_platform_deploy$'
```

If the targeted apply fails after recording the imports, keep platform applies
paused and leave both resources in state. Correct the reported cause in the
same reviewed commit, generate a new targeted plan, and apply that saved plan;
do not remove the state entries or repeat the adoption with ad-hoc IAM changes.

Do not run standalone `terraform import` commands or recreate the changes with
`aws iam put-role-policy`. The saved targeted Terraform plan keeps the import
and policy update reviewable and atomic. Future trust or base-policy changes
likewise require an AWS administrator to review and apply the IAM-only plan.

The deploy role must never receive pre-ARN `kms:CreateKey` or key-wildcard
`kms:TagResource`: either permission can claim unrelated keys. The PR plan guard
allows only the reviewed diagnostic plan (6 add, 0 change, 1 task-definition
destroy). Production apply rejects every Finance KMS change until an administrator
runs both resumable bootstraps with production `TF_VAR_*` values loaded.
New keys follow the same rule: an administrator creates them and Terraform imports them.
`scripts/guard-kms-key-creates.sh` fails any PR plan or apply that would create a KMS key or alias.
The Concierge token key uses this path: see `docs/concierge-token-kms-bootstrap.md`.

The script requires the database/JWT values plus the target database, WorkOS API,
webhook and issuer values, auth cookie, Resend, Stripe secret/webhook, and
Cloudflare token used by the current Terraform configuration. Load the same
production values as `.github/workflows/tf-apply.yml`; missing values stop before
state-file creation or `CreateKey`.

Then run:

```bash
./scripts/bootstrap-finance-folio-kms.sh v1 /secure/operator-state/finance-folio-kms-v1.json
./scripts/bootstrap-finance-folio-kms.sh v1 /secure/operator-state/finance-folio-fingerprint-kms-v1.json fingerprint
```

Keep that non-secret state file until rollout is complete and rerun the same
command after interruption. The script records a recovery marker before calling
`CreateKey`, records the response immediately, and recovers only the same tagged
key. It pins the production backend, default workspace, and state lineage before
locking the account/region/version lane. It refuses missing-state matches,
multiple matches, a conflicting alias, the wrong account/region/key properties/
tags, or an unverified Terraform import. A conditional one-hour DynamoDB lease
serializes even copied state; normal exit releases it and a hard-crash lease can
be resumed after expiry.
It installs the rendered exact-ARN steady policy and removes the superseded broad
bootstrap policy if present. Never translate the diagnostic plan into ad-hoc
commands or apply it; the deploy role intentionally lacks creation permissions.
The fingerprint lane installs its own exact-ARN policy with only the read-only
`GetKeyRotationStatus` call Terraform needs during refresh, no rotation mutation
or alias permissions, because HMAC keys support neither this recipient-key
rotation path nor the recipient alias contract.

The administrator needs `sts:GetCallerIdentity`; `kms:ListKeys`, `DescribeKey`,
`ListResourceTags`, `CreateKey`, `TagResource`, `EnableKeyRotation`, `GetKeyRotationStatus`,
`ListAliases`, and `CreateAlias`; `iam:PutRolePolicy`, `ListRolePolicies`, and
`DeleteRolePolicy`; `dynamodb:PutItem` and `DeleteItem` restricted to
`arn:aws:dynamodb:eu-west-1:269416271598:table/vayada-terraform-lock`;
plus the normal Terraform state/read permissions. The unscoped creation
authority stays on the administrator and is never attached to
the deploy role. After import, use only the exact-ARN steady-state policy.

Rotation is a paused, two-change lane. First merge only the new `vN` map entry
while leaving `current` unchanged; the apply guard deliberately stops the
unimported create. Run the same bootstrap for `vN`, which imports the now-declared
address and verifies that the current alias still targets the old key. Review and
apply the post-import key-policy/allowed-list plan, run the aggregate inventory,
and validate decrypts. Only then use a separate reviewed promotion change to move
`current`; never import before the `for_each` entry exists or move the alias from
the bootstrap script.

The post-import apply guard permits only the imported key policy update, task-role
policy and inert inventory creation, and next-api create-before-destroy task
replacement. The alias must be a no-op targeting the imported key. It validates
the six tags, immutable key properties, outsider/grant denies, exact task actions
and camelCase context, and matching task environment ARNs. Any KMS/alias create,
alias retarget, or unrelated add/change/delete fails before `terraform apply`.
After this one-time set is applied, ordinary plans remain allowed subject to the
existing protected-resource checks; alias promotion requires its own reviewed
guard change. A rotation map-entry PR must likewise add the exact `vN`
post-import fixture/guard set before bootstrap; it must not retarget the alias.
The hosted wrapper derives pre-import, post-import, or steady phase from the
unique managed v1 key and alias plan state. PR diagnostics allow all three;
production apply rejects pre-import and accepts only a validated post-import or
steady plan.

Before the first platform-media plan/apply, extend that bootstrapped role with
CloudFront distribution and Origin Access Control lifecycle permissions, ACM
certificate lifecycle permissions in `us-east-1`, and S3 bucket/configuration
lifecycle permissions (including bucket policy) for `vayada-media-production`.
It also needs IAM role/inline-policy lifecycle permissions for
`vayada-next-api-media-task-role` plus `iam:PassRole` restricted to that role.
Keep the Cloudflare API token limited to DNS edits for the `vayada.com` zone.
These deployment permissions do not belong on the ECS task role; the task role
itself receives only the three object actions declared in `infra/media.tf`.

The app repo uses a separate role (`vayada-github-actions-deploy`) for ECR push only. Neither role holds the other's permissions.

## Preview environments

Not yet defined. Preview environment artifact handling will be specified in a follow-up issue. The production contract above is the initial implementation.

## Monitoring

CloudWatch log groups are created per service under `/ecs/<service-name>`. There is no centralised alerting configured yet — this is a follow-up item.

### Incoming Channex reviews on Next PMS

VAY-1532 review-only activation uses CHANNEX_REVIEW_WEBHOOK_INTAKE_MODE=mutating
while general Channex intake remains observe_only. The existing review worker
processes durable jobs; other capability modes and legacy callbacks stay unchanged.
TF_VAR_CHANNEX_WEBHOOK_SECRET supplies the dedicated token stored in encrypted
SSM /vayada/prod/next-channex-webhook-token and injected as CHANNEX_WEBHOOK_SECRET.
Deploy the review-override-capable API before applying this configuration.

Register only review and updated_review at the production Channex account, with
callback https://next-api.vayada.com/webhooks/channex, send_data=true, and the
X-Vayada-Webhook-Token header. Preserve unrelated subscriptions. Rollback disables
these subscriptions and sets the review override to observe_only. Staging canary
configuration always resets this override to observe_only. App contract and smoke
requirements: engineering/channex-webhook-cutover-plan.md in the application repo.

### Hotel setup track command runtime repair (VAY-965)

`PUT /api/hotel-setup/tracks` uses the ordinary API runtime connection and
needs the setup-track column matrix on `identity.product_entitlements` and
`identity.organization_resource_links`. That matrix is now part of the product
DML grant below (`--grant-runtime-product-dml`); the former
`--grant-hotel-setup-tracks` mode is retired. Never replace this runtime
connection with migration-owner credentials.

### Hotel setup native services retired (VAY-2056)

The public API runs hotel creation, hotel-detail edits, launch settings, the first
pricing currency, Feature Hub Financials and the hotel logo on
`vayada_next_api_runtime` (design: application repo
`engineering/hotel-setup-ordinary-login.md`). Decommission steps 4 and 5 removed
everything that served the former private services:

- **Caller wiring (step 4).** The next-API task definition carries no
  `HOTEL_SETUP_CREATION_COMMAND_*`, `HOTEL_SETUP_COMMAND_*`,
  `HOTEL_SETUP_LOGO_COMMAND_*` or `HOTEL_SETUP_PROFILE_COMMAND_*` admission, origin
  or token, runs on `ecsTaskExecutionRole` and attaches only the shared ECS tasks
  security group.
- **Infrastructure (step 5).** No `vayada-hotel-setup-service` or
  `vayada-hotel-setup-property-service`, internal ALB, target groups, private Route
  53 zones (`hotel-setup-command.vayada.com`, `hotel-setup-property-command.vayada.com`),
  caller/ALB/task security groups or their RDS rules, `/ecs/vayada-hotel-setup*`
  log groups, staged `hotel-setup-creation/prod/*` and `hotel-setup-command/prod/*`
  reader/token secrets, hotel-setup IAM roles (execution, task, bootstrap, logo
  cleanup, `vayada-github-actions-hotel-setup-online`,
  `vayada-next-api-setup-caller-execution`) or the `vayada-hotel-setup-platform-deploy`
  policy. The platform plan role no longer reads hotel-setup secret metadata. The
  destroy needed an authorized operator apply: the platform deploy role cannot
  delete IAM roles, Secrets Manager secrets or ECS services.
- **Tooling (step 5).** The 16 `hotel-setup-*.yml` workflows, the hotel-setup runner
  modes of `scripts/run-target-database-runtime-preflight.sh`, their scripts and
  tests, and the `deployment/hotel-setup-*.json` image inventories are gone. The
  former runbooks live under `docs/historical/hotel-setup/`.

What remains on purpose:

- `scripts/assert-hotel-setup-caller-retained.py` still runs in tf-apply. With no
  wiring on the serving task it passes; it refuses a plan that would drop an
  `enabled` admission.
- `scripts/assert-next-api-split-compatible-image.py` (API deploys and coordinated
  releases) refuses any task definition that still carries hotel-setup caller
  wiring, so an image-only rollback to a pre-VAY-2056 task definition is no longer
  possible.
- Decommission step 6 removed the database side: app migration 0474 dropped the
  scope tables, view, policies, triggers and functions (2026-10-09), and the
  per-hotel logins and scope roles were disabled and then dropped by
  `retire-hotel-setup-database-roles.yml`. The runtime preflight and product DML
  grant no longer list `hotel_setup_` relations.
- Operator follow-up outside Terraform: schedule deletion (with a recovery window,
  never `--force-delete-without-recovery`) of the per-login secrets the bootstrap
  workflows created under `hotel-setup-command/prod/organization/` and
  `hotel-setup-command/prod/property/`; optionally deregister the retained
  `vayada-hotel-setup-*` task definition revisions (`skip_destroy`); delete the
  `hotel-setup-automatic-provisioning` GitHub environment.

#### Retiring the hotel-setup database roles (step 6a and 6c)

`retire-hotel-setup-database-roles.yml` (main only, `platform-mutations-v2`,
`production-ecs-mutations` lock) runs
`run-target-database-runtime-preflight.sh --retire-hotel-setup-roles <step> <phase>
<fingerprint>`. That registers a disposable task: the serving API image, only
`TARGET_DATABASE_ADMIN_URL`, and `retire-hotel-setup-database-roles.mjs`. The task
connects as `vayada_admin` to `vayada_target_prod` (pinned host, CA and
`sslmode=require`).

The runner refuses to start while the serving API task still carries hotel-setup
caller wiring, or while either private hotel-setup service runs a task. The script
then checks:
- it is `vayada_admin`, not a superuser, holds CREATEROLE, and is on a primary
  with PostgreSQL 16+;
- it holds a dedicated advisory lock;
- every role under `vayada_next_hotel_setup_` has a known shape (four parents,
  two readers, per-hotel logins).

1. **`disable` (6a), before app migration 0474.**
   - `inspect` is read-only. It prints a `PLAN` with the roles, their sessions,
     the number of `vayada_admin` grants, a `ready` flag with any blockers, and a
     fingerprint of everything it read.
   - `apply` with that fingerprint does the following:
     - It recaptures and refuses on any drift.
     - It sets every hotel-setup login and reader to `NOLOGIN`.
     - It revokes every grant `vayada_admin` gave a hotel-setup role. A
       `REVOKE` notice that it revoked nothing aborts the run.
     - It commits, then ends their sessions with `pg_terminate_backend`. That
       needs `pg_signal_backend`; if it is missing and a session is live, the
       run reports `COMMITTED_UNVERIFIED`.
     - It verifies the result.
   - Grants the migration owner made stay, for 0474 to revoke. Blocked if
     `vayada_admin` lacks ADMIN OPTION on a login.
2. **`drop` (6c), after 0474 is live.**
   - `inspect` reports blockers until everything below holds:
     - every role is `NOLOGIN` with no session;
     - `vayada_admin` holds ADMIN OPTION on each role;
     - no ACL, `pg_shdepend` entry (in any database) or default privilege
       remains;
     - no policy, function or view still names a hotel-setup role as text
       (`pg_shdepend` cannot see those).
   - `apply` with the fingerprint drops the logins, then the readers, then the
     four parents, in one transaction, and verifies that none remain.
   - It never uses `DROP OWNED BY`.

Failures print `FAIL` (nothing changed), `UNCERTAIN` (the commit outcome is
unknown) or `COMMITTED_UNVERIFIED`. Re-run `inspect` after either of the last two.

#### Retiring the affiliate capture login (VAY-2272)

`vayada_next_affiliate_capture` was made for the affiliate click capture, which
never went live. App migration 0497 retires the policies and functions it was
made for. After 0497 is live, `retire-affiliate-capture-login.yml` (main only,
`platform-mutations-v2`, `production-ecs-mutations` lock) runs
`run-target-database-runtime-preflight.sh --retire-affiliate-capture-login <phase>
<fingerprint>`. That is the same disposable task as the hotel-setup role
retirement, with `retire-affiliate-capture-login.mjs`, connecting as
`vayada_admin` to `vayada_target_prod`.

- `inspect` is read-only. It prints a `PLAN` with the login, its sessions and
  memberships, the grants `vayada_admin` gave it (`adminGrantList`), every other
  grant to or by it (`otherGrantList`), its dependencies (`dependencyList`), a
  `ready` flag with any blockers and a fingerprint. It is blocked while:
  - a policy, function, view, check constraint, default or trigger still names
    the login as text (before 0497);
  - anyone but `vayada_admin` granted it something, or it granted something
    itself (`otherGrantList` says what and who; its grantor revokes it first);
  - another role is a member of it, or it granted memberships;
  - it owns an object, a policy names it as a role, or any dependency remains
    beyond privileges on tables, columns, routines, schemas and databases, in
    this database or the shared catalog;
  - it has a session or a default privilege;
  - `vayada_admin` lacks ADMIN OPTION on it.
- `apply` with that fingerprint recaptures and refuses on any drift. In one
  transaction it revokes the grants `vayada_admin` gave the login (one
  `REVOKE ALL` per object; a `REVOKE` PostgreSQL warns about aborts) and drops it,
  then verifies that it is gone. It never uses `DROP OWNED BY`. If `DROP ROLE`
  still finds a dependency, the run fails with
  `affiliate_capture_login_dependencies_remaining` and changes nothing.
- 0497 removed the policy that kept the login's table writes lock-only, so run
  this soon after W1.

Failures print `FAIL`, `UNCERTAIN` or `COMMITTED_UNVERIFIED`, as above.

#### API runtime login timeouts (VAY-2247)

After the 2026-10-21 incident, where two reads waited on each other's locks forever, Flamur approved two
defaults for `vayada_next_api_runtime` in `vayada_target_prod`:
- `lock_timeout = 10s`: a statement gives up a lock wait after 10 s. The API answers `409 busy_try_again`;
  the app PR that adds that answer goes live first.
- `idle_in_transaction_session_timeout = 2min`: a safety net for a connection stuck in an open transaction.
  It started at 10min. VAY-2297 moved every Stripe, Resend and Channex call out of open transactions or
  capped it at 30 s, and Flamur approved 2min on 2026-10-27. After a week with no 25P03 ("idle-in-transaction
  timeout") in the next-api logs, 60 s is the next step and needs Flamur's yes. Channex accept/decline keeps
  its own `SET LOCAL ... = '3min'`. To go back, change `desired` in `set-api-runtime-timeouts.mjs` and run
  `apply` again; `rollback` resets both settings.

`set-api-runtime-timeouts.yml` (main only, `platform-mutations-v2`, `production-ecs-mutations` lock) runs
`run-target-database-runtime-preflight.sh --set-api-runtime-timeouts <phase> <fingerprint>`. This is the same
disposable task as the login retirements, with `set-api-runtime-timeouts.mjs`, connecting as `vayada_admin`.

- `inspect` is read-only. Its `PLAN` shows:
  - the login, with `adminOption`;
  - the two settings now (`current`) and what apply sets (`desired`);
  - role-wide defaults for them (`roleWide`, which this database's defaults override);
  - the login's other defaults in this database (`otherDatabaseDefaults`);
  - its live sessions;
  - `readyToApply` / `readyToRollback` with their blockers;
  - a fingerprint (sessions are shown, not fingerprinted).

  It is blocked while the login is missing, elevated or unable to log in, or while `vayada_admin` lacks
  ADMIN OPTION on it. Apply is blocked when both are already set, rollback when neither is.
- `apply` with that fingerprint recaptures, refuses on any drift, runs `ALTER ROLE … IN DATABASE
  vayada_target_prod SET` for both in one transaction and verifies. `rollback` does the same with `RESET`.
- Only new sessions pick the defaults up. The API's pools close idle connections after 30 s, so within minutes
  and without a deploy. `SET LOCAL` values in the app (150 ms–5 s) still win inside their transactions.
- If `vayada_admin` lacks ADMIN OPTION, the fallback is the login setting its own defaults
  (`ALTER ROLE CURRENT_USER IN DATABASE … SET`), which PostgreSQL allows for any role.

Failures print `FAIL`, `UNCERTAIN` or `COMMITTED_UNVERIFIED`, as above.

### Target database runtime role: product DML grant (VAY-2054)

The ordinary API login `vayada_next_api_runtime` receives ordinary DML on the
product schemas (`hotel_catalog`, `booking`, `pms`, `distribution`, `finance`,
`platform`; VAY-2272 dropped `marketplace`) plus default privileges for future tables, and is denied a short protected list (credential scope tables,
migration ledger and evidence, worker allowlists,
worker-only Channex and Finance state). On `identity.*` it
only gains `UPDATE (created_at)` on the six tables the API row-locks (platform
#240 precedent: PostgreSQL needs an `UPDATE` privilege on one column for
`FOR SHARE`/`FOR UPDATE`); no authorization column becomes writable, and no
policy or trigger is added because the hotel-setup native preflights pin that
posture. On the two product-link tables the VAY-965 setup-track column matrix
is extended for the product posture only: `identity.product_entitlements`
gains `INSERT (resource_product, resource_type, resource_id)` and
`UPDATE (metadata)`, `identity.organization_resource_links` gains
`UPDATE (status, updated_at)`, so Financials module activation and the new-hotel
Financials default work under the ordinary login (human decision 2026-10-07;
the link status columns served Marketplace offer access, removed in VAY-2272). The decision and the protected list with reasons live in
the application repo at `engineering/api-runtime-database-role.md`; the
executable list is `scripts/grant-target-database-runtime-product-dml.mjs`.

The grant also gives the login `EXECUTE` on two trigger-invoked Channex helpers
(app migrations 0167 and 0314, both invoker rights):
`pms.enqueue_restriction_ari(uuid,text)` and
`pms.claim_channex_external_rate(uuid,text,text,uuid,jsonb)`. The Channex
management worker provisioning (`scripts/channex-management-worker-database.mjs`)
revokes `EXECUTE` on its worker boundary functions from PUBLIC and grants them to
the worker only (the `platform.*` policy helpers also go to the policy-consumer
roles). After that, the API's own writes to `pms.rate_rules`,
`pms.operating_calendar_revisions`, `platform.outbox_events` and
`pms.channex_offer_create_attempts` fire triggers that `PERFORM` those two
helpers as the API login and fail with SQLSTATE 42501 (observed 2026-10-07 on
`PUT /api/pms/properties/:id/operating-calendar`). The list is
`runtimeExecutableFunctions` in the grant script and the preflight. The grant
fails closed when a listed helper is missing (`runtime_function_missing`), is
`SECURITY DEFINER` (`runtime_function_security_definer`) or is not owned by the
migration owner (`runtime_function_owner_required`), and verifies that it added
no other function grant (`runtime_function_execute_scope_too_broad`). A worker
re-provision only revokes from PUBLIC, so the direct grant survives it; if a
migration recreates a helper, re-run the grant. `pms.enqueue_inventory_ari`
(migration 0323) is not on the worker boundary list and keeps PUBLIC `EXECUTE`.

Apply from the operator lane (`--profile vayada`):

```bash
scripts/run-target-database-runtime-preflight.sh --inspect-runtime-product-dml   # dry run: applies, verifies, rolls back
scripts/run-target-database-runtime-preflight.sh --grant-runtime-product-dml
scripts/run-target-database-runtime-preflight.sh preflight
```

The two grant modes refuse to start unless the posture-aware preflight is in the
same checkout, so they cannot run from a `main` that would fail the next
`tf-apply`.

The grant task uses only the migration-owner URL and the pinned RDS CA, runs in
one transaction with a 5 s lock timeout, and fails closed when the login is not
a plain non-owner login without role memberships, when any product relation is
not owned by the migration owner, when an identity lock table has no
`created_at` column, or when the protected list is still writable or readable
after the grant.
Re-running it is a no-op. Run it again after any migration that adds a
protected-class table; the preflight names the relation. Run it again also
after a change to the protected list or the narrowings in this script (VAY-2057
released the pricing authority and quote tables): until then the preflight
reports `runtime_product_dml_missing` for the released relations and the next
`tf-apply` fails. A newly protected relation fails the other way:
VAY-2108 protects every `platform.channex_management_worker_*` table (the
owner-managed Channex worker scope, which the schema-wide grant had left
writable for `platform.channex_management_worker_operations`), and until the
re-run the preflight reports `runtime_protected_relation_write_forbidden`.
It also protects the worker-only Channex offer ARI delivery evidence
(`pms.channex_offer_ari_deliver*`, app migration 0481). 0481 revokes the API
login's writes in the same transaction that creates the tables, so this
pattern goes on `main` before 0481 is released and needs no re-run. A pattern
that matches no table is harmless. If 0481 shipped first, the required-DML
check would fail closed, and a grant re-run would give the writes back.
Before committing it
also runs global posture checks (no TRUNCATE/REFERENCES/TRIGGER/MAINTAIN
anywhere, no default privileges for the login from any other role or schema,
no SECURITY DEFINER EXECUTE, no owned objects, no role memberships, PUBLIC
grants included), so pre-existing drift is never committed together with the
grant. The tf-apply preflight repeats these, except the check for default
privileges set by other roles or in other schemas: only this grant task makes it. The reviewed code and the CA travel in the disposable
task definition, not in the run-task override; the plain `preflight` mode uses
the same path (verified read-only against production on 2026-10-07).

The runtime preflight (`scripts/target-database-runtime-preflight.mjs`, run by
every `tf-apply`) requires the product DML posture: the migration owner's
default privileges must grant the login DML in every product schema, and
anything less fails closed (`runtime_product_dml_posture_partial:<count>`).
Every listed product schema must exist (`runtime_product_schema_missing:<names>`,
grant `runtime_dml_schema_missing`). App migration 0499 dropped `marketplace`
(VAY-2272); both lists dropped it after 0499 was live (P2). Default privileges
for the API login in a schema that came back fail the grant
(`runtime_foreign_default_privileges_forbidden`); in the preflight, such a schema
fails with `runtime_schema_usage_missing` (no usage) or
`runtime_unapproved_relation_write_forbidden` (writable tables).
VAY-2211 removed the legacy allowlist posture; production has reported
`"posture":"product_dml"` on every `tf-apply` since at least 2026-10-13. The
preflight asserts that the no-read list, the name patterns and
`vayada_migration_evidence` are unreadable, and that
every non-protected product relation has `SELECT, INSERT, UPDATE, DELETE`
(`runtime_product_dml_missing`), the protected list and name patterns are not
writable (`runtime_protected_relation_write_forbidden`) or readable
(`runtime_protected_relation_read_forbidden`), audit and domain events stay
append-only, `hotel_catalog.properties` keeps no `DELETE`
and the pricing authority keeps no `DELETE` on its heads and revisions and no
`UPDATE`/`DELETE` on `booking.pricing_quotes`
(`runtime_narrowed_relation_writable`), the six identity lock tables carry the
`created_at` lock column (`runtime_identity_lock_column_missing`), identity
writes stay within the extended product-link column matrix plus that lock column
(`runtime_identity_write_scope_too_broad`), no other schema is
writable, sequences allow at most `USAGE, SELECT`, the login has no role
memberships, and the two trigger-invoked Channex helpers are executable
(`runtime_function_execute_missing`, directly or through PUBLIC where the worker
provisioning has not run).

There is no rollback to the legacy allowlist: VAY-2211 removed the
`--revoke-runtime-product-dml` mode, because the preflight now rejects that
posture and every `tf-apply` would fail. Fix a wrong grant forward by changing
the reviewed lists in the grant script and re-running `--grant-runtime-product-dml`.

### Hotel setup on the ordinary API login (VAY-2056)

From the VAY-2056 next-API release, the public API runs hotel creation, hotel-detail
edits, launch settings, the first pricing currency, Feature Hub Financials and the
hotel logo on `vayada_next_api_runtime` (design: app repo
`engineering/hotel-setup-ordinary-login.md`). New hotels, co-Owners and ownership
transfers need no per-hotel native login, Secrets Manager secret, bootstrap or
protected workflow.

- **No new grant and no `SECURITY DEFINER` exception.** Every hotel-setup definer
  function derives its authority from its native login, so the Owner re-check runs
  in application SQL inside each write transaction. The existing
  `runtime_security_definer_execute_forbidden` check (both postures, and the grant
  transaction's global posture check) is the exact list of definer functions the
  role may execute: none. No `runtimeDefinerFunctions` list is added.
- **Admission variables are inert and no longer a kill switch.** The new image does
  not read `HOTEL_SETUP_CREATION_COMMAND_*`, `HOTEL_SETUP_COMMAND_*`,
  `HOTEL_SETUP_PROFILE_COMMAND_*` or `HOTEL_SETUP_LOGO_COMMAND_*`. They stay
  removed when the caller wiring was retired (decommission step 4); the deploy guard
  now refuses them. Stopping these operations means rolling the API image back.
- **Owner-off markers and row rewrites.** A Feature Hub Owner-off marker counts only
  while it equals the entitlement row's `xmin`. Anything that rewrites rows or
  changes `xmin` (`pg_repack`, `VACUUM FULL`/`CLUSTER`, a logical-replication
  blue/green switchover, dump and restore) cancels every Owner-off marker; affected
  Owners then see Financials as not re-enableable, and an operator re-enables it on
  request.
- **Decommissioned.** The callers were blocked and both private services stopped right
  after acceptance (2026-10-08); the caller wiring, the private infrastructure, the
  `hotel-setup-*` workflows, runner modes and image inventories are retired (see
  "Hotel setup native services retired (VAY-2056)"). There is no native rollback any
  more. The app migration that drops the per-hotel logins' database objects, and the
  `vayada_admin` role drops around it, follow as decommission step 6.
