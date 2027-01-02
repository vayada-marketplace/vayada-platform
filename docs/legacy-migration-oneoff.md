# Legacy migration one-off tasks (VAY-1362)

The legacy migration runs once. Its production steps are started by
`scripts/legacy-migration-oneoff.sh` from the operator's machine, with the
`vayada` AWS profile. Each step needs Flamur's explicit go first, naming the
command and the run file's SHA-256. No Terraform, no new IAM roles and no
GitHub workflow are involved.

## Commands

| Command | Task gets | Confirmation (third argument) |
|---|---|---|
| `target:migration-status` | target DB only | `MIGRATION_STATUS:<run>` |
| `target:cutover:abort` | target DB only | `ABORT_CUTOVER:<run>` (the CLI checks it again) |
| `target:source:extract` | target DB, 4 source DBs, media (unused) | `SOURCE_EXTRACT:<run>:<source-run>` |
| `target:cutover` | target DB, 4 source DBs, media | `PRODUCTION_CUTOVER:<run>:<source-run>` (the CLI checks it again) |

```bash
EVIDENCE_DIR=<0700 evidence folder> caffeinate -i bash scripts/legacy-migration-oneoff.sh <command> <run-file.json> <run-file-sha256> <confirmation>
EVIDENCE_DIR=<0700 evidence folder> caffeinate -i bash scripts/legacy-migration-oneoff.sh watch <task-arn>
```

A cutover can take an hour. Run the script as a background command; Claude's
foreground commands stop after 10 minutes. If the script dies anyway (lost
network, sleep, a killed shell), the task keeps running. **Never rerun the
step:** `watch <task-arn>` re-attaches from the task record in the evidence
folder, saves the log and returns the exit code.

`target:cutover` runs the source extraction itself. Do not run
`target:source:extract` before it; that would only repeat the extraction.
Use it on its own only for a standalone extraction, and check that its report's
`runId` equals the run file's `sourceRunId`.

## Channex handover (VAY-2108)

Per hotel, the audited `target:channex:handover` executor (application
`packages/backend-migration/src/cli/channexHandover.ts`) runs through the same
one-off task path, in two steps:

```bash
EVIDENCE_DIR=<0700 evidence folder> bash scripts/legacy-migration-oneoff.sh channex-handover-plan <request.json>
EVIDENCE_DIR=<0700 evidence folder> bash scripts/legacy-migration-oneoff.sh channex-handover <request.json> CHANNEX_HANDOVER:<action>:<property>:<plan sha256>
```

The request file holds exactly one action for one hotel:

| `action` | Fields besides `action`, `property` and `approvalRef` (printable ASCII, 3–200 characters) |
|---|---|
| `activate` | `legacyDisabledAt` (ISO 8601 with `Z` or an offset) and `legacyReadbackFile`, a non-empty regular file (not a symlink) in the evidence folder holding the legacy-disable readback. The script passes its SHA-256 to the CLI. |
| `attach` | the `activate` fields, plus `externalProperty` (the existing Channex property id, lowercase UUID) and `manifestFile`, a regular file in the evidence folder holding exactly one JSON object, under 64 KB and under 16 KB once gzip+base64 encoded (the task definition is capped at 60 KB): the reviewed room and rate mapping (`capabilities`, `roomTypes`, `unmappedRoomTypeIds`, see the application CLI). The script passes it to the CLI as `--manifest @manifest` through `LEGACY_MIGRATION_FILES`, and binds its SHA-256 in the plan. |
| `revoke` | `reason` (printable ASCII, 3–500 characters) |
| `open-sales`, `close-sales` | none |

`approvalRef` and `reason` must not start with `@` or `-`.

