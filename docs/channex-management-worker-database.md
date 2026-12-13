# Channex worker credential — VAY-2041

This adds a reviewed preparation path; no credential, grant, mapping, or worker
activation is applied by merging. Keep the scoped canary and ARI scheduler paused.
The app image must contain migrations0407/0408/0410, the exact worker matrix,
boundary preflight, and startup gate. Migration0409 remains owned by Finance.

The fixed non-owner login is `vayada_next_channex_management_worker`; its SSM
SecureString is `/vayada/prod/target-database-channex-management-worker-url`.
The application uses `PMS_CHANNEX_MANAGEMENT_DATABASE_URL`. General API runtime
and migration credentials keep their existing mappings. The image entrypoint
removes the migration credential before starting the long-lived API.

After review and deployment authorization, the existing protected one-off runner
supports these distinct phases (examples are instructions, not executed evidence):

```sh
python3 scripts/create-target-database-identity-secret.py --channex-management --check
python3 scripts/create-target-database-identity-secret.py --channex-management --create
bash scripts/run-target-database-runtime-preflight.sh --provision-channex-management-worker
bash scripts/run-target-database-runtime-preflight.sh --grant-channex-management-worker PROPERTY_UUID sha256:REVIEWED_IMAGE_DIGEST
bash scripts/run-target-database-runtime-preflight.sh --preflight-channex-management-worker PROPERTY_UUID sha256:REVIEWED_IMAGE_DIGEST
bash scripts/run-target-database-runtime-preflight.sh
```

The role/secret helpers refuse existing identities instead of rotating them.
Provisioning checks cluster database ACLs and safe non-owner role attributes.
Grant/preflight use the immutable reviewed application image, verify effective
privileges and guards, and permit exactly one reviewed property in the empty
owner-managed allowlist. The grant runner uses the migration owner only in the
bounded task; preflight receives only the dedicated worker secret. Both verify
RDS TLS with the pinned CA and omit credentials from output. They do not enable
processing. Existing unrelated scope is rejected rather than silently removed.

Normal `Deploy App Service` supports `channex_worker_database=true` only for the
paused `next-maps-canary` in `next`, with scoped Channex inventory enabled.
The default is false. Existing mapping is preserved on subsequent paused canary
deployments. The deployment verifies the image can load the worker modules,
then attests actual ECS secret references, property/staging/pause configuration,
and every running task's immutable image digest before switching routes.
Mapping does not enable the worker. Existing published-offer resume guards stay
in place until the exact image containing migration0410 is deployed and verified.

Local evidence: PG16/17 exact-role app tests cover creation, closed ARI,
activation, sync availability receipt/reconciliation, scheduler, retry/dead-letter,
and denied unrelated writes. The unchanged general API preflight passes with
its own role and no worker grants. Platform tests use mocks and a compiled local
image probe; no AWS calls, deployed secret verification or provider writes were
performed. Migration0410 admits provision availability only when the locked
published-offer room exactly matches the active mapping; deploy and preflight
that reviewed revision before scheduling an exclusive provider smoke.

## Connection-only production scope (VAY-2055)

Production `vayada-next-api` may run only Channex `enable` (connection) jobs,
and only for hotels that have no Channex binding yet, so onboarding can prepare
a brand-new hotel for the Airbnb import. The same `vayada_next_channex_management_worker`
login, SSM secret and `PMS_CHANNEX_MANAGEMENT_DATABASE_URL` mapping are reused.
Provisioning, ARI, booking sync, markups and messaging stay `observe_only`, and
the worker's claim query, row-level security and startup preflight each refuse
anything else. The application image must contain migration 0473 and the
matching boundary digests.

Database scope is the operation, not a property list: the owner-managed table
`platform.channex_management_worker_operations` admits `enable`, and policies
admit a hotel's catalog, location, room types, binding claim and connection rows
only while an admitted enable job for that hotel is pending or running. The
worker can insert exactly one active enable claim and one connected connection
row per hotel and can never retarget, release or disconnect an existing binding.

Rollout, in this order, each step reviewed and approved separately
(instructions, not evidence). After VAY-2056 the hotel-setup services, their image
inventories and `vayada-next-api-setup-caller-execution` no longer exist: the API
task runs on `ecsTaskExecutionRole`, which already reads `/vayada/prod/*`, so the
hotel-setup parts of steps 0 and 2 no longer apply. Migration 0473 also changes policies that the
hotel-setup services attest, so the image that contains it must be admitted to
the hotel-setup inventories and deployed to those services together with the
next API; the next API runs the migration at startup.

