// VAY-1362: runs one allow-listed backend-migration CLI inside the pinned next-api image.
// scripts/legacy-migration-oneoff.sh embeds this file as the command of a one-off task
// definition, together with LEGACY_MIGRATION_COMMAND, LEGACY_MIGRATION_ARGS and LEGACY_MIGRATION_FILES.
// target:cutover:dry-run is not here: it needs a preprod target, never production.
// Every database URL is pinned (host, port, database, user). The CLI runs with the
// LEGACY_MIGRATION_TLS_PRELOAD module (scripts/legacy-migration-tls.cjs), which gives every pg
// Client and Pool an explicit TLS object with the pinned RDS CA (VAYADA_DB_RDS_CA_BUNDLE).
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { gunzipSync } from 'node:zlib';

const CLI = '/app/packages/backend-migration/dist/cli';
// VAY-2479: "identity" tasks run an apps/api CLI as the identity login, never the migration owner.
// VAY-2605: "pms" tasks run an apps/api CLI as the next-api runtime login, never the migration owner.
const CLI_DIRS = { target: CLI, source: CLI, identity: '/app/apps/api/dist/cli', pms: '/app/apps/api/dist/cli' };
const CA_SHA256 = 'f5c5f92ae025987c76dc49bdb1ace8556fdf332b4788d719a923bc274779d869';
// SHA-256 of scripts/legacy-migration-tls.cjs; a mismatched checkout is refused.
const TLS_PRELOAD_SHA256 = '4393f823953295d3830917389be8bed9732cc4653ac9e4b8fb9de8f12b92eb29';
const TARGET = { host: 'vayada-database.c7eiqkoq4as4.eu-west-1.rds.amazonaws.com', database: 'vayada_target_prod', user: 'vayada_target_prod_user' };
const IDENTITY = { ...TARGET, user: 'vayada_next_identity_runtime' };
const RUNTIME = { ...TARGET, user: 'vayada_next_api_runtime' };
// The sources are the attested restore of the frozen legacy databases, never production legacy.
const SOURCE_DATABASES = { AUTH: 'vayada_auth_db', BOOKING: 'vayada_booking_db', MARKETPLACE: 'postgres', PMS: 'vayada_pms_db' };
// command -> [task kind, CLI file, subcommand...]; "target" tasks never get source or media access.
const COMMANDS = {
  'target:migration-status': ['target', 'cutover.js', 'status'],
  'target:cutover:abort': ['target', 'cutover.js', 'abort'],
  'target:source:extract': ['source', 'sourceExtract.js'],
  'target:cutover': ['source', 'cutover.js', 'cutover'],
  // VAY-2108: the audited Channex handover executor, one hotel per run (legacy-migration-oneoff.sh channex-handover).
  'target:channex:handover:activate': ['target', 'channexHandover.js', 'activate'],
  'target:channex:handover:attach': ['target', 'channexHandover.js', 'attach'],
  'target:channex:handover:revoke': ['target', 'channexHandover.js', 'revoke'],
  'target:channex:handover:open-sales': ['target', 'channexHandover.js', 'open-sales'],
  'target:channex:handover:close-sales': ['target', 'channexHandover.js', 'close-sales'],
  // VAY-2479: the WorkOS user resync, as the identity login (legacy-migration-oneoff.sh workos-user-resync).
  'identity:workos:user-resync': ['identity', 'workosUserResync.js'],
  // VAY-2605: the Channex message backfill, as the next-api runtime login (legacy-migration-oneoff.sh channex-message-backfill).
  'pms:channex:message-backfill': ['pms', 'channexMessageBackfill.js'],
};

const refuse = (code) => {
  console.error(JSON.stringify({ status: 'REFUSED', code }));
  process.exit(64);
};

const command = process.env.LEGACY_MIGRATION_COMMAND ?? '';
if (!Object.hasOwn(COMMANDS, command)) refuse('command_not_allowed');
const [kind, script, ...subcommand] = COMMANDS[command];
if (process.argv.at(-1) !== kind) refuse('command_not_allowed_for_task');

let args;
try {
  args = JSON.parse(process.env.LEGACY_MIGRATION_ARGS ?? '');
} catch {
  refuse('arguments_invalid');
}
if (!Array.isArray(args) || args.some((arg) => typeof arg !== 'string' || arg.length > 512 || /[\0\n]/.test(arg)))
  refuse('arguments_invalid');