- **Plan:** the CLI's own dry run in a read-only transaction. The task uses the
  digest of the single running `vayada-next-api` task, which must be listed in
  `scripts/next-api-split-compatible-images.txt`. Its definition holds only the
  migration secret (`/vayada/prod/target-database-url`, pinned to
  `vayada_target_prod_user` @ `vayada_target_prod`), the pinned RDS CA and TLS
  preload, no task role, and the family `vayada-channex-handover-oneoff`.
  - The script saves `channex-handover-<action>-<property>-plan.json` (0600).
    It holds the CLI's plan and the CLI's `planSha256`, plus the script's
    binding: the request SHA-256, the exact CLI arguments (including the
    readback SHA-256), the image digest, the network, the cluster, and the
    SHA-256s of this script, its task launcher and the TLS preload.
  - The plan SHA-256 is SHA-256 of `<CLI plan sha>:<binding sha>`. A re-plan on
    another image, network or code therefore gives a new plan SHA, and an older
    go no longer matches.
  - It prints the plan SHA and the line to run after the go.
- **Go:** Flamur names that plan SHA-256 in
  `CHANNEX_HANDOVER:<action>:<property>:<plan sha>`.
- **Apply:**
  - Before any AWS call, the script refuses a go for another plan or a changed
    request.
  - It then recomputes the binding from the live service. It refuses unless the
    plan SHA it gets is the one the go names ("Re-plan and get a new go").
  - It passes `--apply <CLI plan sha>`. The CLI re-plans under row locks and
    refuses `plan_changed` on any difference, so the approval reference, the
    readback and every other input stay exactly as approved.
- **Result:** `channex-handover-<action>-<property>-result.json` is written
  only when the CLI exits 0 and prints exactly one JSON line with
  `applied: true` for the CLI plan SHA. A `CHANNEX_HANDOVER_COMPLETE` line, when
  printed, must name the same action, hotel and CLI plan SHA. The CLI's JSON
  line must stay under 16 KB, because Docker splits longer log lines. A longer
  line fails closed with "no plan recorded".
  - The folder then refuses that action for that hotel again: use a new folder.
  - If the script is interrupted, `watch <task-arn>` saves the log. Never rerun
    the apply blindly: inspect the log, then re-plan.
- **Not a migration command:** handover runs never use a run file. The generic
  `<command> <run-file>` path refuses `target:channex:handover:*`, and handover
  runs refuse to start while any one-off migration or handover task is running.
- **Provider access:** none. `open-sales`/`close-sales` only change the hotel's
  offer targets in the database; the claimed Channex worker then pushes the
  change. No step deletes or disables a Channex property.

## WorkOS user resync (VAY-2479)

From 20 Sep to 4 Nov 2026 the legacy-owner guard dead-lettered WorkOS
"user created/updated" webhooks for existing users (VAY-2478). WorkOS was told
they arrived, so it never resends them. The resync re-reads each affected user
from WorkOS and applies the webhook's own update to our copy. It runs the
application CLI `apps/api/src/cli/workosUserResync.ts` in two steps:

```bash
EVIDENCE_DIR=<0700 evidence folder> bash scripts/legacy-migration-oneoff.sh workos-user-resync-plan VAY-2479
EVIDENCE_DIR=<0700 evidence folder> bash scripts/legacy-migration-oneoff.sh workos-user-resync VAY-2479 WORKOS_USER_RESYNC:<plan sha256>
```

- **What the CLI touches:**
  - It picks open dead letters with reason `identity_reconciliation_failed`
    and the guard's summary on WorkOS `user.created`/`user.updated` receipts.
  - For each linked real user, it reads the user from WorkOS (read-only GET)
    and runs the webhook's `updateLinkedWorkosUser`: users email, name and
    status, and the WorkOS link's email, verified flag and profile.
  - It then marks that user's dead letters `resolved`, with one
    `workos.webhook.normalized` audit row per receipt (`ignored` for a deleted
    user, whose details it never changes).
  - Smoke dead letters are marked `acknowledged`. A user counts as smoke when
    our email, or every webhook email, ends in `.test` (privacy erasure
    rewrites our email).
  - If the identity login cannot read the legacy-owner receipts (the
    VAY-2478 failure), the plan refuses with `legacy_owner_guard_unreadable`
    instead of reporting users as protected.