```sh
# 0. Deploy the image containing migration 0473 to vayada-next-api and the
#    hotel-setup services; verify the running digest is REVIEWED_IMAGE_DIGEST.
# 1. Admit the operation and apply the enable grants with that image. The grant
#    fails closed (policy_drift) until 0473 is applied.
bash scripts/run-target-database-runtime-preflight.sh --grant-channex-connection-worker sha256:REVIEWED_IMAGE_DIGEST
# 2. Admin bootstrap (outside CI): add the worker SSM parameter to the inline
#    policy public-api-existing-parameters-and-exact-setup-tokens on
#    vayada-next-api-setup-caller-execution. The platform deploy role may not
#    change that policy (iam:PutRolePolicy is denied), so Terraform alone fails.
#    Then Terraform: channex_connection_worker_secret_mapped = true. The one-off
#    preflight task inherits the API execution role, so this precedes step 3.
# 3. Prove the dedicated login sees the connection scope and nothing wider.
bash scripts/run-target-database-runtime-preflight.sh --preflight-channex-connection-worker sha256:REVIEWED_IMAGE_DIGEST
# 4. Terraform: channex_connection_worker_enabled = true (worker on, connection
#    mutating). Only after step 0 is live: an older image rejects this shape at
#    startup with channex_worker_scope_unsupported.
```

The grant refuses an operations table that contains anything but `enable` and
leaves the canary property allowlist untouched. `Deploy App Service` keeps the
Terraform-declared connection scope on `next-target-backend` only when the
dedicated secret is mapped and exactly `PMS_CHANNEX_WORKER_ENABLED=true` with
`PMS_CHANNEX_CONNECTION_MODE=mutating` is declared; every other durable
capability is still forced to `observe_only` on each deployment. Inspect the
`pms.channex.management` queue for pending non-enable jobs before and after the
rollout: the connection worker must leave them untouched.

## Claimed booking scope (VAY-2108)

Hotels handed over from legacy get their Channex bookings from `vayada-next-api`.
The target pulls each claimed hotel's Channex booking feed every 5 minutes,
persists the revisions and acknowledges them. Booking sync and the feed pull
run on the ordinary API login, so this stage needs no worker grant: the worker
keeps exactly the connection scope above. Webhook intake stays `observe_only`
(pull only).

Terraform (`infra/channex_claimed_scope.tf`):

- `channex_claimed_scope = "booking"` sets `PMS_CHANNEX_SCOPE=claimed`,
  `PMS_CHANNEX_BOOKING_SYNC_MODE=mutating` and
  `CHANNEX_ADMIN_MANUAL_BOOKING_SYNC_MODE=target-owned` on next-api only. It
  requires the enabled connection worker. The default `"off"` renders the task
  definition unchanged.
- `channex_claimed_scope = "booking_ari"` (P2) adds
  `PMS_CHANNEX_ARI_SYNC_MODE=mutating` and `PMS_CHANNEX_PROVISIONING_MODE=mutating`
  on top of the booking shape: ARI and published-offer provisioning for the
  owned, claimed hotels on the worker's claimed database scope. Markups and
  messaging stay `observe_only`. It needs the claimed grant and preflight (the
  section below) and an image listed in
  `scripts/next-api-channex-claimed-ari-compatible-images.txt` (app D7): a
  booking-only image refuses the pair at startup. `Deploy App Service` keeps the
  pair only when both modes are declared exactly on an exact booking shape,
  otherwise it pauses both and keeps the booking shape; the `tf-apply` readiness
  check accepts the pair only together, on the claimed scope; the deploy,
  rollback and `tf-apply` image guards require a listed claimed-ARI image while
  either mode is declared mutating; and `tf-apply` reruns
  `--preflight-channex-claimed-worker` on the running image before applying a
  plan that declares the pair (`scripts/planned-channex-claimed-ari.py`).
- `channex_owned_property_ids` becomes `PMS_CHANNEX_OWNED_PROPERTY_IDS`
  (comma-separated). A hotel is synced only when it has an active binding claim
  *and* is listed here. The list is non-empty exactly when the scope is
  `"booking"`: the app refuses the claimed scope without the variable, and an
  empty ECS environment value is not relied on. Terraform refuses duplicates,
  non-canonical UUIDs and the four staging/test properties reserved by app
  migration 0432.