// Reviewed JSON inputs (manifest, reports) arrive as one gzip+base64 object and are referenced as "@name".
let files = {};
try {
  if (process.env.LEGACY_MIGRATION_FILES)
    files = JSON.parse(gunzipSync(Buffer.from(process.env.LEGACY_MIGRATION_FILES, 'base64'), { maxOutputLength: 4 * 1024 * 1024 }));
} catch {
  refuse('files_invalid');
}
if (!files || typeof files !== 'object' || Array.isArray(files) || Object.keys(files).some((name) => !/^[a-z][a-z0-9-]{0,31}$/.test(name)))
  refuse('files_invalid');
if (args.some((arg) => arg.startsWith('@') && !Object.hasOwn(files, arg.slice(1)))) refuse('file_missing');

const ca = process.env.VAYADA_DB_RDS_CA_BUNDLE ?? '';
if (createHash('sha256').update(ca).digest('hex') !== CA_SHA256) refuse('rds_ca_invalid');
const preload = process.env.LEGACY_MIGRATION_TLS_PRELOAD ?? '';
if (createHash('sha256').update(preload).digest('hex') !== TLS_PRELOAD_SHA256) refuse('tls_preload_invalid');
const pins = kind === 'identity' ? { AUTH_DATABASE_URL: IDENTITY } : kind === 'pms' ? { TARGET_DATABASE_URL: RUNTIME } : { TARGET_DATABASE_URL: TARGET };
// An identity or pms task holds its one login only: no other database URL may reach its CLI.
if ((kind === 'identity' || kind === 'pms') && Object.keys(process.env).some((name) => name.endsWith('DATABASE_URL') && !Object.hasOwn(pins, name)))
  refuse('unexpected_database_url');
if (kind === 'source') {
  const host = process.env.LEGACY_MIGRATION_SOURCE_HOST ?? '';
  const user = process.env.LEGACY_MIGRATION_SOURCE_USER ?? '';
  if (!/^[a-z][a-z0-9-]{0,62}\.c7eiqkoq4as4\.eu-west-1\.rds\.amazonaws\.com$/.test(host) || host === TARGET.host || !/^[a-z][a-z0-9_]{2,62}$/.test(user))
    refuse('source_pin_invalid');
  for (const [name, database] of Object.entries(SOURCE_DATABASES)) pins[`${name}_SOURCE_DATABASE_URL`] = { host, database, user };
}
const urls = {};
for (const [variable, pin] of Object.entries(pins)) {
  let url;
  try {
    url = new URL(process.env[variable] ?? '');
  } catch {
    refuse('database_url_not_pinned');
  }
  if (!['postgres:', 'postgresql:'].includes(url.protocol) || url.hostname !== pin.host || (url.port || '5432') !== '5432' ||
      url.pathname !== `/${pin.database}` || decodeURIComponent(url.username) !== pin.user || !url.password || url.hash)
    refuse('database_url_not_pinned');
  urls[variable] = url;
}

const directory = mkdtempSync(join(tmpdir(), 'legacy-migration-'));
const caFile = join(directory, 'rds-ca.pem');
const preloadFile = join(directory, 'legacy-migration-tls.cjs');
writeFileSync(caFile, ca, { mode: 0o600 });
writeFileSync(preloadFile, preload, { mode: 0o600 });
const env = { ...process.env };
delete env.LEGACY_MIGRATION_TLS_PRELOAD;
for (const [variable, url] of Object.entries(urls)) {
  // The preload replaces these with its explicit TLS object; they only guard a client it did not patch.
  url.search = '';
  url.searchParams.set('sslmode', 'verify-full');
  url.searchParams.set('sslrootcert', caFile);
  env[variable] = url.toString();
}
env.LEGACY_MIGRATION_TLS = JSON.stringify({ ca: caFile, cliDir: CLI_DIRS[kind], hosts: [...new Set(Object.values(urls).map((url) => url.hostname))] });
const paths = {};
for (const [name, value] of Object.entries(files)) {
  paths[name] = join(directory, `${name}.json`);
  writeFileSync(paths[name], JSON.stringify(value), { mode: 0o600 });
}
const argv = args.map((arg) => (arg.startsWith('@') ? paths[arg.slice(1)] : arg));

// Flag names only: values such as the operator stay out of the logs.
console.log(JSON.stringify({ status: 'START', command, flags: args.filter((arg) => arg.startsWith('--')) }));
const result = spawnSync(process.execPath, ['--require', preloadFile, join(CLI_DIRS[kind], script), ...subcommand, ...argv], { stdio: 'inherit', env });
// Keep the CLI exit code: 0 done, 4 awaiting smoke, 1 failed (including PARITY_NOT_GO).
process.exit(result.status ?? 1);