- **What it never does:**
  - It never creates a user or link. A WorkOS ID with no linked user, or a
    user WorkOS no longer has, is skipped and reported, and its dead letters
    stay open.
  - It changes no membership, writes nothing to WorkOS and sends no email.
- **Task:**
  - It runs on the digest of the single running `vayada-next-api` task, which
    must be listed in `scripts/next-api-split-compatible-images.txt`. The new
    CLI must already be in that image, so the app PR has to be released first.
  - The definition holds only the identity login
    (`/vayada/prod/target-database-identity-runtime-url` as
    `AUTH_DATABASE_URL`) and the WorkOS API key (`/vayada/prod/workos-api-key`).
    It also has the pinned RDS CA and TLS preload, no task role, and the
    family `vayada-workos-user-resync-oneoff`.
  - The launcher pins `AUTH_DATABASE_URL` to `vayada_next_identity_runtime`
    @ `vayada_target_prod` and refuses any other database URL in that task.
    The CLI also refuses unless `current_user` is the identity login.
- **Plan:** the CLI's dry run. It reads in a READ ONLY transaction and only
  calls WorkOS GET.
  - The script saves `workos-user-resync-plan.json` (0600). It holds the
    CLI's plan, the CLI's `planSha256` and the script's binding: approval
    reference, arguments, image, network, cluster, and the SHA-256s of this
    script, its launcher and the TLS preload.
  - The printed plan lists users by the last 8 characters of their WorkOS ID,
    with the outcome, the names of the fields that would change, and counts.
    It never prints names or emails.
  - The plan SHA-256 is SHA-256 of `<CLI plan sha>:<binding sha>`.
- **Go:** Flamur names that plan SHA-256 in `WORKOS_USER_RESYNC:<plan sha>`.
- **Apply:**
  - Before any AWS call, the script refuses a go for another plan or another
    approval reference.
  - It recomputes the binding and refuses unless it gives the go's plan SHA.
  - It passes `--apply <CLI plan sha>`. The CLI re-plans and refuses
    `plan_changed` unless the plan is identical: same users, same dead
    letters, same values before and after.
  - Each user is written in one transaction, under the webhook's provider
    lock. That transaction refuses `user_changed_since_plan` (with the user's
    short reference) if the user changed after the re-plan.
  - The CLI prints one `progress` line per committed user, so a run that
    stops halfway shows how far it got. Once an apply has run from a folder,
    `workos-user-resync-plan` refuses in that folder, so the applied plan stays
    on record: re-plan in a new folder and get a new go.
- **Result:** `workos-user-resync-result.json` is written only when:
  - the CLI exits 0;
  - it prints exactly one JSON line with `applied: true` for the CLI plan SHA;
  - it prints `WORKOS_USER_RESYNC_COMPLETE planSha256=<that sha> updated=… resolved=… acknowledged=… skipped=…`.

  The folder then refuses another apply: use a new folder. A second dry run
  afterwards lists only the skipped users, and applying it writes nothing.
- **Not a migration command:** the generic `<command> <run-file>` path refuses
  `identity:workos:user-resync`. A resync refuses to start while any one-off
  migration, handover or resync task is running, and they refuse while it runs.

## Channex message backfill (VAY-2605)

The PMS Inbox receives Booking.com and Airbnb messages from Channex webhooks
since 4 Dec 2026. Decision 264: the older conversations of current and
upcoming stays (Tiga and Aether) are imported once, marked as read. The
backfill runs the application CLI `apps/api/src/cli/channexMessageBackfill.ts`
in two steps. Property ids are comma-separated; their order does not matter.

```bash
EVIDENCE_DIR=<0700 evidence folder> bash scripts/legacy-migration-oneoff.sh channex-message-backfill-plan VAY-2605 <departing-from YYYY-MM-DD> <property-id,property-id>
EVIDENCE_DIR=<0700 evidence folder> bash scripts/legacy-migration-oneoff.sh channex-message-backfill VAY-2605 <departing-from> <property-ids> CHANNEX_MESSAGE_BACKFILL:<plan sha256>
```