- `scripts/next-api-channex-claimed-compatible-images.txt` lists the reviewed
  images that recognise the claimed scope; an older image refuses it at startup
  (`channex_worker_scope_unsupported`). While the current task declares the
  scope, `Deploy App Service` refuses to deploy, or roll back to, an unlisted
  image. `tf-apply` refuses a plan that declares the scope unless every running
  next-api task uses a listed image, because it rolls the new task definition
  out on the running image.

Never set the legacy PMS `CHANNEX_ADMIN_MANUAL_BOOKING_SYNC_MODE`
(`infra/legacy_pms_freeze.tf`) for this: on legacy any non-legacy value
freezes booking polling for every hotel. Legacy stops per hotel through the
handover runbook (`is_active=false`), which must happen before the hotel is
claimed, because Channex feed acknowledgements are shared.

Order, each step reviewed and approved separately (instructions, not evidence):

```sh
# 0. Admit the claimed-capable image to
#    scripts/next-api-channex-claimed-compatible-images.txt, deploy it to next-api
#    and verify the running digest. Keep a listed image as the rollback target.
# 1. First hotel, at handover: legacy disable plus readback, then Terraform
#    channex_claimed_scope = "booking" with channex_owned_property_ids = [that
#    hotel]. Still inert for it: it has no active claim yet.
# 2. The audited claim activation for that hotel starts its 5-minute pull.
# 3. Each further hotel: legacy disable plus readback, add it to
#    channex_owned_property_ids, then activate its claim.
# 4. ARI and provisioning (P2): --grant-channex-claimed-worker, then
#    --preflight-channex-claimed-worker, then a claimed-ARI-capable image is
#    listed (claimed, claimed-ARI and claimed-worker lists) and running, then
#    Terraform channex_claimed_scope = "booking_ari". tf-apply reruns the claimed
#    preflight on the running image whenever the plan declares the pair, so a
#    missing grant or an unlisted worker image fails before the rollout.
```

Kill switches: revoke one hotel's claim or remove it from
`channex_owned_property_ids` (for the last hotel, set the scope to `"off"` with an
empty list), set `channex_claimed_scope = "booking"` (ARI and provisioning off,
bookings kept) or `"off"` (all hotels), and on the database side
`--revoke-channex-claimed-worker`. Order matters for the last one: while
`booking_ari` is live, a D7 image checks the claimed grant at every start, so set
`"booking"` and let `tf-apply` roll it out first, then revoke. Never use the
target Channex disable command for this: it deletes the Channex property.

`Deploy App Service` keeps the claimed booking scope on `next-target-backend`
only when it is declared exactly, on top of the connection scope: `PMS_CHANNEX_SCOPE=claimed`,
booking sync mutating, `target-owned`, a valid owned-property list and
`CHANNEX_WEBHOOK_INTAKE_MODE=observe_only`. Anything else falls back to the
connection scope with every claimed setting removed. The `tf-apply` readiness
check accepts the same two shapes.

## Claimed worker scope: ARI and provisioning for owned hotels (VAY-2108 P2)

App migration 0519 adds the owner-managed table
`platform.channex_management_worker_claimed_operations` (rows `sync_ari` and
`provision`, nothing else) and the helper
`platform.channex_management_worker_claimed_scope(kind, resource)`. The worker's
policies admit a hotel's rows on the claimed branch only while the worker can
read that table and it holds the admitted operation, and only for hotels with an
active binding claim on the same external id as a connected (or degraded)
connection. The table is on purpose not in the app's privilege matrix (that
matrix gates every next-api start), and 0519 revokes the API login's writes on
it: its SELECT comes only from the grant mode below.

Runner modes, each with the immutable digest of a listed image
(`scripts/next-api-channex-claimed-worker-images.txt`: reviewed images whose
worker boundary accepts the post-0519 database, one `<app sha> <digest>` line per
image; the next image swap is one added line):

```sh
# Migration owner: the connection-grant prerequisites (function grants, exactly
# 'enable' in the operations table, the matrix grants), then GRANT SELECT on the
# claimed table to the worker and insert sync_ari and provision. Refuses a table
# the owner does not own or that holds any other row. Ends with the boundary
# check {connectionScope, claimedScope}.
bash scripts/run-target-database-runtime-preflight.sh --grant-channex-claimed-worker sha256:LISTED_IMAGE_DIGEST
# Worker login, read-only: the boundary with {connectionScope, claimedScope}.
# tf-apply runs this itself, on the running image, before applying booking_ari.
bash scripts/run-target-database-runtime-preflight.sh --preflight-channex-claimed-worker sha256:LISTED_IMAGE_DIGEST
# Migration owner, the database-side kill switch: delete both rows, REVOKE SELECT,
# then the connection-only boundary (the exact 0519 baseline).
bash scripts/run-target-database-runtime-preflight.sh --revoke-channex-claimed-worker sha256:LISTED_IMAGE_DIGEST
```