- **What the CLI touches:**
  - For each hotel, it needs exactly one connected Channex connection with the
    Messages app installed. Otherwise it refuses `connection_not_ready`.
  - It reads the hotel's Channex bookings departing on or after the date, then
    keeps those that are not cancelled. It reads the Channex threads of those
    bookings and their messages. Channex is only read (GET).
  - It stores each message through the webhook import's own code, in history
    mode:
    - a new conversation starts `done` (reason `channex_history_import`) with
      no unread messages;
    - an existing conversation keeps its attention state, follow-up and
      unread count, and its newest message stays the newest.
  - Each stored message gets the usual `pms.inbox.message.ingested` audit row,
    with `historyImport: true`.
- **What it never does:**
  - It sends nothing to a guest and writes nothing to Channex.
  - It copies no attachment files, because the task has no task role and so
    no media access. A message that is only an attachment is left out; a
    message with text keeps its text. Both are counted in the plan.
  - A message from a sender the import does not support (the Channex
    "agent") is left out and counted.
  - Messages already in the Inbox (same Channex message id) are not written
    again.
- **Task:**
  - It runs on the digest of the single running `vayada-next-api` task, which
    must be listed in `scripts/next-api-split-compatible-images.txt`. The CLI
    must already be in that image, so the app PR has to be released first.
  - The definition holds only the next-api runtime login
    (`/vayada/prod/target-database-runtime-url` as `TARGET_DATABASE_URL`) and
    the Channex API key (`/vayada/prod/channex-api-key`), with
    `CHANNEX_API_BASE_URL=https://app.channex.io`. It also has the pinned RDS
    CA and TLS preload, no task role, and the family
    `vayada-channex-message-backfill-oneoff`.
  - The launcher pins `TARGET_DATABASE_URL` to `vayada_next_api_runtime`
    @ `vayada_target_prod` and refuses any other database URL in that task.
    The CLI also refuses unless `current_user` is the runtime login.
- **Plan:** the CLI's dry run. Database reads run in READ ONLY transactions.
  - The script saves `channex-message-backfill-plan.json` (0600). It holds the
    CLI's plan, the CLI's `planSha256` and the script's binding: arguments,
    image, network, cluster, and the SHA-256s of this script, its launcher and
    the TLS preload.
  - The printed plan has counts only, per hotel and in total: conversations
    selected, already in the Inbox, to create, linked to a PMS booking;
    messages to insert (inbound and outbound), already in the Inbox,
    attachment-only skipped, attachments not copied, unsupported skipped. It
    never prints names or message text.
  - The CLI plan SHA covers which messages go into which conversation.
  - The plan SHA-256 is SHA-256 of `<CLI plan sha>:<binding sha>`.
- **Go:** the coordinator names that plan SHA-256 in
  `CHANNEX_MESSAGE_BACKFILL:<plan sha>`.
- **Apply:**
  - Before any AWS call, the script refuses a go for another plan, or with
    another approval reference, date or hotel list.
  - It recomputes the binding and refuses unless it gives the go's plan SHA.
  - It passes `--apply <CLI plan sha>`. The CLI re-plans and refuses
    `plan_changed` unless the same messages would go into the same
    conversations. A guest who writes between plan and apply changes the plan:
    re-plan in a new folder and get a new go.
  - Each message is written in its own transaction. The CLI prints one
    `progress` line per conversation (the last 8 characters of its Channex
    id), so a run that stops halfway shows how far it got. Once an apply has
    run from a folder, `channex-message-backfill-plan` refuses in that folder,
    so the applied plan stays on record. Messages already written are skipped
    by the next run.
- **Result:** `channex-message-backfill-result.json` is written only when:
  - the CLI exits 0;
  - it prints exactly one JSON line with `applied: true` for the CLI plan SHA;
  - it prints `CHANNEX_MESSAGE_BACKFILL_COMPLETE planSha256=<that sha> threadsCreated=… threadsExtended=… messagesInserted=… duplicates=…`.

  The folder then refuses another apply: use a new folder. A second dry run
  afterwards shows 0 messages to insert.
- **Not a migration command:** the generic `<command> <run-file>` path refuses
  `pms:channex:message-backfill`. A backfill refuses to start while any one-off
  migration, handover, resync or backfill task is running, and they refuse
  while it runs.

## What one call does

1. **Before any AWS call, it checks the inputs:**
   - `EVIDENCE_DIR` is a 0700 folder;
   - the command is on the allow-list;
   - the run file's SHA-256 equals the approved one;
   - the run file has the `vay1360` run ID, the `vay1351` source run ID and the image pair, and that pair (`sourceSha imageDigest`) is listed in `scripts/next-api-split-compatible-images.txt`;
   - the confirmation is exact;
   - every argument is a string, and the inputs are named JSON documents.
2. **Before starting anything:** it clears inherited AWS credentials and the
   overrides `AWS_ENDPOINT_URL*`, `AWS_CONFIG_FILE`, `AWS_SHARED_CREDENTIALS_FILE`
   and `AWS_CA_BUNDLE`, and
   requires the `vayada` profile to resolve to account `269416271598`. It refuses if a
   one-off migration or Channex handover task is still running.
3. **It registers one disposable task definition.** The family is
   `vayada-legacy-migration-oneoff-target` or `-source`. That is never the
   `vayada-next-api` family, so `tf-apply` will not roll a service onto it.
   - **Image and command:** the pinned next-api image. The command is
     `scripts/legacy-migration-oneoff.mjs`, which accepts only its kind's
     commands, runs `node /app/packages/backend-migration/dist/cli/…`, logs flag
     names only, and keeps the CLI's exit code.
   - **Roles:** the existing `ecsTaskExecutionRole`. Source tasks also get the
     existing `vayada-next-api-media-task-role`.
   - **Secrets:**
     - `TARGET_DATABASE_URL` comes from `/vayada/prod/target-database-url`, the
       migration secret next-api already maps as `TARGET_DATABASE_MIGRATION_URL`.
     - Source tasks also get `/vayada/prod/legacy-migration-source-{auth,booking,marketplace,pms}-url`.
   - **Media settings:** copied from the running next-api task (bucket and
     CDN), plus the legacy media bucket allow-list.
   - **Database pins and TLS:** the pinned RDS CA (`rehearsal/rds-ca-rsa2048-g1.pem`,
     SHA-256 `f5c5f92a…`, checked by the script and again in the task). Before
     the CLI starts, the dispatcher checks every database URL:
     - the target must be host `vayada-database.c7eiqkoq4as4.eu-west-1.rds.amazonaws.com`,
       port 5432, `vayada_target_prod`, user `vayada_target_prod_user`;
     - the sources must be the run file's `sourceHost` (an RDS host in this
       account, never the production `vayada-database`) and `sourceUser`, with
       the expected database names.

     A URL that does not match is refused (exit 64). The CLI starts with
     `node --require scripts/legacy-migration-tls.cjs` (SHA-256 pinned in the
     dispatcher), which wraps `pg.Client` and `pg.Pool` before the CLI imports
     pg. Every client and pool gets the explicit TLS
     object `{ ca: <pinned RDS CA>, rejectUnauthorized: true, servername:
     <host> }`, which verifies the certificate and hostname. Any host or port
     that is not pinned is refused, and so is any query parameter other than
     `application_name`, because pg would let it override the URL. The URLs
     still carry `sslmode=verify-full` with the CA, as a fallback for any
     client the preload did not patch. This is the same object the app's
     historical-binding preflight uses. A proof against the real pg 8.21 (as
     imported by the CLIs) is in the evidence folder.
4. **It runs the task once** on the `vayada-target-database-runtime-preflight`
   cluster, with next-api's network. Arguments and inputs travel inside the
   definition (up to about 60 KB), not as overrides (8 KB). It writes a task
   record (`task-<id>.json`) to the evidence folder.