The grant is inert for the running image: an E1 image (app #3117, main
`44cb6f230` and later) that does not ask for `claimedScope` accepts the table
with exactly those two rows, and the claimed helper grants nothing to a worker
that cannot read the table. While the grant is applied, every deploy and
rollback target must be an E1 image or later: an older image refuses the
worker's extra read at startup (`table_privileges`). To roll back further, run
the revoke first; it restores the exact 0519 baseline. The worker only runs ARI
and provisioning for claimed hotels once Terraform declares
`channex_claimed_scope = "booking_ari"` on an image listed as claimed-ARI
capable (app D7).

The delivery tables of app migration 0520 (`pms.channex_offer_ari_deliver*`)
are listed by D3 images as optional matrix entries; the connection and claimed
grants skip them. They get their grants from the delivery grant mode below. The batched
availability tables of app migration 0560 work the same way (batch grant mode
below).

## Delivery worker scope: ongoing offer ARI (VAY-2108 D3)

App D3 (#3786) lists the three 0520 delivery tables in the worker's privilege
matrix as optional (`optionalChannexDeliveryRelations`), and migration 0521
(D3a, #3787) gives them the worker's row security. The D3 image starts with or
without the delivery grants while `PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED` is
off; with it on, its boundary requires them (`offerDelivery`). The grants come
only from this mode, so a connection or claimed grant re-run on a D3 image never
widens the worker to the delivery tables before 0521 is live.

Runner modes, each with the digest of an image listed in
`scripts/next-api-channex-delivery-worker-images.txt` (the first is release R4,
app main 2178452a4; admit the next image with one `<app sha> <digest>` line; the
test suite, not the runner, checks that the line is also in the claimed-worker
list):

```sh
# Migration owner: the connection and claimed prerequisites (the claimed scope
# must already be granted), then the matrix grants of exactly the three delivery
# relations. Every delivery mode is refused before connecting on an image whose
# matrix does not list exactly those three as optional. Ends with the boundary
# check {connectionScope, claimedScope, offerDelivery}: it fails closed with
# rls_disabled until 0521 is applied.
bash scripts/run-target-database-runtime-preflight.sh --grant-channex-delivery-worker sha256:LISTED_IMAGE_DIGEST
# Worker login, read-only: the same boundary.
bash scripts/run-target-database-runtime-preflight.sh --preflight-channex-delivery-worker sha256:LISTED_IMAGE_DIGEST
# Migration owner, the database-side kill switch: REVOKE ALL on the three
# relations, then the claimed boundary without the delivery option.
bash scripts/run-target-database-runtime-preflight.sh --revoke-channex-delivery-worker sha256:LISTED_IMAGE_DIGEST
```

Order: the D3 image is serving (it refuses a database without 0519 and 0520),
then 0521 (D3a) is live, then the delivery grant and preflight, then the app
switch `PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED=true` on a claimed `booking_ari`
next-api (a Terraform change of its own, reviewed when the switch is due).
Switching off goes the other way: the app switch off first (a next-api whose
switch is on fails its next start with `grant_missing` once the grants are
gone), then `--revoke-channex-delivery-worker`.

## Batch worker scope: batched availability sends (VAY-2565)

App #4331 lists the four batched availability tables of migration 0560
(`pms.channex_room_availability_deliver*`) in the worker's privilege matrix as
optional (`optionalChannexAvailabilityBatchRelations`). Migration 0561 (#4334)
gives them the worker's row security, and makes a single-night send wait while
a batch of the same hotel is open. The image starts with or without the batch
grants while `PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS` is empty. Once that
list names a hotel, its boundary requires the grants (`availabilityBatch`). From app VAY-2679 on it also
requires them while self-serve hotels batch: ownership from claims and `PMS_CHANNEX_SELF_SERVE_BATCH` not
`false` (the default).
The grants come only from this mode. The connection, claimed and delivery
grants leave the four tables out, so re-running them on a batch-capable image
never widens the worker to these tables.

Runner modes, each with the digest of an image listed in
`scripts/next-api-channex-batch-worker-images.txt`. The first entry is batch 40,
app main 24051b4b0, the first image whose boundary accepts the post-0561
database. Admit the next image with one `<app sha> <digest>` line; the test
suite checks that the line is also in the claimed-worker list.

```sh
# Migration owner: the connection and claimed prerequisites (the claimed scope
# must already be granted), then the matrix grants of exactly the four batch
# relations. Every batch mode is refused before connecting on an image whose
# matrix does not list exactly those four as optional. Ends with the boundary
# check {connectionScope, claimedScope, availabilityBatch}: it fails closed
# until 0561 is applied.
bash scripts/run-target-database-runtime-preflight.sh --grant-channex-batch-worker sha256:LISTED_IMAGE_DIGEST
# Worker login, read-only: the same boundary.
bash scripts/run-target-database-runtime-preflight.sh --preflight-channex-batch-worker sha256:LISTED_IMAGE_DIGEST
# Migration owner, the database-side kill switch: REVOKE ALL on the four
# relations, then the claimed boundary without the batch option. First set
# channex_self_serve_batch = false, empty channex_availability_batch_property_ids
# and apply; otherwise the next start of next-api's worker refuses (grant_missing).
bash scripts/run-target-database-runtime-preflight.sh --revoke-channex-batch-worker sha256:LISTED_IMAGE_DIGEST
```

**Order:**
1. 0560 is live.
2. The #4331 image is serving. Its preflight needs the 0560 tables.
3. 0561 is live.
4. The batch grant and preflight.
5. List one hotel in `PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS` (Aether first). This is a change of its own, reviewed when it is due.

**Listing a hotel (step 5).** Terraform variable `channex_availability_batch_property_ids` in
`infra/channex_claimed_scope.auto.tfvars.json`, empty by default. An empty list adds nothing to the
next-api task definition. A listed hotel must be one of `channex_owned_property_ids`, with
`channex_claimed_scope = "booking_ari"` (Terraform precondition). Before it reaches next-api:

- tf-apply checks that every running next-api task uses an image on
  `scripts/next-api-channex-batch-worker-images.txt` (`assert-planned-channex-claimed-image.py`),
  then reruns `--preflight-channex-batch-worker` on the running image
  (`planned-channex-availability-batch.py`). A missing grant fails before the rollout.
- While a hotel is listed, every release (and its rollback image) must be on the batch list
  (`assert-next-api-split-compatible-image.py`). Admit each new image there, as on the claimed and
  delivery lists, or the release stops at the guard.
- The worker pause keeps the list only next to the kept booking_ari pair and only for owned hotels;
  otherwise it drops it (single-night sends). Canaries never carry it.

**Undo:** set the list back to `[]` and apply. tf-apply redeploys next-api without the variable, and
the hotel goes back to single-night sends; its next sync first settles a batch that is still open.
Leave the batch grant in place (see above). While next-api is held, tf-apply refuses any change to the
list before applying (a held API keeps, and a resume copies, its serving task definition): resume
next-api first, then apply, and check the serving task definition afterwards.

Revoke only while no hotel is listed **and** no hotel has ever sent a batch. Once a hotel has sent batches, the sync judges its nights by the batch tables. Without the grant, it would judge them by single-night sends only.

## Self-serve set-up: the mapping insert and the bank-transfer read (VAY-2656)

Two grants belong to the self-serve scope. The app's image lists them as optional, and only the modes
below add or remove them. Every other Channex worker mode, a revoke included, leaves them alone.

| Grant | Listed in the image as | Images that list it |
| --- | --- | --- |
| INSERT on `pms.channel_room_type_mappings` (needs app 0580's policy) | `optionalChannexClaimedGrants` | every image on the self-serve list |
| SELECT (`property_id`, `enabled`) on `finance.bank_transfer_destinations` | `optionalChannexReadGrants` | from the release with app #4551 |

The worker needs the read for any hotel that accepts bank transfer: before it creates or updates a
rate, it checks that the hotel has an enabled bank destination. The encrypted bank details stay closed.
The table has no row security, so the two columns are readable for every hotel.

```sh
# Migration owner: adds both grants. Ends with the boundary check {claimedScope, selfServeProvisioning}.
bash scripts/run-target-database-runtime-preflight.sh --grant-channex-self-serve-worker sha256:LISTED_IMAGE_DIGEST
# Worker login, read-only: the same boundary. It requires the insert, but not the read: the read stays
# optional, so a PASS here does not prove that it exists. The grant mode's PASS does.
bash scripts/run-target-database-runtime-preflight.sh --preflight-channex-self-serve-worker sha256:LISTED_IMAGE_DIGEST
# Migration owner: takes both grants back.
bash scripts/run-target-database-runtime-preflight.sh --revoke-channex-self-serve-worker sha256:LISTED_IMAGE_DIGEST
```

**Adding the read.** An image that doesn't list it refuses to start while it exists
(`channex_worker_column_privileges`), so the order matters:

1. Deploy the image that lists the read. It starts with or without the grant.
2. Wait until every running next-api task uses that image.
3. Remove every older image from `scripts/next-api-channex-self-serve-worker-images.txt`. While self-serve
   is on, releases and their rollback images must be on that list
   (`assert-next-api-split-compatible-image.py`), so this blocks a rollback to an image that can't start.
4. Run the grant mode with that image's digest, then the self-serve and batch preflights.

**Rolling back to an image from before the read.** Do this in order:

1. Set `channex_self_serve = false`, empty the pilot list, and apply. The serving image requires the
   insert while self-serve is on, so don't revoke first.
2. Run `--revoke-channex-self-serve-worker` with the **serving** image's digest. An older image doesn't
   know the read and can't take it back.
3. Run `--preflight-channex-claimed-worker` with the **rollback** image's digest. It runs that image's own
   boundary on the database as it is now, and it must PASS. With self-serve off, the deploy guard no longer
   checks the list, so this step is what catches a read that is still granted.
4. Roll back.

After the revoke, price syncs stop for hotels that accept bank transfer, until the grant is back.

## Booking.com and Airbnb messages in the PMS Inbox (VAY-2605)

Terraform variables `channex_message_property_ids` and `channex_message_reply_property_ids` in
`infra/channex_claimed_scope.auto.tfvars.json` become `PMS_CHANNEX_MESSAGE_PROPERTY_IDS` and
`PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS` on next-api. An empty list adds nothing to the task definition.
Message hotels must be owned hotels under the claimed scope, and reply hotels must be message hotels
(Terraform precondition; the app refuses anything else at startup).

- A listed hotel's Channex message webhooks are imported into the PMS Inbox, although
  `CHANNEX_WEBHOOK_INTAKE_MODE` stays `observe_only`. Bookings keep the pull.
- Staff of a hotel on the reply list answer Booking.com and Airbnb guests from the Inbox through Channex.
  Other hotels see "answer in Booking.com or Airbnb for now".
- `PMS_CHANNEX_MESSAGING_MODE` stays `observe_only`: no install_messaging and no OTA actions (close, no
  reply needed, Airbnb pre-approve).
- Both run on the API runtime login. They need no grant, no preflight and no image list. An image
  without the lists ignores them.
- Each hotel also needs its own Channex webhook with event mask `message` to next-api's
  `/webhooks/channex`, with the existing token. That is a Channex change, made outside Terraform.
- The worker pause keeps both lists only next to a kept claimed booking shape, and only for owned
  hotels. Canaries never carry them.

**Undo replies:** take the hotel off the reply list and apply. **Undo everything:** switch the hotel's
Channex message webhook off (this stops new messages at once), then empty both lists and apply.

## Claimed booking staging canary (VAY-2108)

`Deploy App Service` with service `next-maps-canary`, environment `next` and
`channex_staging_booking=true` runs the claimed booking pull (every 5 minutes:
fetch the Channex booking feed, persist, acknowledge) for the synthetic property
`65f6b2fc-c783-4963-9d6b-a85f82319769` against staging Channex, with the staging
key, `PMS_CHANNEX_WORKER_ENABLED=false`, no worker or webhook secret and
background workers off. It excludes the restrictions canary (`channex_staging`)
and its options, and refuses to start while that canary's routes exist: remove it
first (service `next-maps-canary-remove`). The image must report
`channexManagement.scope === "claimed"`.
Every other canary mode drops the claimed settings it would otherwise copy from
production next-api and forces booking sync to `observe_only`, so a canary never
pulls production hotels.
Every canary mode also sets `FINANCE_EXPORT_WORKER_ENABLED=false` and drops the
export worker's credential: canaries run without background workers, and the app
refuses an enabled export worker without them, so a canary never runs Finance exports.