5. **It waits and keeps the evidence.** It waits up to 4 hours and rides out
   short AWS errors. It saves the task log to `EVIDENCE_DIR` (0600), then
   deregisters and deletes the definition. A running task is never affected,
   though CloudTrail still records the request. It exits with the CLI code:
   - `0`: done
   - `4`: awaiting smoke
   - `1`: failed, including a parity NO-GO (`PARITY_NOT_GO`)
   - `64`: the dispatcher refused the inputs

It never stops or reruns a task. After a failure or a timeout, check the task
and `target:migration-status` before doing anything else.

## Run file (kept in the evidence folder, shown to Flamur with its SHA-256)

```json
{
  "runId": "vay1360-<24 hex>",
  "sourceRunId": "vay1351-<24 hex>",
  "sourceSha": "<40 hex>",
  "imageDigest": "sha256:<64 hex>",
  "sourceHost": "<restore>.c7eiqkoq4as4.eu-west-1.rds.amazonaws.com",
  "sourceUser": "<restricted reader login>",
  "args": { "target:cutover": ["--source-run-id", "vay1351-<24 hex>", "--manifest", "@manifest", "…"] },
  "files": { "manifest": { "version": 1, "…": "…" } }
}
```

- **Arguments:** leave out `--run-id`, `--confirmation` and `--report`. The script adds them, and the CLI refuses duplicates.
  - Every command used needs an `args` entry. For `target:migration-status`, `[]` is enough.
  - `target:cutover:abort` needs `--operator`.
- **`@name`** refers to an entry in `files`.
- **Never put secrets here:** database URLs come only from SSM.
- **To resume after `AWAITING_SMOKE`,** add `--resume` and `--smoke-report @smoke-report`.

## Before go-day

1. Create the four source SecureStrings for the attested go-day restore, all on
   the restore host and the reader login named in the run file.
2. Let next-api's security group reach that restore.
3. In the rehearsal, confirm two things:
   - `ecsTaskExecutionRole` can read those parameters;
   - `vayada-next-api-media-task-role` can read the legacy media
     (`vayada-uploads-prod`, `vayada-creator-marketplace-images`) and write
     `public/media/` and `private/media/` in the platform media bucket.
4. Pin the rehearsed image: its `APPLICATION_RELEASE` must equal `--application-release`.

## Read-only counts (`readonly-counts`)

```bash
EVIDENCE_DIR=<0700 evidence folder> bash scripts/legacy-migration-oneoff.sh readonly-counts-plan <counts.sql> scripts/legacy-predeploy-readonly-check.sql
EVIDENCE_DIR=<0700 evidence folder> bash scripts/legacy-migration-oneoff.sh readonly-counts <counts.sql> scripts/legacy-predeploy-readonly-check.sql READONLY_COUNTS:<plan sha256>
```

A read-only snapshot for go-day planning. It covers two inputs:
- the legacy PMS and Booking blocks in `readonly-counts.sql`;
- the 6c pre-deploy check on the production target, run from the counted copy
  `scripts/legacy-predeploy-readonly-check.sql`.

There is no Stripe part: Flamur read the two subscriptions directly.

The counted copy differs from the 6c owner's reference query in one place: the
per-property column is `count(*)` instead of an aggregate that concatenated two
columns. The check therefore needs no string concatenation, and the count it
reports is the same.

`readonly-counts.sql` stays in the evidence folder rather than the repository,
because it names candidate hotels. Both inputs are still embedded in the
disposable task definitions, which are deleted afterwards, and are recorded by
CloudTrail.
Nothing runs before the plan is reviewed and Flamur's go names the plan SHA-256.

**Do not run during deploys.** pms-api and next-api run migrations when they
start. The script refuses unless both services run exactly one task in one
completed deployment.

| Coordinator check | How it is met |
|---|---|
| Owner-checked pattern | **Image:** the digest of the single running `vayada-pms-backend` task (once the old system is switched off: of its service's task definition), named in the plan, never a tag. **Embedded in each disposable definition:** the code (`python -I -c`), that task's SQL and the RDS CA bundle (`rehearsal/rds-ca-rsa2048-g1.pem`, SHA-256 `f5c5f92a…`, checked by the script and again in the task). **One task per database, each holding only its own secret**, with these pins: |
| | PMS: `/vayada/prod/db-pms-url`, which must be `vayada_pms_user` @ `vayada_pms_db`. |
| | Booking: `/vayada/prod/db-booking-url`, which must be `vayada_booking_user` @ `vayada_booking_db`. |
| | Target: `/vayada/prod/target-database-url`, which must be `vayada_target_prod_user` @ `vayada_target_prod`. |
| | **Every connection:** host `vayada-database.c7eiqkoq4as4.eu-west-1.rds.amazonaws.com` and port 5432 are pinned too. TLS is verified against that CA, including the hostname (verify-full). |
| Read-only, aggregates only | **Transaction:** every statement runs inside `BEGIN TRANSACTION READ ONLY` … `ROLLBACK`, with `standard_conforming_strings` forced on, a 15 s statement timeout and a 1 s lock timeout. **Printed legacy blocks:** each column of the top-level SELECT list is either a reviewed label or exactly one aggregate with nothing after it but a cast: `count(…)` (optionally with one `FILTER (WHERE …)`), `bool_or(…)` (a boolean), `min`/`max` of a reviewed label, of the reviewed numeric settings `free_cancellation_days`, `markup_pct`, `partial_refund_cancel_window_days` and `partial_refund_amount_percent`, of `jsonb_array_length(<x>.partial_refund_tiers)`, or of one refund tier's `(<x>.partial_refund_tiers -> N ->> 'min_days_before_check_in'|'refund_percent')` cast to a number, or `min`/`max(<*_at, *_date, check_in or check_out column>)` cast to `date` or `timestamp`. The reviewed label columns are `label`, `stripe_billing_status`, `billing_active_plan`, `currency`, `hotel_id`, `payment_provider`, `flexible_cancellation_type` and `custom_domain` (a public booking hostname), optionally inside `coalesce(…, '<text>')`. It may also hold the hotel identity labels `<h>.id`, `<h>.name` and `<h>.slug`, where `<h>` is a legacy hotels table (`hotels` in PMS, `booking_hotels` in Booking), or its alias, written directly after `FROM` or `JOIN` in the top-level query (aliases inside subqueries do not count). Those table names may appear only there, as `<table>.<column>`, or as an output column name (`AS hotels`): no other table, subquery or CTE may take either name, neither may be schema-qualified, and neither may take a column alias list (`hotels h(a, name)`). **Printed columns come only from base tables and literal lists:** the top-level `FROM` may not contain derived tables (`FROM (…)`, parenthesised joins, `ROWS FROM`) or `LATERAL`. Every CTE must be a `VALUES` list of literals (strings, numbers, `NULL`/`TRUE`/`FALSE`, simple casts), and `WITH RECURSIVE` is refused. `GROUP BY` may use only positions and those labels. Top-level `UNION`, `INTERSECT` and `EXCEPT` are refused, so every printed row comes from the checked list. At most 50 rows. **Target checks:** each 6c `SELECT` (the file's own `BEGIN`/`ROLLBACK` are dropped) runs as `SELECT count(*) AS rows_found FROM (…)` and must return exactly that one value, so no target row is printed. **Errors:** only a code or the exception type is printed. |
| Least privilege, no new IAM | No task role. The execution role is the existing `ecsTaskExecutionRole`. Logs go to the existing `/ecs/vayada-pms-backend` group. No Terraform. All definitions are deregistered and deleted afterwards. |
| Dry-run / plan mode | `readonly-counts-plan` makes only read-only AWS calls. It prints every statement exactly as it will run, with its database and user, and each task's image, role, secret and log group. It also prints the network, the cluster, the code and SQL SHA-256s and the plan SHA-256, and saves all of it to `readonly-counts-plan.txt`. The plan SHA covers all definitions, the network configuration, the cluster and the code SHA. The run refuses unless the go names it. |
| Only SELECT | One `SELECT`/`WITH` per block or check. **Only allow-listed functions may be called:** printed blocks `count`, `max`, `min`, `bool_or`, `coalesce`; counted target checks `count`, `trunc` and `jsonb_array_elements` (they print only a row count). Every other function is refused, including schema-qualified calls and calls disguised as CTE names. Also refused: write keywords, row locks, `SELECT … INTO`, comments, quoted identifiers, `U&`, `$` (dollar quotes and parameters) and `E'…'` strings. Inside an ordinary string literal, `$` and `"` are plain characters (jsonpath and regex patterns). Because `standard_conforming_strings` is on, the server reads every literal exactly as the checker does. String concatenation (`\|\|`) is refused everywhere, with no exception. Checked locally (`python3 -I`) before any AWS call and again in the task. |

**Why the target login is the migration login:** row-level security on
`hotel_catalog.properties` and `platform.jobs` could hide rows from the ordinary
runtime login and produce a false zero. The read-only transaction and the
refusals above keep that login from writing.

**Results:** `readonly-counts-result.md` (legacy PMS and Booking) and
`predeploy-readonly-check-result.md` (6c), both 0600. Each task's log is kept as
`readonly-counts-<kind>-<UTC time>.log`.

The tasks run one after another. Results are written only when every task exits
0 and ends with its `COUNTS_COMPLETE` line; the first failure stops the run, and
only raw logs are kept. Existing results are never overwritten: once a folder holds `readonly-counts-result.md` or `predeploy-readonly-check-result.md`, both plan and run refuse it, so its plan file stays too. If the run is
interrupted, `watch <task-arn>` saves that task's raw log; start a new run for
the results, with a new go.

**Running only legacy blocks, or only target checks:** pass `none` instead of
the 6c file, or instead of the counts file (not both). The plan and run then
leave out those tasks, and only the other result is written:
`readonly-counts-result.md`, or `predeploy-readonly-check-result.md` (headed
"Target checks"). Any reviewed file of target checks may take the 6c file's
place, for example a pre-release check. Use a separate 0700 evidence folder for
each read, so earlier results stay untouched.

**A non-zero 6c count returns no IDs.** Explaining the hits needs a second,
separately reviewed query that is allowed to return them, with its own go.

## The practice run (`target:cutover:dry-run`) and the go-day window

This script does not run the dry run. The CLI accepts it only as
`preprod`/`preprod`, against a target attested `vayada.target_environment=preprod`.
It belongs on an isolated restore plus a copy of the live target, never on
production.

The production cutover's approval gate (`validateApprovedRunReport`,
`validateApprovalReport` in `productionCutover.ts`, and the README section
"Guarded Rehearsal and Cutover Orchestration") requires the approved dry run to
match the production run on:

- the **same source run ID**, which is a hash of the manifest (snapshot IDs,
  schema revision, **freeze proof**);
- the same per-database source tags;
- the same freeze proof, application release and cohort;
- completion through `smoke_evidence`.

**So the approved dry run can only happen on go-day, after the freeze.**
Earlier dry runs are rehearsals; they cannot approve production. The go-day
order becomes:

1. Freeze and snapshot. Write the freeze proof only after the freeze switches
   are confirmed: the CLI checks the proof, not that writes really stopped.
2. Restore the snapshots plus a copy of the live target, in isolation.
3. `target:cutover:dry-run` on the copy, then smoke on the copy.
4. The approval report.
5. The production `target:cutover`, which also runs the extraction.

That adds roughly 1.5–2.5 hours: the copy restore, a second migration run,
smoke and approval. It moves the window from about 3.5–4.5 hours to about
5–7 hours, so OTA closeouts are needed.

Tests: `node --test scripts/test-legacy-migration-oneoff.mjs` (including the Channex handover modes) and
`PYTHONDONTWRITEBYTECODE=1 python3 -m unittest scripts/test_legacy_readonly_counts.py`.
