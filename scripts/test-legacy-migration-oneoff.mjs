import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { gunzipSync, gzipSync } from 'node:zlib';

const dispatcherPath = new URL('./legacy-migration-oneoff.mjs', import.meta.url).pathname;
const dispatcher = readFileSync(dispatcherPath, 'utf8');
const script = readFileSync(new URL('./legacy-migration-oneoff.sh', import.meta.url), 'utf8');
const RUN = 'vay1360-0123456789abcdef01234567';
const SOURCE_RUN = 'vay1351-0123456789abcdef01234567';
const [SOURCE_SHA, DIGEST] = readFileSync(new URL('./next-api-split-compatible-images.txt', import.meta.url), 'utf8').trim().split('\n').at(-1).split(' ');
const commandKinds = Object.fromEntries([...dispatcher.matchAll(/'(target:[a-z:-]+)': \['(target|source)'/g)].map((m) => [m[1], m[2]]));
const dispatch = (kind, env, preload = []) => spawnSync(process.execPath, [...preload, dispatcherPath, kind], { encoding: 'utf8', env: { PATH: process.env.PATH, ...env } });
const blob = (files) => gzipSync(JSON.stringify(files)).toString('base64');
const CA = readFileSync(new URL('../rehearsal/rds-ca-rsa2048-g1.pem', import.meta.url), 'utf8');
const PROD_HOST = 'vayada-database.c7eiqkoq4as4.eu-west-1.rds.amazonaws.com';
const RESTORE_HOST = 'vay1362-legacy-restore.c7eiqkoq4as4.eu-west-1.rds.amazonaws.com';
const TLS_PRELOAD = readFileSync(new URL('./legacy-migration-tls.cjs', import.meta.url), 'utf8');
const DB_ENV = {
  VAYADA_DB_RDS_CA_BUNDLE: CA, LEGACY_MIGRATION_TLS_PRELOAD: TLS_PRELOAD,
  TARGET_DATABASE_URL: `postgresql://vayada_target_prod_user:pw@${PROD_HOST}:5432/vayada_target_prod?sslmode=require`,
  LEGACY_MIGRATION_SOURCE_HOST: RESTORE_HOST, LEGACY_MIGRATION_SOURCE_USER: 'vay1362_source_reader',
  ...Object.fromEntries([['AUTH', 'vayada_auth_db'], ['BOOKING', 'vayada_booking_db'], ['MARKETPLACE', 'postgres'], ['PMS', 'vayada_pms_db']]
    .map(([name, db]) => [`${name}_SOURCE_DATABASE_URL`, `postgresql://vay1362_source_reader:p%40ss@${RESTORE_HOST}/${db}`])),
};

test('dispatcher and script share the production allow-list', () => {
  assert.deepEqual(commandKinds, {
    'target:migration-status': 'target', 'target:cutover:abort': 'target', 'target:source:extract': 'source', 'target:cutover': 'source',
    // VAY-2108: reachable only through channex-handover-plan / channex-handover, never with a run file.
    'target:channex:handover:activate': 'target', 'target:channex:handover:attach': 'target', 'target:channex:handover:revoke': 'target',
    'target:channex:handover:open-sales': 'target', 'target:channex:handover:close-sales': 'target',
  });
  assert.ok(script.includes('target:migration-status|target:cutover:abort) kind="target"'));
  assert.ok(script.includes('target:source:extract|target:cutover) kind="source"'));
  assert.doesNotMatch(script, /dry-run/);
});

test('the dispatcher refuses anything outside the allow-list or with malformed inputs', () => {
  for (const [kind, env, code] of [
    ['target', { LEGACY_MIGRATION_COMMAND: 'target:parity', LEGACY_MIGRATION_ARGS: '[]' }, 'command_not_allowed'],
    ['target', { LEGACY_MIGRATION_COMMAND: '__proto__', LEGACY_MIGRATION_ARGS: '[]' }, 'command_not_allowed'],
    ['source', { LEGACY_MIGRATION_COMMAND: 'target:cutover:dry-run', LEGACY_MIGRATION_ARGS: '[]' }, 'command_not_allowed'],
    ['target', { LEGACY_MIGRATION_COMMAND: 'target:cutover', LEGACY_MIGRATION_ARGS: '[]' }, 'command_not_allowed_for_task'],
    ['target', { LEGACY_MIGRATION_COMMAND: 'target:cutover:abort', LEGACY_MIGRATION_ARGS: '["a\\nb"]' }, 'arguments_invalid'],
    ['source', { LEGACY_MIGRATION_COMMAND: 'target:cutover', LEGACY_MIGRATION_ARGS: '[]', LEGACY_MIGRATION_FILES: blob({ '../x': {} }) }, 'files_invalid'],
    ['source', { LEGACY_MIGRATION_COMMAND: 'target:cutover', LEGACY_MIGRATION_ARGS: '[]', LEGACY_MIGRATION_FILES: 'e30=' }, 'files_invalid'],
    ['source', { LEGACY_MIGRATION_COMMAND: 'target:cutover', LEGACY_MIGRATION_ARGS: '["@manifest"]' }, 'file_missing'],
    ['target', { LEGACY_MIGRATION_COMMAND: 'target:cutover:abort', LEGACY_MIGRATION_ARGS: '[]', ...DB_ENV, VAYADA_DB_RDS_CA_BUNDLE: `${CA}\n` }, 'rds_ca_invalid'],
    ['target', { LEGACY_MIGRATION_COMMAND: 'target:cutover:abort', LEGACY_MIGRATION_ARGS: '[]', ...DB_ENV, TARGET_DATABASE_URL: 'postgresql://vayada_target_prod_user:pw@other.example.com:5432/vayada_target_prod' }, 'database_url_not_pinned'],
    ['target', { LEGACY_MIGRATION_COMMAND: 'target:cutover:abort', LEGACY_MIGRATION_ARGS: '[]', ...DB_ENV, TARGET_DATABASE_URL: `postgresql://vayada_admin:pw@${PROD_HOST}:5432/vayada_target_prod` }, 'database_url_not_pinned'],
    ['source', { LEGACY_MIGRATION_COMMAND: 'target:cutover', LEGACY_MIGRATION_ARGS: '[]', ...DB_ENV, LEGACY_MIGRATION_SOURCE_HOST: PROD_HOST }, 'source_pin_invalid'],
    ['target', { LEGACY_MIGRATION_COMMAND: 'target:cutover:abort', LEGACY_MIGRATION_ARGS: '[]', ...DB_ENV, LEGACY_MIGRATION_TLS_PRELOAD: '' }, 'tls_preload_invalid'],
    ['target', { LEGACY_MIGRATION_COMMAND: 'target:cutover:abort', LEGACY_MIGRATION_ARGS: '[]', ...DB_ENV, LEGACY_MIGRATION_TLS_PRELOAD: `${TLS_PRELOAD}\n` }, 'tls_preload_invalid'],
    ['source', { LEGACY_MIGRATION_COMMAND: 'target:cutover', LEGACY_MIGRATION_ARGS: '[]', ...DB_ENV, PMS_SOURCE_DATABASE_URL: `postgresql://vay1362_source_reader:pw@${RESTORE_HOST}:5432/vayada_booking_db` }, 'database_url_not_pinned'],
  ]) {
    const result = dispatch(kind, env);
    assert.equal(result.status, 64, JSON.stringify(env));
    assert.deepEqual(JSON.parse(result.stderr), { status: 'REFUSED', code });
  }
});

test('the dispatcher runs the mapped dist CLI with the reviewed files and keeps its exit code', () => {
  const dir = mkdtempSync(join(tmpdir(), 'legacy-oneoff-dispatch-'));
  try {
    // Stub spawnSync in the child only: print what would run and the files it would read.
    writeFileSync(join(dir, 'stub.cjs'), `const cp = require('node:child_process'); const fs = require('node:fs');
cp.spawnSync = (file, argv, options) => { console.log(JSON.stringify({ argv, env: Object.fromEntries(Object.entries(options.env).filter(([k]) => k.endsWith('DATABASE_URL') || k.startsWith('LEGACY_MIGRATION_TLS'))), files: argv.filter((a) => a.endsWith('.json') && fs.existsSync(a)).map((a) => JSON.parse(fs.readFileSync(a, 'utf8'))) })); return { status: 7 }; };
require('node:module').syncBuiltinESMExports();`);
    const result = dispatch('source', {
      ...DB_ENV,
      LEGACY_MIGRATION_COMMAND: 'target:cutover',
      LEGACY_MIGRATION_ARGS: JSON.stringify(['--manifest', '@manifest', '--operator', 'operator-name']),
      LEGACY_MIGRATION_FILES: blob({ manifest: { version: 1 } }),
    }, ['--require', join(dir, 'stub.cjs')]);
    assert.equal(result.status, 7, result.stderr);
    const [start, run] = result.stdout.trim().split('\n').map((line) => JSON.parse(line));
    assert.deepEqual(start, { status: 'START', command: 'target:cutover', flags: ['--manifest', '--operator'] });
    assert.doesNotMatch(JSON.stringify(start), /operator-name/);
    const [requireFlag, preloadFile, ...cliArgv] = run.argv;
    assert.equal(requireFlag, '--require');
    assert.equal(readFileSync(preloadFile, 'utf8'), TLS_PRELOAD);
    assert.deepEqual(cliArgv.filter((a) => !a.endsWith('.json')), ['/app/packages/backend-migration/dist/cli/cutover.js', 'cutover', '--manifest', '--operator', 'operator-name']);
    assert.deepEqual(run.files, [{ version: 1 }]);
    const tls = JSON.parse(run.env.LEGACY_MIGRATION_TLS);
    assert.deepEqual(tls, { ca: join(preloadFile, '..', 'rds-ca.pem'), cliDir: '/app/packages/backend-migration/dist/cli', hosts: [PROD_HOST, RESTORE_HOST] });
    assert.equal(readFileSync(tls.ca, 'utf8'), CA);
    // The preload replaces these with its explicit TLS object; verify-full only guards an unpatched client.
    const verifyFull = `?sslmode=verify-full&sslrootcert=${encodeURIComponent(tls.ca)}`;
    assert.equal(run.env.TARGET_DATABASE_URL, `postgresql://vayada_target_prod_user:pw@${PROD_HOST}:5432/vayada_target_prod${verifyFull}`);
    assert.equal(run.env.PMS_SOURCE_DATABASE_URL, `postgresql://vay1362_source_reader:p%40ss@${RESTORE_HOST}/vayada_pms_db${verifyFull}`);
    assert.equal(run.env.LEGACY_MIGRATION_TLS_PRELOAD, undefined);
    assert.equal(Object.keys(run.env).length, 6);
    rmSync(join(preloadFile, '..'), { recursive: true, force: true });
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('the script checks every input before AWS and runs exactly one pinned one-off task', () => {
  const root = mkdtempSync(join(tmpdir(), 'legacy-oneoff-script-'));
  try {
    mkdirSync(join(root, 'scripts'));
    mkdirSync(join(root, 'rehearsal'));
    for (const name of ['legacy-migration-oneoff.sh', 'legacy-migration-oneoff.mjs', 'legacy-migration-tls.cjs', 'next-api-split-compatible-images.txt'])
      copyFileSync(new URL(`./${name}`, import.meta.url), join(root, 'scripts', name));
    copyFileSync(new URL('../rehearsal/rds-ca-rsa2048-g1.pem', import.meta.url), join(root, 'rehearsal/rds-ca-rsa2048-g1.pem'));
    const evidence = join(root, 'evidence');
    mkdirSync(evidence, { mode: 0o700 });
    const manifest = { version: 1, environment: 'preprod' };
    const runFile = join(root, 'run.json');
    const writeRun = (overrides = {}) => {
      writeFileSync(runFile, JSON.stringify({
        runId: RUN, sourceRunId: SOURCE_RUN, sourceSha: SOURCE_SHA, imageDigest: DIGEST, files: { manifest },
        sourceHost: RESTORE_HOST, sourceUser: 'vay1362_source_reader',
        args: { 'target:cutover': ['--source-run-id', SOURCE_RUN, '--manifest', '@manifest'], 'target:cutover:abort': ['--operator', 'op'] },
        ...overrides,
      }));
      return createHash('sha256').update(readFileSync(runFile)).digest('hex');
    };
    const state = (name, value) => writeFileSync(join(root, name), value);
    state('account', '269416271598');
    state('running', '0');
    state('describe-fails', '0');
    state('run-task', '{"tasks":[{"taskArn":"arn:aws:ecs:eu-west-1:269416271598:task/vayada-target-database-runtime-preflight/0123456789abcdef0123456789abcdef"}],"failures":[]}');
    mkdirSync(join(root, 'bin'));
    writeFileSync(join(root, 'bin/aws'), `#!/usr/bin/env bash
[[ "$1 $2 $3 $4" == "--profile vayada --region eu-west-1" ]] || { echo "unexpected aws options: $*" >&2; exit 9; }
[[ -z "\${AWS_ENDPOINT_URL:-}\${AWS_ENDPOINT_URL_ECS:-}\${AWS_CA_BUNDLE:-}\${AWS_CONFIG_FILE:-}\${AWS_SHARED_CREDENTIALS_FILE:-}" ]] || { echo "AWS overrides leaked" >&2; exit 9; }
shift 4
echo "$1 $2" >> "${root}/aws.log"
args=("$@"); for ((i = 0; i < \${#args[@]}; i++)); do
  [[ "\${args[i]}" == --cli-input-json ]] && printf '%s' "\${args[i+1]}" > "${root}/definition.json"
done
case "$1 $2" in
  "sts get-caller-identity") cat "${root}/account" ;;
  "ecs list-tasks") cat "${root}/running" ;;
  "ecs describe-services") echo '{"taskDefinition":"arn:aws:ecs:eu-west-1:269416271598:task-definition/vayada-next-api:9","networkConfiguration":{"awsvpcConfiguration":{"subnets":["subnet-1"]}}}' ;;
  "ecs describe-task-definition") echo '{"containerDefinitions":[{"name":"vayada-next-api","environment":[{"name":"PLATFORM_MEDIA_BUCKET","value":"vayada-media-production"},{"name":"PLATFORM_MEDIA_CDN_BASE_URL","value":"https://images.vayada.com"},{"name":"PORT","value":"8003"}]}]}' ;;
  "ecs register-task-definition") echo arn:aws:ecs:eu-west-1:269416271598:task-definition/oneoff:1 ;;
  "ecs run-task") cat "${root}/run-task" ;;
  "ecs describe-tasks")
    if [[ "$(cat "${root}/describe-fails")" != 0 ]]; then echo 0 > "${root}/describe-fails"; exit 255; fi
    [[ "$*" == *lastStatus* ]] && echo STOPPED || echo '{"containers":[{"exitCode":4}]}' ;;
  "logs get-log-events") [[ "$*" == *next-token* ]] && echo '{"events":[],"nextForwardToken":"f/1"}' || echo '{"events":[{"message":"report"}],"nextForwardToken":"f/1"}' ;;
esac
`);
    chmodSync(join(root, 'bin/aws'), 0o755);
    const script = join(root, 'scripts/legacy-migration-oneoff.sh');
    const run = (args, env = { EVIDENCE_DIR: evidence }) => {
      rmSync(join(root, 'aws.log'), { force: true });
      rmSync(join(root, 'definition.json'), { force: true });
      return spawnSync('bash', [script, ...args], { encoding: 'utf8', env: { PATH: `${join(root, 'bin')}:${process.env.PATH}`, AWS_PROFILE: 'other',
        AWS_ENDPOINT_URL: 'http://127.0.0.1:1', AWS_ENDPOINT_URL_ECS: 'http://127.0.0.1:1', AWS_CA_BUNDLE: '/tmp/x.pem', AWS_CONFIG_FILE: '/tmp/x', AWS_SHARED_CREDENTIALS_FILE: '/tmp/y', ...env } });
    };
    const awsCalls = () => (existsSync(join(root, 'aws.log')) ? readFileSync(join(root, 'aws.log'), 'utf8') : '');
    const definition = () => JSON.parse(readFileSync(join(root, 'definition.json'), 'utf8'));
    const env = (def) => Object.fromEntries(def.containerDefinitions[0].environment.map((e) => [e.name, e.value]));
    const sha = writeRun();
    const cutover = ['target:cutover', runFile, sha, `PRODUCTION_CUTOVER:${RUN}:${SOURCE_RUN}`];

    const open = join(root, 'open');
    mkdirSync(open, { mode: 0o755 });
    for (const [args, envOverride, message] of [
      [cutover, {}, /EVIDENCE_DIR/],
      [cutover, { EVIDENCE_DIR: open }, /0700/],
      [['target:cutover:dry-run', ...cutover.slice(1)], undefined, /allow-list/],
      [[cutover[0], runFile, '0'.repeat(64), cutover[3]], undefined, /SHA-256 differs/],
      [[...cutover.slice(0, 3), `PRODUCTION_CUTOVER:${RUN}:vay1351-wrong`], undefined, /Confirmation must be exactly PRODUCTION_CUTOVER:/],
    ]) {
      const result = run(args, envOverride);
      assert.equal(result.status, 2, result.stderr);
      assert.match(result.stderr, message);
      assert.equal(awsCalls(), '');
    }
    const badImage = writeRun({ imageDigest: `sha256:${'0'.repeat(64)}` });
    assert.match(run([cutover[0], runFile, badImage, cutover[3]]).stderr, /reviewed pair/);
    for (const overrides of [{ sourceHost: PROD_HOST }, { sourceHost: undefined }, { sourceUser: 'Bad-User' }]) {
      const sha = writeRun(overrides);
      assert.match(run([cutover[0], runFile, sha, cutover[3]]).stderr, /sourceHost/);
    }
    assert.equal(awsCalls(), '');
    writeRun();

    state('account', '111111111111');
    assert.equal(run(cutover).status, 1);
    assert.doesNotMatch(awsCalls(), /register/);
    state('account', '269416271598');
    state('running', '1');
    assert.match(run(cutover).stderr, /still running/);
    assert.doesNotMatch(awsCalls(), /register/);
    state('running', '0');
    state('run-task', '{"tasks":[],"failures":[{"reason":"RESOURCE:MEMORY"}]}');
    const failed = run(cutover);
    assert.equal(failed.status, 1);
    assert.match(failed.stderr, /RESOURCE:MEMORY/);
    assert.match(awsCalls(), /ecs deregister-task-definition\necs delete-task-definitions\n$/);
    state('run-task', '{"tasks":[{"taskArn":"arn:aws:ecs:eu-west-1:269416271598:task/vayada-target-database-runtime-preflight/0123456789abcdef0123456789abcdef"}],"failures":[]}');

    state('describe-fails', '1');
    const launched = run(cutover);
    assert.equal(launched.status, 4, launched.stderr);
    assert.match(launched.stderr, /AWS did not answer; retrying/);
    assert.match(awsCalls(), /ecs register-task-definition\necs run-task\n[\s\S]*ecs deregister-task-definition\necs delete-task-definitions\n$/);
    const source = definition();
    assert.equal(source.family, 'vayada-legacy-migration-oneoff-source');
    assert.equal(source.executionRoleArn, 'arn:aws:iam::269416271598:role/ecsTaskExecutionRole');
    assert.equal(source.taskRoleArn, 'arn:aws:iam::269416271598:role/vayada-next-api-media-task-role');
    const [container] = source.containerDefinitions;
    assert.equal(container.image, `269416271598.dkr.ecr.eu-west-1.amazonaws.com/vayada-next-api@${DIGEST}`);
    assert.deepEqual([...container.entryPoint, ...container.command], ['node', '--input-type=module', '--eval', dispatcher, 'source']);
    assert.deepEqual(container.secrets.map((s) => `${s.name}=${s.valueFrom.split(':parameter')[1]}`), [
      'TARGET_DATABASE_URL=/vayada/prod/target-database-url',
      'AUTH_SOURCE_DATABASE_URL=/vayada/prod/legacy-migration-source-auth-url',
      'BOOKING_SOURCE_DATABASE_URL=/vayada/prod/legacy-migration-source-booking-url',
      'MARKETPLACE_SOURCE_DATABASE_URL=/vayada/prod/legacy-migration-source-marketplace-url',
      'PMS_SOURCE_DATABASE_URL=/vayada/prod/legacy-migration-source-pms-url',
    ]);
    const sourceEnv = env(source);
    assert.deepEqual(JSON.parse(sourceEnv.LEGACY_MIGRATION_ARGS), ['--source-run-id', SOURCE_RUN, '--manifest', '@manifest', '--run-id', RUN,
      '--confirmation', `PRODUCTION_CUTOVER:${RUN}:${SOURCE_RUN}`, '--report', 'json']);
    assert.deepEqual(JSON.parse(gunzipSync(Buffer.from(sourceEnv.LEGACY_MIGRATION_FILES, 'base64'))), { manifest });
    assert.equal(sourceEnv.PLATFORM_MEDIA_BUCKET, 'vayada-media-production');
    assert.equal(sourceEnv.LEGACY_MEDIA_BUCKET_ALLOWLIST, 'vayada-uploads-prod,vayada-creator-marketplace-images');
    assert.equal(sourceEnv.PORT, undefined);
    assert.equal(sourceEnv.VAYADA_DB_RDS_CA_BUNDLE, CA);
    assert.equal(sourceEnv.LEGACY_MIGRATION_SOURCE_HOST, RESTORE_HOST);
    assert.equal(sourceEnv.LEGACY_MIGRATION_SOURCE_USER, 'vay1362_source_reader');
    const record = JSON.parse(readFileSync(join(evidence, 'task-0123456789abcdef0123456789abcdef.json'), 'utf8'));
    assert.deepEqual(Object.keys(record).sort(), ['logFile', 'logGroup', 'logStream', 'taskArn']);
    assert.equal(record.logStream, 'legacy-migration-oneoff/vayada-legacy-migration-oneoff/0123456789abcdef0123456789abcdef');
    assert.match(record.logFile, /\/oneoff-target-cutover-vay1360-0123456789abcdef01234567-\d{8}T\d{6}Z\.log$/);
    assert.equal(readFileSync(record.logFile, 'utf8'), 'report\n');
    assert.equal(statSync(record.logFile).mode & 0o777, 0o600);

    rmSync(record.logFile);
    const watched = run(['watch', record.taskArn]);
    assert.equal(watched.status, 4, watched.stderr);
    assert.doesNotMatch(awsCalls(), /register|run-task|deregister/);
    assert.equal(readFileSync(record.logFile, 'utf8'), 'report\n');

    assert.equal(run(['target:cutover:abort', runFile, writeRun(), `ABORT_CUTOVER:${RUN}`]).status, 4);
    const target = definition();
    assert.equal(target.family, 'vayada-legacy-migration-oneoff-target');
    assert.equal(target.taskRoleArn, undefined);
    assert.deepEqual(target.containerDefinitions[0].secrets.map((s) => s.name), ['TARGET_DATABASE_URL']);
    assert.deepEqual(Object.keys(env(target)).sort(), ['AWS_REGION', 'LEGACY_MIGRATION_ARGS', 'LEGACY_MIGRATION_COMMAND', 'LEGACY_MIGRATION_FILES', 'LEGACY_MIGRATION_TLS_PRELOAD', 'VAYADA_DB_RDS_CA_BUNDLE']);
    assert.equal(env(target).LEGACY_MIGRATION_TLS_PRELOAD, TLS_PRELOAD);
    assert.deepEqual(JSON.parse(env(target).LEGACY_MIGRATION_ARGS), ['--operator', 'op', '--run-id', RUN, '--confirmation', `ABORT_CUTOVER:${RUN}`, '--report', 'json']);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('the TLS preload gives every pg Client and Pool the explicit pinned TLS object', () => {
  assert.equal(dispatcher.match(/const TLS_PRELOAD_SHA256 = '([0-9a-f]{64})'/)?.[1], createHash('sha256').update(TLS_PRELOAD).digest('hex'));
  const dir = mkdtempSync(join(tmpdir(), 'legacy-oneoff-tls-'));
  try {
    // A minimal pg stand-in: it only records the config the preload hands to Client and Pool, through
    // default and named ESM imports. Real pg 8.21 (ESM entry, bound Pool, URL merging) is covered by the
    // offline proof in the evidence folder.
    mkdirSync(join(dir, 'node_modules/pg'), { recursive: true });
    mkdirSync(join(dir, 'cli'));
    writeFileSync(join(dir, 'node_modules/pg/index.js'), `class Client { constructor(config) { this.config = config; } }
class Pool { constructor(options) { this.options = options; } }
module.exports = { Client, Pool };`);
    writeFileSync(join(dir, 'cli/consumer.mjs'), `import pg from 'pg';
import { Client, Pool } from 'pg';
const url = process.env.TEST_URL;
const seen = [new pg.Client({ connectionString: url }).config, new Client({ connectionString: url }).config,
  new pg.Pool({ connectionString: url, max: 2 }).options, new Pool({ connectionString: url }).options];
const refused = ['postgresql://u:p@other.example.com:5432/db', url.replace('5432', '5433'), url + '&host=127.0.0.1'].map((bad) => {
  try { new pg.Client({ connectionString: bad }); return 'accepted'; } catch (error) { return error.message; }
});
console.log(JSON.stringify({ seen, refused }));`);
    writeFileSync(join(dir, 'ca.pem'), CA);
    const run = (tls) => spawnSync(process.execPath, ['--require', new URL('./legacy-migration-tls.cjs', import.meta.url).pathname, join(dir, 'cli/consumer.mjs')], {
      encoding: 'utf8',
      env: { PATH: process.env.PATH, TEST_URL: `postgresql://u:p%40ss@${PROD_HOST}:5432/vayada_target_prod?sslmode=require&uselibpqcompat=true&application_name=cutover`, ...tls },
    });
    const result = run({ LEGACY_MIGRATION_TLS: JSON.stringify({ ca: join(dir, 'ca.pem'), cliDir: join(dir, 'cli'), hosts: [PROD_HOST] }) });
    assert.equal(result.status, 0, result.stderr);
    const { seen, refused } = JSON.parse(result.stdout);
    for (const config of seen) {
      assert.equal(config.connectionString, `postgresql://u:p%40ss@${PROD_HOST}:5432/vayada_target_prod?application_name=cutover`);
      assert.deepEqual(config.ssl, { ca: CA, rejectUnauthorized: true, servername: PROD_HOST });
    }
    assert.equal(seen[2].max, 2);
    assert.deepEqual(refused, ['database_host_not_pinned', 'database_host_not_pinned', 'database_url_not_pinned']);
    assert.notEqual(run({}).status, 0);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('readonly-counts plans first, then runs one single-secret task per database on the pinned image', () => {
  const root = mkdtempSync(join(tmpdir(), 'legacy-oneoff-counts-'));
  try {
    mkdirSync(join(root, 'scripts'));
    mkdirSync(join(root, 'rehearsal'));
    for (const name of ['legacy-migration-oneoff.sh', 'legacy-readonly-counts.py'])
      copyFileSync(new URL(`./${name}`, import.meta.url), join(root, 'scripts', name));
    copyFileSync(new URL('../rehearsal/rds-ca-rsa2048-g1.pem', import.meta.url), join(root, 'rehearsal/rds-ca-rsa2048-g1.pem'));
    const evidence = join(root, 'evidence');
    mkdirSync(evidence, { mode: 0o700 });
    const counts = join(root, 'counts.sql');
    const target = join(root, 'target.sql');
    writeFileSync(counts, '-- (1) LEGACY PMS database: x\nSELECT count(*) AS n FROM bookings;\n-- (2) LEGACY BOOKING database: y\nSELECT count(*) AS n FROM booking_hotels;\n');
    writeFileSync(target, '-- check\nBEGIN READ ONLY;\nSELECT job.id FROM platform.jobs job;\nROLLBACK;\n');
    const digest = `sha256:${'a'.repeat(64)}`;
    mkdirSync(join(root, 'bin'));
    writeFileSync(join(root, 'bin/aws'), `#!/usr/bin/env bash
shift 4
echo "$1 $2" >> "${root}/aws.log"
args=("$@"); for ((i = 0; i < \${#args[@]}; i++)); do
  [[ "\${args[i]}" == --cli-input-json ]] && printf '%s\\n' "\${args[i+1]}" >> "${root}/definitions.jsonl"
  [[ "\${args[i]}" == --services ]] && service="\${args[i+1]}"
  [[ "\${args[i]}" == --log-stream-name ]] && stream="\${args[i+1]}"
done
case "$1 $2" in
  "sts get-caller-identity") echo 269416271598 ;;
  "ecs list-tasks") [[ "$*" == *--service-name* ]] && echo '{"taskArns":["arn:aws:ecs:eu-west-1:269416271598:task/vayada-backend-cluster/1111"]}' || echo 0 ;;
  "ecs describe-services")
    if [[ "$*" == *networkConfiguration* ]]; then echo '{"awsvpcConfiguration":{"subnets":["subnet-2"]}}'
    else cat "${root}/\${service}.json"; fi ;;
  "ecs describe-task-definition") echo "269416271598.dkr.ecr.eu-west-1.amazonaws.com/vayada-pms-backend@${digest}" ;;
  "ecs describe-tasks")
    if [[ "$*" == *imageDigest* ]]; then echo ${digest}
    elif [[ "$*" == *lastStatus* ]]; then echo STOPPED
    else echo '{"containers":[{"exitCode":0}]}'; fi ;;
  "ecs register-task-definition") echo "arn:aws:ecs:eu-west-1:269416271598:task-definition/counts:$(wc -l < "${root}/definitions.jsonl" | tr -d ' ')" ;;
  "ecs run-task") echo '{"tasks":[{"taskArn":"arn:aws:ecs:eu-west-1:269416271598:task/vayada-target-database-runtime-preflight/0123456789abcdef0123456789abcdef"}]}' ;;
  "logs get-log-events")
    kind="$(tail -n 1 "${root}/definitions.jsonl" | jq -r '.containerDefinitions[0].environment[] | select(.name == "COUNTS_KIND") | .value')"
    if [[ "$*" == *next-token* ]]; then echo '{"events":[],"nextForwardToken":"f/1"}'
    else jq -cn --arg kind "$kind" --arg complete "$(cat "${root}/complete")" '{events: ([{message: "## \\($kind) section"}] + (if $complete == "yes" then [{message: "COUNTS_COMPLETE kind=\\($kind) statements=1"}] else [] end)), nextForwardToken: "f/1"}'; fi ;;
esac
`);
    chmodSync(join(root, 'bin/aws'), 0o755);
    writeFileSync(join(root, 'complete'), 'yes');
    const settled = (service, running) => writeFileSync(join(root, `${service}.json`),
      JSON.stringify({ desiredCount: 1, runningCount: running, deployments: [{ rolloutState: 'COMPLETED' }] }));
    settled('vayada-next-api-service', 1);
    settled('vayada-pms-backend-service', 2);
    const run = (...args) => {
      rmSync(join(root, 'aws.log'), { force: true });
      rmSync(join(root, 'definitions.jsonl'), { force: true });
      writeFileSync(join(root, 'definitions.jsonl'), '');
      return spawnSync('bash', [join(root, 'scripts/legacy-migration-oneoff.sh'), ...args],
        { encoding: 'utf8', env: { PATH: `${join(root, 'bin')}:${process.env.PATH}`, EVIDENCE_DIR: evidence } });
    };
    const awsCalls = () => (existsSync(join(root, 'aws.log')) ? readFileSync(join(root, 'aws.log'), 'utf8') : '');

    writeFileSync(join(root, 'bad.sql'), '-- (1) LEGACY PMS database: x\nSELECT count(*), ts_stat(\'x\') FROM bookings;\n');
    assert.equal(run('readonly-counts-plan', join(root, 'bad.sql'), target).status, 2);
    assert.equal(awsCalls(), '');

    const unsettled = run('readonly-counts-plan', counts, target);
    assert.equal(unsettled.status, 1);
    assert.match(unsettled.stderr, /vayada-pms-backend-service must run exactly one task/);
    settled('vayada-pms-backend-service', 1);
    settled('vayada-next-api-service', 2);
    assert.match(run('readonly-counts-plan', counts, target).stderr, /vayada-next-api-service must run exactly one task.*do not run during deploys/);
    settled('vayada-next-api-service', 1);

    const planned = run('readonly-counts-plan', counts, target);
    assert.equal(planned.status, 0, planned.stderr);
    assert.doesNotMatch(awsCalls(), /register|run-task/);
    const planSha = planned.stdout.match(/^Plan sha256: ([0-9a-f]{64})$/m)[1];
    assert.match(planned.stdout, /Check 1 on vayada_target_prod as vayada_target_prod_user \(TARGET_DATABASE_URL\)/);
    assert.match(planned.stdout, /SELECT count\(\*\) AS rows_found FROM \(\nSELECT job\.id FROM platform\.jobs job\n\) AS check_rows/);
    assert.match(planned.stdout, /^Network: \{"awsvpcConfiguration":\{"subnets":\["subnet-2"\]\}\}$/m);
    for (const [family, secret, parameter] of [['pms', 'DATABASE_URL', 'db-pms-url'], ['booking', 'BOOKING_ENGINE_DATABASE_URL', 'db-booking-url'], ['target', 'TARGET_DATABASE_URL', 'target-database-url']])
      assert.match(planned.stdout, new RegExp(`^Task vayada-legacy-readonly-counts-${family}: image 269416271598\\.dkr\\.ecr\\.eu-west-1\\.amazonaws\\.com/vayada-pms-backend@${digest}, execution role arn:aws:iam::269416271598:role/ecsTaskExecutionRole, no task role, secret ${secret} <- /vayada/prod/${parameter},`, 'm'));
    assert.equal(readFileSync(join(evidence, 'readonly-counts-plan.txt'), 'utf8'), planned.stdout);

    // VAY-1363: with the old system switched off, the same image comes from the service's task definition.
    const definitionArn = 'arn:aws:ecs:eu-west-1:269416271598:task-definition/vayada-pms-backend:214';
    writeFileSync(join(root, 'vayada-pms-backend-service.json'), JSON.stringify({ desiredCount: 0, runningCount: 0, taskDefinition: definitionArn }));
    const switchedOff = run('readonly-counts-plan', counts, target);
    assert.equal(switchedOff.status, 0, switchedOff.stderr);
    assert.match(switchedOff.stdout, new RegExp(`^Image from the running task: ${definitionArn}$`, 'm'));
    assert.match(switchedOff.stdout, new RegExp(`^Plan sha256: ${planSha}$`, 'm'));
    settled('vayada-pms-backend-service', 1);
    assert.equal(run('readonly-counts-plan', counts, target).status, 0);

    assert.equal(run('readonly-counts', counts, target, 'READONLY_COUNTS').status, 2);
    const stale = run('readonly-counts', counts, target, `READONLY_COUNTS:${'0'.repeat(64)}`);
    assert.equal(stale.status, 2);
    assert.match(stale.stderr, /plan changed/);
    assert.doesNotMatch(awsCalls(), /register/);

    writeFileSync(join(root, 'complete'), 'no');
    const incomplete = run('readonly-counts', counts, target, `READONLY_COUNTS:${planSha}`);
    assert.equal(incomplete.status, 1);
    assert.match(incomplete.stderr, /PMS counts did not complete; no result files written/);
    assert.equal(awsCalls().match(/run-task/g).length, 1);
    assert.match(awsCalls(), /ecs deregister-task-definition\necs delete-task-definitions\n$/);
    assert.equal(existsSync(join(evidence, 'readonly-counts-result.md')), false);
    writeFileSync(join(root, 'complete'), 'yes');

    const result = run('readonly-counts', counts, target, `READONLY_COUNTS:${planSha}`);
    assert.equal(result.status, 0, result.stderr);
    const definitions = readFileSync(join(root, 'definitions.jsonl'), 'utf8').trim().split('\n').map((line) => JSON.parse(line));
    assert.deepEqual(definitions.map((d) => d.family), ['vayada-legacy-readonly-counts-pms', 'vayada-legacy-readonly-counts-booking', 'vayada-legacy-readonly-counts-target']);
    for (const definition of definitions) {
      const [container] = definition.containerDefinitions;
      assert.equal(definition.taskRoleArn, undefined);
      assert.equal(container.secrets.length, 1);
      assert.equal(container.image, `269416271598.dkr.ecr.eu-west-1.amazonaws.com/vayada-pms-backend@${digest}`);
      assert.deepEqual([...container.entryPoint, ...container.command], ['python', '-I', '-c', readFileSync(new URL('./legacy-readonly-counts.py', import.meta.url), 'utf8')]);
      const environment = Object.fromEntries(container.environment.map((e) => [e.name, e.value]));
      assert.equal(environment.VAYADA_DB_RDS_CA_BUNDLE, readFileSync(new URL('../rehearsal/rds-ca-rsa2048-g1.pem', import.meta.url), 'utf8'));
      assert.equal(Object.keys(environment).length, 3);
    }
    assert.deepEqual(definitions.map((d) => d.containerDefinitions[0].secrets[0].name), ['DATABASE_URL', 'BOOKING_ENGINE_DATABASE_URL', 'TARGET_DATABASE_URL']);
    assert.equal(definitions[2].containerDefinitions[0].environment.find((e) => e.name === 'TARGET_CHECK_SQL').value, readFileSync(target, 'utf8'));
    assert.equal(readFileSync(join(evidence, 'readonly-counts-result.md'), 'utf8'), '# VAY-1362 read-only counts (legacy PMS and Booking)\n## PMS section\n## BOOKING section\n');
    assert.equal(readFileSync(join(evidence, 'predeploy-readonly-check-result.md'), 'utf8'), '# Target checks: production target, counts only\n## TARGET section\n');
    for (const name of ['readonly-counts-result.md', 'predeploy-readonly-check-result.md'])
      assert.equal(statSync(join(evidence, name)).mode & 0o777, 0o600);
    assert.equal(awsCalls().match(/ecs delete-task-definitions/g).length, 3);
    const again = run('readonly-counts', counts, target, `READONLY_COUNTS:${planSha}`);
    assert.equal(again.status, 2);
    assert.match(again.stderr, /already exists; use a new evidence folder/);
    // A completed run's folder keeps its plan: re-planning there is refused before AWS, even with "none".
    const replan = run('readonly-counts-plan', counts, 'none');
    assert.equal(replan.status, 2);
    assert.match(replan.stderr, /readonly-counts-result\.md already exists; use a new evidence folder/);
    assert.equal(awsCalls(), '');
    assert.equal(readFileSync(join(evidence, 'readonly-counts-plan.txt'), 'utf8'), planned.stdout);

    // "none" instead of the 6c file: only the legacy task runs, and only the counts result is written.
    const evidenceOnly = join(root, 'evidence-only');
    mkdirSync(evidenceOnly, { mode: 0o700 });
    const runOnly = (...args) => {
      writeFileSync(join(root, 'definitions.jsonl'), '');
      return spawnSync('bash', [join(root, 'scripts/legacy-migration-oneoff.sh'), ...args],
        { encoding: 'utf8', env: { PATH: `${join(root, 'bin')}:${process.env.PATH}`, EVIDENCE_DIR: evidenceOnly } });
    };
    const pmsOnly = join(root, 'pms-only.sql');
    writeFileSync(pmsOnly, '-- (1) LEGACY PMS database: per hotel\nSELECT h.name, count(*) AS n FROM hotels h GROUP BY 1;\n');
    const onlyPlan = runOnly('readonly-counts-plan', pmsOnly, 'none');
    assert.equal(onlyPlan.status, 0, onlyPlan.stderr);
    assert.equal(onlyPlan.stdout.match(/^Task /gm).length, 1);
    assert.match(onlyPlan.stdout, /^Target check SQL sha256: none$/m);
    const onlySha = onlyPlan.stdout.match(/^Plan sha256: ([0-9a-f]{64})$/m)[1];
    assert.notEqual(onlySha, planSha);
    const onlyRun = runOnly('readonly-counts', pmsOnly, 'none', `READONLY_COUNTS:${onlySha}`);
    assert.equal(onlyRun.status, 0, onlyRun.stderr);
    assert.deepEqual(readFileSync(join(root, 'definitions.jsonl'), 'utf8').trim().split('\n').map((line) => JSON.parse(line).family), ['vayada-legacy-readonly-counts-pms']);
    assert.equal(readFileSync(join(evidenceOnly, 'readonly-counts-result.md'), 'utf8'), '# VAY-1362 read-only counts (legacy PMS and Booking)\n## PMS section\n');
    assert.equal(existsSync(join(evidenceOnly, 'predeploy-readonly-check-result.md')), false);

    // "none" instead of the counts file: only the target task runs, and only the target result is written.
    const evidenceTarget = join(root, 'evidence-target');
    mkdirSync(evidenceTarget, { mode: 0o700 });
    const runTarget = (...args) => {
      writeFileSync(join(root, 'definitions.jsonl'), '');
      return spawnSync('bash', [join(root, 'scripts/legacy-migration-oneoff.sh'), ...args],
        { encoding: 'utf8', env: { PATH: `${join(root, 'bin')}:${process.env.PATH}`, EVIDENCE_DIR: evidenceTarget } });
    };
    const neither = runTarget('readonly-counts-plan', 'none', 'none');
    assert.equal(neither.status, 2);
    assert.match(neither.stderr, /not both none/);
    const targetPlan = runTarget('readonly-counts-plan', 'none', target);
    assert.equal(targetPlan.status, 0, targetPlan.stderr);
    assert.equal(targetPlan.stdout.match(/^Task /gm).length, 1);
    assert.match(targetPlan.stdout, /^Task vayada-legacy-readonly-counts-target: /m);
    assert.match(targetPlan.stdout, /^Counts SQL sha256: none$/m);
    assert.doesNotMatch(targetPlan.stdout, /^Block /m);
    const targetSha = targetPlan.stdout.match(/^Plan sha256: ([0-9a-f]{64})$/m)[1];
    const targetRun = runTarget('readonly-counts', 'none', target, `READONLY_COUNTS:${targetSha}`);
    assert.equal(targetRun.status, 0, targetRun.stderr);
    const targetDefinitions = readFileSync(join(root, 'definitions.jsonl'), 'utf8').trim().split('\n').map((line) => JSON.parse(line));
    assert.deepEqual(targetDefinitions.map((d) => d.family), ['vayada-legacy-readonly-counts-target']);
    assert.equal(targetDefinitions[0].containerDefinitions[0].secrets[0].name, 'TARGET_DATABASE_URL');
    assert.equal(readFileSync(join(evidenceTarget, 'predeploy-readonly-check-result.md'), 'utf8'), '# Target checks: production target, counts only\n## TARGET section\n');
    assert.equal(existsSync(join(evidenceTarget, 'readonly-counts-result.md')), false);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('channex handover plans the CLI dry run, then applies exactly that plan for one hotel', () => {
  const root = mkdtempSync(join(tmpdir(), 'channex-handover-'));
  try {
    mkdirSync(join(root, 'scripts'));
    mkdirSync(join(root, 'rehearsal'));
    for (const name of ['legacy-migration-oneoff.sh', 'legacy-migration-oneoff.mjs', 'legacy-migration-tls.cjs', 'next-api-split-compatible-images.txt'])
      copyFileSync(new URL(`./${name}`, import.meta.url), join(root, 'scripts', name));
    copyFileSync(new URL('../rehearsal/rds-ca-rsa2048-g1.pem', import.meta.url), join(root, 'rehearsal/rds-ca-rsa2048-g1.pem'));
    const evidence = join(root, 'evidence');
    mkdirSync(evidence, { mode: 0o700 });
    const readbackFile = join(evidence, 'f7-readback.txt');
    writeFileSync(readbackFile, 'legacy is_active=false readback\n');
    const readbackSha = createHash('sha256').update(readFileSync(readbackFile)).digest('hex');
    writeFileSync(join(root, 'outside.txt'), 'not evidence\n');
    symlinkSync(join(root, 'outside.txt'), join(evidence, 'linked.txt'));
    const PROPERTY = '29f39aae-1111-4222-8333-444455556666';
    const OTHER_PROPERTY = '7d3f6dcc-1111-4222-8333-444455556666';
    // The newest admitted digest that differs from DIGEST: frontend-only releases admit the same api digest twice.
    const OTHER_DIGEST = readFileSync(new URL('./next-api-split-compatible-images.txt', import.meta.url), 'utf8').trim().split('\n').map((line) => line.split(' ')[1]).filter((digest) => digest !== DIGEST).at(-1);
    const CLI_SHA = 'a'.repeat(64);
    const state = (name, value) => writeFileSync(join(root, name), value);
    state('account', '269416271598');
    state('digest', DIGEST);
    state('exit', '0');
    state('network', '{"awsvpcConfiguration":{"subnets":["subnet-1"]}}');
    const cliLines = (lines) => state('events', JSON.stringify({ events: lines.map((message) => ({ message })), nextForwardToken: 'f/1' }));
    const planLine = (overrides = {}) => JSON.stringify({ applied: false, plan: { evidence: { approvalRef: 'x' } }, planSha256: CLI_SHA, ...overrides });
    const applyLine = (overrides = {}) => JSON.stringify({ applied: true, plan: {}, planSha256: CLI_SHA, auditId: 'audit-1', ...overrides });
    mkdirSync(join(root, 'bin'));
    writeFileSync(join(root, 'bin/aws'), `#!/usr/bin/env bash
[[ "$1 $2 $3 $4" == "--profile vayada --region eu-west-1" ]] || { echo "unexpected aws options: $*" >&2; exit 9; }
shift 4
echo "$1 $2" >> "${root}/aws.log"
args=("$@"); for ((i = 0; i < \${#args[@]}; i++)); do
  [[ "\${args[i]}" == --cli-input-json ]] && printf '%s\\n' "\${args[i+1]}" >> "${root}/definitions.jsonl"
done
case "$1 $2" in
  "sts get-caller-identity") cat "${root}/account" ;;
  "ecs describe-services")
    [[ "$*" == *networkConfiguration* ]] && cat "${root}/network" ||
      echo '{"desiredCount":1,"runningCount":1,"deployments":[{"rolloutState":"COMPLETED"}]}' ;;
  "ecs list-tasks") [[ "$*" == *--family* ]] && echo 0 || echo '{"taskArns":["arn:aws:ecs:eu-west-1:269416271598:task/vayada-backend-cluster/feed"]}' ;;
  "ecs register-task-definition") echo arn:aws:ecs:eu-west-1:269416271598:task-definition/vayada-channex-handover-oneoff:1 ;;
  "ecs run-task") echo '{"tasks":[{"taskArn":"arn:aws:ecs:eu-west-1:269416271598:task/vayada-target-database-runtime-preflight/0123456789abcdef0123456789abcdef"}],"failures":[]}' ;;
  "ecs describe-tasks")
    if [[ "$*" == *imageDigest* ]]; then cat "${root}/digest"
    elif [[ "$*" == *lastStatus* ]]; then echo STOPPED
    else echo "{\\"containers\\":[{\\"exitCode\\":$(cat "${root}/exit")}]}"; fi ;;
  "logs get-log-events") [[ "$*" == *next-token* ]] && echo '{"events":[],"nextForwardToken":"f/1"}' || cat "${root}/events" ;;
esac
`);
    chmodSync(join(root, 'bin/aws'), 0o755);
    const script = join(root, 'scripts/legacy-migration-oneoff.sh');
    // /bin/bash: macOS operators run bash 3.2.
    const run = (args) => {
      rmSync(join(root, 'aws.log'), { force: true });
      rmSync(join(root, 'definitions.jsonl'), { force: true });
      return spawnSync('/bin/bash', [script, ...args], { encoding: 'utf8', env: { PATH: `${join(root, 'bin')}:${process.env.PATH}`, EVIDENCE_DIR: evidence } });
    };
    const awsCalls = () => (existsSync(join(root, 'aws.log')) ? readFileSync(join(root, 'aws.log'), 'utf8') : '');
    const definitions = () => readFileSync(join(root, 'definitions.jsonl'), 'utf8').trim().split('\n').map((line) => JSON.parse(line));
    const recordFile = join(evidence, `channex-handover-activate-${PROPERTY}-plan.json`);
    const resultFile = join(evidence, `channex-handover-activate-${PROPERTY}-result.json`);
    const planSha = () => JSON.parse(readFileSync(recordFile, 'utf8')).planSha256;
    const requestFile = join(root, 'activate.json');
    const activate = { action: 'activate', property: PROPERTY, approvalRef: 'flamur-go-aether-b', legacyDisabledAt: '2026-10-12T09:00:00Z', legacyReadbackFile: 'f7-readback.txt' };
    const writeRequest = (request, file = requestFile) => writeFileSync(file, JSON.stringify(request));
    const go = (sha, action = 'activate', property = PROPERTY) => `CHANNEX_HANDOVER:${action}:${property}:${sha}`;
    const plan = () => {
      cliLines(['{"status":"START","command":"target:channex:handover:activate","flags":["--property"]}', planLine()]);
      const result = run(['channex-handover-plan', requestFile]);
      assert.equal(result.status, 0, result.stderr);
      return result;
    };

    // Every input check runs before any AWS call.
    for (const [request, message] of [
      [{ ...activate, action: 'disable' }, /must be activate, attach, revoke, open-sales or close-sales/],
      [{ ...activate, action: 'activate\n' }, /must be activate, attach, revoke, open-sales or close-sales/],
      [{ ...activate, property: PROPERTY.toUpperCase() }, /lowercase UUID/],
      [{ ...activate, property: `${PROPERTY}\n` }, /lowercase UUID/],
      [{ ...activate, extra: 'x' }, /exactly the activate fields/],
      [{ ...activate, approvalRef: 'ok' }, /exactly the activate fields/],
      [{ ...activate, approvalRef: '@flamur go' }, /exactly the activate fields/],
      [{ ...activate, approvalRef: '--apply' }, /exactly the activate fields/],
      [{ ...activate, approvalRef: 'flamur go\n' }, /exactly the activate fields/],
      [{ ...activate, legacyDisabledAt: '2026-10-12 09:00' }, /exactly the activate fields/],
      [{ ...activate, legacyReadbackFile: '../f7-readback.txt' }, /exactly the activate fields/],
      [{ ...activate, legacyReadbackFile: 'missing.txt' }, /non-empty regular file in the evidence folder/],
      [{ ...activate, legacyReadbackFile: 'linked.txt' }, /non-empty regular file in the evidence folder/],
      [{ action: 'revoke', property: PROPERTY, approvalRef: 'flamur-go', legacyDisabledAt: activate.legacyDisabledAt }, /exactly the revoke fields/],
      [{ action: 'revoke', property: PROPERTY, approvalRef: 'flamur-go', reason: '-x legacy' }, /exactly the revoke fields/],
    ]) {
      writeRequest(request);
      const result = run(['channex-handover-plan', requestFile]);
      assert.equal(result.status, 2, `${JSON.stringify(request)} ${result.stderr}`);
      assert.match(result.stderr, message);
      assert.equal(awsCalls(), '');
    }
    writeRequest(activate);
    for (const [confirmation, message] of [
      [go(CLI_SHA), /run channex-handover-plan first/],
      [go(CLI_SHA, 'revoke'), /Confirmation must be CHANNEX_HANDOVER:activate:/],
      [go(CLI_SHA, 'activate', OTHER_PROPERTY), /Confirmation must be CHANNEX_HANDOVER:activate:/],
      [`CHANNEX_HANDOVER:activate:${PROPERTY}:${'A'.repeat(64)}`, /Confirmation must be/],
    ]) {
      const result = run(['channex-handover', requestFile, confirmation]);
      assert.equal(result.status, 2, result.stderr);
      assert.match(result.stderr, message);
      assert.equal(awsCalls(), '');
    }
    // The generic migration path never reaches the handover CLI.
    assert.match(run(['target:channex:handover:activate', requestFile, '0'.repeat(64), 'x']).stderr, /allow-list/);

    // No plan is recorded for an unreviewed image, a failed dry run, an apply-shaped or a repeated plan line.
    state('digest', `sha256:${'0'.repeat(64)}`);
    assert.match(run(['channex-handover-plan', requestFile]).stderr, /not a reviewed pair/);
    assert.doesNotMatch(awsCalls(), /register/);
    state('digest', DIGEST);
    for (const [lines, exit] of [
      [['{"status":"START"}', 'Error: refused: claim_not_historical'], '1'],
      [['{"status":"START"}', planLine()], '1'],
      [['{"status":"START"}', planLine({ applied: true })], '0'],
      [['{"status":"START"}', planLine(), planLine()], '0'],
    ]) {
      cliLines(lines);
      state('exit', exit);
      assert.match(run(['channex-handover-plan', requestFile]).stderr, /no plan recorded/);
      assert.equal(existsSync(recordFile), false);
    }
    state('exit', '0');

    // The plan: the CLI's own read-only dry run on the running reviewed image, target secret only.
    const planned = plan();
    const firstGo = planSha();
    assert.notEqual(firstGo, CLI_SHA);
    assert.match(planned.stdout, new RegExp(`Run after the go: channex-handover ${requestFile} CHANNEX_HANDOVER:activate:${PROPERTY}:${firstGo}`));
    const [planDefinition] = definitions();
    assert.equal(planDefinition.family, 'vayada-channex-handover-oneoff');
    assert.equal(planDefinition.taskRoleArn, undefined);
    const [planContainer] = planDefinition.containerDefinitions;
    assert.equal(planContainer.image, `269416271598.dkr.ecr.eu-west-1.amazonaws.com/vayada-next-api@${DIGEST}`);
    assert.deepEqual([...planContainer.entryPoint, ...planContainer.command], ['node', '--input-type=module', '--eval', dispatcher, 'target']);
    assert.deepEqual(planContainer.secrets.map((x) => `${x.name}=${x.valueFrom.split(':parameter')[1]}`), ['TARGET_DATABASE_URL=/vayada/prod/target-database-url']);
    const planEnv = Object.fromEntries(planContainer.environment.map((e) => [e.name, e.value]));
    assert.equal(planEnv.LEGACY_MIGRATION_COMMAND, 'target:channex:handover:activate');
    assert.deepEqual(JSON.parse(planEnv.LEGACY_MIGRATION_ARGS), ['--property', PROPERTY, '--approval-ref', activate.approvalRef,
      '--legacy-disabled-at', activate.legacyDisabledAt, '--legacy-readback-sha256', readbackSha]);
    assert.equal(planEnv.LEGACY_MIGRATION_FILES, undefined);
    assert.equal(JSON.parse(readFileSync(recordFile, 'utf8')).cliPlanSha256, CLI_SHA);
    assert.equal(statSync(recordFile).mode & 0o777, 0o600);

    // The go must name that plan for an unchanged request; anything the plan bound needs a new go.
    assert.match(run(['channex-handover', requestFile, go(CLI_SHA)]).stderr, /names another plan/);
    writeRequest({ ...activate, approvalRef: 'another-go' });
    assert.match(run(['channex-handover', requestFile, go(firstGo)]).stderr, /names another plan/);
    writeRequest(activate);
    assert.equal(awsCalls(), '');
    const drift = (change, undo) => {
      change();
      const result = run(['channex-handover', requestFile, go(firstGo)]);
      undo();
      assert.equal(result.status, 2, result.stderr);
      assert.match(result.stderr, /plan changed since the go/);
      assert.doesNotMatch(awsCalls(), /register/);
    };
    drift(() => state('digest', OTHER_DIGEST), () => state('digest', DIGEST));
    drift(() => state('network', '{"awsvpcConfiguration":{"subnets":["subnet-2"]}}'), () => state('network', '{"awsvpcConfiguration":{"subnets":["subnet-1"]}}'));
    drift(() => writeFileSync(readbackFile, 'edited readback\n'), () => writeFileSync(readbackFile, 'legacy is_active=false readback\n'));
    const runnerText = readFileSync(script, 'utf8');
    drift(() => writeFileSync(script, `${runnerText}\n# edited\n`), () => writeFileSync(script, runnerText));
    // A re-plan on another image gives a new go; the old go stays refused.
    state('digest', OTHER_DIGEST);
    plan();
    const secondGo = planSha();
    assert.notEqual(secondGo, firstGo);
    assert.match(run(['channex-handover', requestFile, go(firstGo)]).stderr, /names another plan/);
    state('digest', DIGEST);
    plan();
    assert.equal(planSha(), firstGo);

    // A CLI refusal, a non-zero exit, an unapplied report or a marker for another plan writes no result.
    for (const [lines, exit, status] of [
      [['{"status":"START"}', 'Error: refused: plan_changed'], '1', 1],
      [['{"status":"START"}', applyLine()], '3', 3],
      [['{"status":"START"}', applyLine({ applied: false })], '0', 1],
      [['{"status":"START"}', applyLine(), `CHANNEX_HANDOVER_COMPLETE action=activate property=${PROPERTY} planSha256=${'c'.repeat(64)} replayed=false`], '0', 1],
    ]) {
      cliLines(lines);
      state('exit', exit);
      const result = run(['channex-handover', requestFile, go(firstGo)]);
      assert.equal(result.status, status, result.stderr);
      assert.match(result.stderr, /did not complete; no result written/);
      assert.equal(existsSync(resultFile), false);
    }
    state('exit', '0');

    // The apply passes --apply <CLI plan sha> and keeps the result; the folder then refuses this action again.
    cliLines(['{"status":"START"}', applyLine(), `CHANNEX_HANDOVER_COMPLETE action=activate property=${PROPERTY} planSha256=${CLI_SHA} replayed=false`]);
    const applied = run(['channex-handover', requestFile, go(firstGo)]);
    assert.equal(applied.status, 0, applied.stderr);
    const applyEnv = Object.fromEntries(definitions()[0].containerDefinitions[0].environment.map((e) => [e.name, e.value]));
    assert.deepEqual(JSON.parse(applyEnv.LEGACY_MIGRATION_ARGS).slice(-2), ['--apply', CLI_SHA]);
    assert.match(awsCalls(), /ecs register-task-definition\necs run-task\n[\s\S]*ecs deregister-task-definition\necs delete-task-definitions\n$/);
    const result = JSON.parse(readFileSync(resultFile, 'utf8'));
    assert.deepEqual([result.auditId, result.goPlanSha256], ['audit-1', firstGo]);
    const again = run(['channex-handover', requestFile, go(firstGo)]);
    assert.equal(again.status, 2);
    assert.match(again.stderr, /already exists; use a new evidence folder/);
    assert.equal(awsCalls(), '');

    // Revoke and the sales actions carry only their own flags.
    for (const [request, flags] of [
      [{ action: 'revoke', property: PROPERTY, approvalRef: 'flamur-go-revoke', reason: 'legacy kept polling' }, ['--reason', 'legacy kept polling']],
      [{ action: 'open-sales', property: PROPERTY, approvalRef: 'flamur-go-open' }, []],
      [{ action: 'close-sales', property: PROPERTY, approvalRef: 'flamur-go-close' }, []],
    ]) {
      const file = join(root, `${request.action}.json`);
      writeRequest(request, file);
      cliLines(['{"status":"START"}', planLine()]);
      const result = run(['channex-handover-plan', file]);
      assert.equal(result.status, 0, result.stderr);
      const env = Object.fromEntries(definitions()[0].containerDefinitions[0].environment.map((e) => [e.name, e.value]));
      assert.equal(env.LEGACY_MIGRATION_COMMAND, `target:channex:handover:${request.action}`);
      assert.deepEqual(JSON.parse(env.LEGACY_MIGRATION_ARGS), ['--property', PROPERTY, '--approval-ref', request.approvalRef, ...flags]);
      assert.equal(env.LEGACY_MIGRATION_FILES, undefined);
    }

    // Attach (VAY-2108): the Channex id and the reviewed manifest file travel with the activate inputs.
    const EXTERNAL = '50e2edff-1111-4222-8333-444455556666';
    const manifestFile = join(evidence, 'tiga-manifest.json');
    const manifest = { capabilities: ['booking', 'ari'], roomTypes: [{ roomTypeId: PROPERTY, externalRoomTypeId: EXTERNAL, ratePlans: [] }], unmappedRoomTypeIds: [] };
    writeFileSync(manifestFile, `${JSON.stringify(manifest, null, 2)}\n`);
    const manifestSha = createHash('sha256').update(readFileSync(manifestFile)).digest('hex');
    const attach = { action: 'attach', property: PROPERTY, externalProperty: EXTERNAL, approvalRef: 'flamur-go-tiga', legacyDisabledAt: '2026-10-28T09:00:00Z', legacyReadbackFile: 'f7-readback.txt', manifestFile: 'tiga-manifest.json' };
    const attachFile = join(root, 'attach.json');
    writeFileSync(join(evidence, 'two-objects.json'), '{"a":1}\n{"b":2}\n');
    writeFileSync(join(evidence, 'huge.json'), JSON.stringify({ roomTypes: Array.from({ length: 900 }, (_, i) => ({ id: `${i}-${Math.random()}-${Math.random()}` })) }));
    for (const [request, message] of [
      [{ ...attach, externalProperty: EXTERNAL.toUpperCase() }, /exactly the attach fields/],
      [{ ...attach, manifestFile: '../outside.txt' }, /exactly the attach fields/],
      [{ ...attach, manifestFile: 'linked.txt' }, /non-empty regular file under 64 KB/],
      [{ ...attach, manifestFile: 'f7-readback.txt' }, /exactly one JSON object/],
      [{ ...attach, manifestFile: 'missing.json' }, /non-empty regular file under 64 KB/],
      [{ ...attach, manifestFile: 'two-objects.json' }, /exactly one JSON object/],
      [{ ...attach, manifestFile: 'huge.json' }, /compresses to more than 16 KB/],
      [{ ...activate, externalProperty: EXTERNAL }, /exactly the activate fields/],
    ]) {
      writeRequest(request, attachFile);
      const result = run(['channex-handover-plan', attachFile]);
      assert.equal(result.status, 2, result.stderr);
      assert.match(result.stderr, message);
      assert.equal(awsCalls(), '');
    }
    writeRequest(attach, attachFile);
    cliLines(['{"status":"START"}', planLine()]);
    const attached = run(['channex-handover-plan', attachFile]);
    assert.equal(attached.status, 0, attached.stderr);
    const attachEnv = Object.fromEntries(definitions()[0].containerDefinitions[0].environment.map((e) => [e.name, e.value]));
    assert.equal(attachEnv.LEGACY_MIGRATION_COMMAND, 'target:channex:handover:attach');
    assert.deepEqual(JSON.parse(attachEnv.LEGACY_MIGRATION_ARGS), ['--property', PROPERTY, '--external-property', EXTERNAL, '--approval-ref', 'flamur-go-tiga',
      '--legacy-disabled-at', '2026-10-28T09:00:00Z', '--legacy-readback-sha256', readbackSha, '--manifest', '@manifest']);
    assert.deepEqual(JSON.parse(gunzipSync(Buffer.from(attachEnv.LEGACY_MIGRATION_FILES, 'base64')).toString()), { manifest });
    const attachRecord = JSON.parse(readFileSync(join(evidence, `channex-handover-attach-${PROPERTY}-plan.json`), 'utf8'));
    assert.equal(attachRecord.binding.manifestSha256, manifestSha);
    // A changed manifest changes the binding, so the recorded go no longer matches.
    writeFileSync(manifestFile, JSON.stringify({ ...manifest, unmappedRoomTypeIds: [EXTERNAL] }));
    cliLines(['{"status":"START"}', applyLine()]);
    const changedManifest = run(['channex-handover', attachFile, go(attachRecord.planSha256, 'attach')]);
    assert.equal(changedManifest.status, 2, changedManifest.stderr);
    assert.match(changedManifest.stderr, /plan changed since the go/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('the dispatcher maps each handover action to the handover CLI with the target secret only', () => {
  const dir = mkdtempSync(join(tmpdir(), 'channex-handover-dispatch-'));
  try {
    writeFileSync(join(dir, 'stub.cjs'), `const cp = require('node:child_process');
cp.spawnSync = (file, argv, options) => { console.log(JSON.stringify({ argv: argv.slice(2), urls: Object.keys(options.env).filter((k) => k.endsWith('DATABASE_URL')).sort() })); return { status: 0 }; };
require('node:module').syncBuiltinESMExports();`);
    for (const action of ['activate', 'attach', 'revoke', 'open-sales', 'close-sales']) {
      const result = dispatch('target', { ...DB_ENV, LEGACY_MIGRATION_COMMAND: `target:channex:handover:${action}`,
        LEGACY_MIGRATION_ARGS: JSON.stringify(['--property', '29f39aae-1111-4222-8333-444455556666', '--approval-ref', 'go']) }, ['--require', join(dir, 'stub.cjs')]);
      assert.equal(result.status, 0, result.stderr);
      const [start, run] = result.stdout.trim().split('\n').map((line) => JSON.parse(line));
      assert.deepEqual(start.flags, ['--property', '--approval-ref']);
      assert.deepEqual(run.argv, ['/app/packages/backend-migration/dist/cli/channexHandover.js', action, '--property', '29f39aae-1111-4222-8333-444455556666', '--approval-ref', 'go']);
      assert.equal(dispatch('source', { ...DB_ENV, LEGACY_MIGRATION_COMMAND: `target:channex:handover:${action}`, LEGACY_MIGRATION_ARGS: '[]' }).status, 64);
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// VAY-2479: the WorkOS user resync runs the apps/api CLI as the identity login, never the migration owner.
const IDENTITY_ENV = {
  VAYADA_DB_RDS_CA_BUNDLE: CA, LEGACY_MIGRATION_TLS_PRELOAD: TLS_PRELOAD,
  AUTH_DATABASE_URL: `postgresql://vayada_next_identity_runtime:pw@${PROD_HOST}:5432/vayada_target_prod?sslmode=require`,
  WORKOS_API_KEY: 'sk_test_not_a_real_key',
};

test('the dispatcher runs the WorkOS user resync CLI from apps/api with the identity login only', () => {
  assert.match(dispatcher, /'identity:workos:user-resync': \['identity', 'workosUserResync\.js'\]/);
  const dir = mkdtempSync(join(tmpdir(), 'workos-user-resync-dispatch-'));
  try {
    writeFileSync(join(dir, 'stub.cjs'), `const cp = require('node:child_process');
cp.spawnSync = (file, argv, options) => { console.log(JSON.stringify({ argv: argv.slice(2), urls: Object.keys(options.env).filter((k) => k.endsWith('DATABASE_URL')).sort(), auth: options.env.AUTH_DATABASE_URL, key: options.env.WORKOS_API_KEY, tls: JSON.parse(options.env.LEGACY_MIGRATION_TLS) })); return { status: 0 }; };
require('node:module').syncBuiltinESMExports();`);
    const args = JSON.stringify(['--approval-ref', 'VAY-2479']);
    const result = dispatch('identity', { ...IDENTITY_ENV, LEGACY_MIGRATION_COMMAND: 'identity:workos:user-resync', LEGACY_MIGRATION_ARGS: args }, ['--require', join(dir, 'stub.cjs')]);
    assert.equal(result.status, 0, result.stderr);
    const [start, run] = result.stdout.trim().split('\n').map((line) => JSON.parse(line));
    assert.deepEqual(start, { status: 'START', command: 'identity:workos:user-resync', flags: ['--approval-ref'] });
    assert.deepEqual(run.argv, ['/app/apps/api/dist/cli/workosUserResync.js', '--approval-ref', 'VAY-2479']);
    assert.deepEqual(run.urls, ['AUTH_DATABASE_URL']);
    assert.match(run.auth, new RegExp(`^postgresql://vayada_next_identity_runtime:pw@${PROD_HOST}:5432/vayada_target_prod\\?sslmode=verify-full&sslrootcert=`));
    assert.equal(run.key, IDENTITY_ENV.WORKOS_API_KEY);
    assert.equal(run.tls.cliDir, '/app/apps/api/dist/cli');
    assert.deepEqual(run.tls.hosts, [PROD_HOST]);
    rmSync(join(run.tls.ca, '..'), { recursive: true, force: true });

    for (const [kind, env, code] of [
      // The resync never runs in a target or source task, and identity tasks run nothing else.
      ['target', { ...DB_ENV, LEGACY_MIGRATION_COMMAND: 'identity:workos:user-resync', LEGACY_MIGRATION_ARGS: args }, 'command_not_allowed_for_task'],
      ['identity', { ...IDENTITY_ENV, LEGACY_MIGRATION_COMMAND: 'target:migration-status', LEGACY_MIGRATION_ARGS: '[]' }, 'command_not_allowed_for_task'],
      ['identity', { ...IDENTITY_ENV, LEGACY_MIGRATION_COMMAND: 'target:channex:handover:activate', LEGACY_MIGRATION_ARGS: '[]' }, 'command_not_allowed_for_task'],
      // Only the identity login, and no other database URL next to it.
      ['identity', { ...IDENTITY_ENV, LEGACY_MIGRATION_COMMAND: 'identity:workos:user-resync', LEGACY_MIGRATION_ARGS: args, AUTH_DATABASE_URL: DB_ENV.TARGET_DATABASE_URL }, 'database_url_not_pinned'],
      ['identity', { ...IDENTITY_ENV, LEGACY_MIGRATION_COMMAND: 'identity:workos:user-resync', LEGACY_MIGRATION_ARGS: args, AUTH_DATABASE_URL: IDENTITY_ENV.AUTH_DATABASE_URL.replace(PROD_HOST, RESTORE_HOST) }, 'database_url_not_pinned'],
      ['identity', { ...IDENTITY_ENV, LEGACY_MIGRATION_COMMAND: 'identity:workos:user-resync', LEGACY_MIGRATION_ARGS: args, AUTH_DATABASE_URL: '' }, 'database_url_not_pinned'],
      ['identity', { ...IDENTITY_ENV, LEGACY_MIGRATION_COMMAND: 'identity:workos:user-resync', LEGACY_MIGRATION_ARGS: args, TARGET_DATABASE_URL: DB_ENV.TARGET_DATABASE_URL }, 'unexpected_database_url'],
      ['identity', { ...IDENTITY_ENV, LEGACY_MIGRATION_COMMAND: 'identity:workos:user-resync', LEGACY_MIGRATION_ARGS: args, LEGACY_MIGRATION_TLS_PRELOAD: '' }, 'tls_preload_invalid'],
    ]) {
      const refused = dispatch(kind, env, ['--require', join(dir, 'stub.cjs')]);
      assert.equal(refused.status, 64, `${kind} ${env.LEGACY_MIGRATION_COMMAND} ${refused.stdout}`);
      assert.deepEqual(JSON.parse(refused.stderr), { status: 'REFUSED', code });
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('workos user resync plans the CLI dry run as the identity login, then applies exactly that plan', () => {
  const root = mkdtempSync(join(tmpdir(), 'workos-user-resync-'));
  try {
    mkdirSync(join(root, 'scripts'));
    mkdirSync(join(root, 'rehearsal'));
    for (const name of ['legacy-migration-oneoff.sh', 'legacy-migration-oneoff.mjs', 'legacy-migration-tls.cjs', 'next-api-split-compatible-images.txt'])
      copyFileSync(new URL(`./${name}`, import.meta.url), join(root, 'scripts', name));
    copyFileSync(new URL('../rehearsal/rds-ca-rsa2048-g1.pem', import.meta.url), join(root, 'rehearsal/rds-ca-rsa2048-g1.pem'));
    const evidence = join(root, 'evidence');
    mkdirSync(evidence, { mode: 0o700 });
    const OTHER_DIGEST = readFileSync(new URL('./next-api-split-compatible-images.txt', import.meta.url), 'utf8').trim().split('\n').map((line) => line.split(' ')[1]).filter((digest) => digest !== DIGEST).at(-1);
    const CLI_SHA = 'b'.repeat(64);
    const REF = 'VAY-2479';
    const state = (name, value) => writeFileSync(join(root, name), value);
    state('account', '269416271598');
    state('digest', DIGEST);
    state('exit', '0');
    state('network', '{"awsvpcConfiguration":{"subnets":["subnet-1"]}}');
    const cliLines = (lines) => state('events', JSON.stringify({ events: lines.map((message) => ({ message })), nextForwardToken: 'f/1' }));
    const planLine = (overrides = {}) => JSON.stringify({ planSha256: CLI_SHA, applied: false, approvalRef: REF, plan: { totals: { users: 18 } }, ...overrides });
    const applyLine = (overrides = {}) => JSON.stringify({ planSha256: CLI_SHA, applied: true, approvalRef: REF, result: { usersUpdated: 16 }, ...overrides });
    const marker = (sha = CLI_SHA) => `WORKOS_USER_RESYNC_COMPLETE planSha256=${sha} updated=16 resolved=41 acknowledged=196 skipped=0`;
    mkdirSync(join(root, 'bin'));
    writeFileSync(join(root, 'bin/aws'), `#!/usr/bin/env bash
[[ "$1 $2 $3 $4" == "--profile vayada --region eu-west-1" ]] || { echo "unexpected aws options: $*" >&2; exit 9; }
shift 4
echo "$1 $2" >> "${root}/aws.log"
args=("$@"); for ((i = 0; i < \${#args[@]}; i++)); do
  [[ "\${args[i]}" == --cli-input-json ]] && printf '%s\\n' "\${args[i+1]}" >> "${root}/definitions.jsonl"
done
case "$1 $2" in
  "sts get-caller-identity") cat "${root}/account" ;;
  "ecs describe-services")
    [[ "$*" == *networkConfiguration* ]] && cat "${root}/network" ||
      echo '{"desiredCount":1,"runningCount":1,"deployments":[{"rolloutState":"COMPLETED"}]}' ;;
  "ecs list-tasks")
    if [[ "$*" == *--family* ]]; then [[ -f "${root}/running" && "$*" == *"$(cat "${root}/running")"* ]] && echo 1 || echo 0
    else echo '{"taskArns":["arn:aws:ecs:eu-west-1:269416271598:task/vayada-backend-cluster/feed"]}'; fi ;;
  "ecs register-task-definition") echo arn:aws:ecs:eu-west-1:269416271598:task-definition/vayada-workos-user-resync-oneoff:1 ;;
  "ecs run-task") echo '{"tasks":[{"taskArn":"arn:aws:ecs:eu-west-1:269416271598:task/vayada-target-database-runtime-preflight/0123456789abcdef0123456789abcdef"}],"failures":[]}' ;;
  "ecs describe-tasks")
    if [[ "$*" == *imageDigest* ]]; then cat "${root}/digest"
    elif [[ "$*" == *lastStatus* ]]; then echo STOPPED
    else echo "{\\"containers\\":[{\\"exitCode\\":$(cat "${root}/exit")}]}"; fi ;;
  "logs get-log-events") [[ "$*" == *next-token* ]] && echo '{"events":[],"nextForwardToken":"f/1"}' || cat "${root}/events" ;;
esac
`);
    chmodSync(join(root, 'bin/aws'), 0o755);
    const script = join(root, 'scripts/legacy-migration-oneoff.sh');
    // /bin/bash: macOS operators run bash 3.2.
    const run = (args) => {
      rmSync(join(root, 'aws.log'), { force: true });
      rmSync(join(root, 'definitions.jsonl'), { force: true });
      return spawnSync('/bin/bash', [script, ...args], { encoding: 'utf8', env: { PATH: `${join(root, 'bin')}:${process.env.PATH}`, EVIDENCE_DIR: evidence } });
    };
    const awsCalls = () => (existsSync(join(root, 'aws.log')) ? readFileSync(join(root, 'aws.log'), 'utf8') : '');
    const definitions = () => readFileSync(join(root, 'definitions.jsonl'), 'utf8').trim().split('\n').map((line) => JSON.parse(line));
    const recordFile = join(evidence, 'workos-user-resync-plan.json');
    const resultFile = join(evidence, 'workos-user-resync-result.json');
    const planSha = () => JSON.parse(readFileSync(recordFile, 'utf8')).planSha256;
    const go = (sha) => `WORKOS_USER_RESYNC:${sha}`;
    const plan = (ref = REF) => {
      cliLines(['{"status":"START","command":"identity:workos:user-resync","flags":["--approval-ref"]}', planLine({ approvalRef: ref })]);
      const result = run(['workos-user-resync-plan', ref]);
      assert.equal(result.status, 0, result.stderr);
      return result;
    };

    // Every input check runs before any AWS call.
    for (const [args, status, message] of [
      [['workos-user-resync-plan', 'x'], 2, /approval reference must be/],
      [['workos-user-resync-plan', '--apply'], 2, /approval reference must be/],
      [['workos-user-resync-plan', 'VAY 2479'], 2, /approval reference must be/],
      [['workos-user-resync-plan', 'VAY-2479\n'], 2, /approval reference must be/],
      [['workos-user-resync-plan', REF, 'extra'], 2, /Usage/],
      [['workos-user-resync', REF], 2, /Usage/],
      [['workos-user-resync', REF, CLI_SHA], 2, /Confirmation must be WORKOS_USER_RESYNC:<plan sha256>/],
      [['workos-user-resync', REF, `WORKOS_USER_RESYNC:${'A'.repeat(64)}`], 2, /Confirmation must be/],
      [['workos-user-resync', REF, go(CLI_SHA)], 2, /run workos-user-resync-plan first/],
    ]) {
      const result = run(args);
      assert.equal(result.status, status, `${JSON.stringify(args)} ${result.stderr}`);
      assert.match(result.stderr, message);
      assert.equal(awsCalls(), '');
    }
    // The generic migration path never reaches the resync CLI.
    assert.match(run(['identity:workos:user-resync', join(root, 'none.json'), '0'.repeat(64), 'x']).stderr, /allow-list/);

    // No plan for an unreviewed image, while another one-off runs, or from a failed or apply-shaped dry run.
    state('digest', `sha256:${'0'.repeat(64)}`);
    assert.match(run(['workos-user-resync-plan', REF]).stderr, /not a reviewed pair/);
    assert.doesNotMatch(awsCalls(), /register/);
    state('digest', DIGEST);
    for (const family of ['vayada-channex-handover-oneoff', 'vayada-workos-user-resync-oneoff', 'vayada-legacy-migration-oneoff-target']) {
      state('running', family);
      assert.match(run(['workos-user-resync-plan', REF]).stderr, /still running/);
      assert.doesNotMatch(awsCalls(), /register/);
    }
    rmSync(join(root, 'running'));
    for (const [lines, exit] of [
      [['{"status":"START"}', '{"status":"REFUSED","code":"identity_login_required"}'], '64'],
      [['{"status":"START"}', planLine()], '1'],
      [['{"status":"START"}', planLine({ applied: true })], '0'],
      [['{"status":"START"}', planLine(), planLine()], '0'],
    ]) {
      cliLines(lines);
      state('exit', exit);
      assert.match(run(['workos-user-resync-plan', REF]).stderr, /no plan recorded/);
      assert.equal(existsSync(recordFile), false);
    }
    state('exit', '0');

    // The plan: the CLI's own dry run on the running reviewed image, identity login and WorkOS key only.
    const planned = plan();
    const firstGo = planSha();
    assert.notEqual(firstGo, CLI_SHA);
    assert.match(planned.stdout, new RegExp(`Run after the go: workos-user-resync ${REF} WORKOS_USER_RESYNC:${firstGo}`));
    const [planDefinition] = definitions();
    assert.equal(planDefinition.family, 'vayada-workos-user-resync-oneoff');
    assert.equal(planDefinition.taskRoleArn, undefined);
    const [planContainer] = planDefinition.containerDefinitions;
    assert.equal(planContainer.image, `269416271598.dkr.ecr.eu-west-1.amazonaws.com/vayada-next-api@${DIGEST}`);
    assert.deepEqual([...planContainer.entryPoint, ...planContainer.command], ['node', '--input-type=module', '--eval', dispatcher, 'identity']);
    assert.deepEqual(planContainer.secrets.map((x) => `${x.name}=${x.valueFrom.split(':parameter')[1]}`),
      ['AUTH_DATABASE_URL=/vayada/prod/target-database-identity-runtime-url', 'WORKOS_API_KEY=/vayada/prod/workos-api-key']);
    const planEnv = Object.fromEntries(planContainer.environment.map((e) => [e.name, e.value]));
    assert.equal(planEnv.LEGACY_MIGRATION_COMMAND, 'identity:workos:user-resync');
    assert.deepEqual(JSON.parse(planEnv.LEGACY_MIGRATION_ARGS), ['--approval-ref', REF]);
    assert.equal(planEnv.LEGACY_MIGRATION_FILES, undefined);
    assert.equal(planContainer.logConfiguration.options['awslogs-stream-prefix'], 'workos-user-resync');
    const record = JSON.parse(readFileSync(recordFile, 'utf8'));
    assert.deepEqual([record.approvalRef, record.cliPlanSha256, record.cliPlan], [REF, CLI_SHA, { totals: { users: 18 } }]);
    assert.equal(statSync(recordFile).mode & 0o777, 0o600);

    // The go must name that plan and its approval reference; anything the plan bound needs a new go.
    assert.match(run(['workos-user-resync', REF, go(CLI_SHA)]).stderr, /names another plan/);
    assert.match(run(['workos-user-resync', 'VAY-2480', go(firstGo)]).stderr, /names another plan/);
    assert.equal(awsCalls(), '');
    const drift = (change, undo) => {
      change();
      const result = run(['workos-user-resync', REF, go(firstGo)]);
      undo();
      assert.equal(result.status, 2, result.stderr);
      assert.match(result.stderr, /plan changed since the go/);
      assert.doesNotMatch(awsCalls(), /register/);
    };
    drift(() => state('digest', OTHER_DIGEST), () => state('digest', DIGEST));
    drift(() => state('network', '{"awsvpcConfiguration":{"subnets":["subnet-2"]}}'), () => state('network', '{"awsvpcConfiguration":{"subnets":["subnet-1"]}}'));
    const runnerText = readFileSync(script, 'utf8');
    drift(() => writeFileSync(script, `${runnerText}\n# edited\n`), () => writeFileSync(script, runnerText));
    state('digest', OTHER_DIGEST);
    plan();
    assert.notEqual(planSha(), firstGo);
    assert.match(run(['workos-user-resync', REF, go(firstGo)]).stderr, /names another plan/);
    state('digest', DIGEST);
    plan();
    assert.equal(planSha(), firstGo);

    // A refusal, a non-zero exit, an unapplied report, a missing marker or one for another plan writes no result.
    for (const [lines, exit, status] of [
      [['{"status":"START"}', '{"status":"REFUSED","code":"plan_changed"}'], '64', 64],
      [['{"status":"START"}', applyLine(), marker()], '1', 1],
      [['{"status":"START"}', applyLine({ applied: false }), marker()], '0', 1],
      [['{"status":"START"}', applyLine()], '0', 1],
      [['{"status":"START"}', applyLine(), marker('c'.repeat(64))], '0', 1],
    ]) {
      cliLines(lines);
      state('exit', exit);
      const result = run(['workos-user-resync', REF, go(firstGo)]);
      assert.equal(result.status, status, result.stderr);
      assert.match(result.stderr, /did not complete; no result written/);
      assert.equal(existsSync(resultFile), false);
    }
    state('exit', '0');
    // After an apply ran, the plan it applied stays: a new plan needs a new folder.
    const replan = run(['workos-user-resync-plan', REF]);
    assert.equal(replan.status, 2, replan.stderr);
    assert.match(replan.stderr, /apply already ran from this evidence folder/);
    assert.equal(awsCalls(), '');
    assert.equal(planSha(), firstGo);

    // The apply passes --apply <CLI plan sha> and keeps the result; the folder then refuses another apply.
    cliLines(['{"status":"START"}', applyLine(), marker()]);
    const applied = run(['workos-user-resync', REF, go(firstGo)]);
    assert.equal(applied.status, 0, applied.stderr);
    const applyContainer = definitions()[0].containerDefinitions[0];
    const applyEnv = Object.fromEntries(applyContainer.environment.map((e) => [e.name, e.value]));
    assert.deepEqual(JSON.parse(applyEnv.LEGACY_MIGRATION_ARGS), ['--approval-ref', REF, '--apply', CLI_SHA]);
    assert.deepEqual(applyContainer.secrets.map((x) => x.name), ['AUTH_DATABASE_URL', 'WORKOS_API_KEY']);
    assert.match(awsCalls(), /ecs register-task-definition\necs run-task\n[\s\S]*ecs deregister-task-definition\necs delete-task-definitions\n$/);
    const result = JSON.parse(readFileSync(resultFile, 'utf8'));
    assert.deepEqual([result.result, result.goPlanSha256, result.marker], [{ usersUpdated: 16 }, firstGo, marker()]);
    const again = run(['workos-user-resync', REF, go(firstGo)]);
    assert.equal(again.status, 2);
    assert.match(again.stderr, /already exists; use a new evidence folder/);
    assert.equal(awsCalls(), '');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// VAY-2605: the Channex message backfill runs the apps/api CLI as the next-api runtime login, never the migration owner.
const RUNTIME_ENV = {
  VAYADA_DB_RDS_CA_BUNDLE: CA, LEGACY_MIGRATION_TLS_PRELOAD: TLS_PRELOAD,
  TARGET_DATABASE_URL: `postgresql://vayada_next_api_runtime:pw@${PROD_HOST}:5432/vayada_target_prod?sslmode=require`,
  CHANNEX_API_KEY: 'not_a_real_key', CHANNEX_API_BASE_URL: 'https://app.channex.io',
};

test('the dispatcher runs the Channex message backfill CLI from apps/api with the runtime login only', () => {
  assert.match(dispatcher, /'pms:channex:message-backfill': \['pms', 'channexMessageBackfill\.js'\]/);
  const dir = mkdtempSync(join(tmpdir(), 'channex-message-backfill-dispatch-'));
  try {
    writeFileSync(join(dir, 'stub.cjs'), `const cp = require('node:child_process');
cp.spawnSync = (file, argv, options) => { console.log(JSON.stringify({ argv: argv.slice(2), urls: Object.keys(options.env).filter((k) => k.endsWith('DATABASE_URL')).sort(), target: options.env.TARGET_DATABASE_URL, key: options.env.CHANNEX_API_KEY, base: options.env.CHANNEX_API_BASE_URL, tls: JSON.parse(options.env.LEGACY_MIGRATION_TLS) })); return { status: 0 }; };
require('node:module').syncBuiltinESMExports();`);
    const args = JSON.stringify(['--approval-ref', 'VAY-2605', '--departing-from', '2026-12-07', '--property-id', '00000000-0000-4000-8000-000000000001']);
    const result = dispatch('pms', { ...RUNTIME_ENV, LEGACY_MIGRATION_COMMAND: 'pms:channex:message-backfill', LEGACY_MIGRATION_ARGS: args }, ['--require', join(dir, 'stub.cjs')]);
    assert.equal(result.status, 0, result.stderr);
    const [start, run] = result.stdout.trim().split('\n').map((line) => JSON.parse(line));
    assert.deepEqual(start, { status: 'START', command: 'pms:channex:message-backfill', flags: ['--approval-ref', '--departing-from', '--property-id'] });
    assert.deepEqual(run.argv, ['/app/apps/api/dist/cli/channexMessageBackfill.js', ...JSON.parse(args)]);
    assert.deepEqual(run.urls, ['TARGET_DATABASE_URL']);
    assert.match(run.target, new RegExp(`^postgresql://vayada_next_api_runtime:pw@${PROD_HOST}:5432/vayada_target_prod\\?sslmode=verify-full&sslrootcert=`));
    assert.deepEqual([run.key, run.base], [RUNTIME_ENV.CHANNEX_API_KEY, 'https://app.channex.io']);
    assert.equal(run.tls.cliDir, '/app/apps/api/dist/cli');
    assert.deepEqual(run.tls.hosts, [PROD_HOST]);
    rmSync(join(run.tls.ca, '..'), { recursive: true, force: true });

    for (const [kind, env, code] of [
      // The backfill never runs in a target, source or identity task, and pms tasks run nothing else.
      ['target', { ...DB_ENV, LEGACY_MIGRATION_COMMAND: 'pms:channex:message-backfill', LEGACY_MIGRATION_ARGS: args }, 'command_not_allowed_for_task'],
      ['identity', { ...RUNTIME_ENV, LEGACY_MIGRATION_COMMAND: 'pms:channex:message-backfill', LEGACY_MIGRATION_ARGS: args }, 'command_not_allowed_for_task'],
      ['pms', { ...RUNTIME_ENV, LEGACY_MIGRATION_COMMAND: 'target:migration-status', LEGACY_MIGRATION_ARGS: '[]' }, 'command_not_allowed_for_task'],
      ['pms', { ...RUNTIME_ENV, LEGACY_MIGRATION_COMMAND: 'identity:workos:user-resync', LEGACY_MIGRATION_ARGS: '[]' }, 'command_not_allowed_for_task'],
      // Only the runtime login, and no other database URL next to it.
      ['pms', { ...RUNTIME_ENV, LEGACY_MIGRATION_COMMAND: 'pms:channex:message-backfill', LEGACY_MIGRATION_ARGS: args, TARGET_DATABASE_URL: DB_ENV.TARGET_DATABASE_URL }, 'database_url_not_pinned'],
      ['pms', { ...RUNTIME_ENV, LEGACY_MIGRATION_COMMAND: 'pms:channex:message-backfill', LEGACY_MIGRATION_ARGS: args, TARGET_DATABASE_URL: RUNTIME_ENV.TARGET_DATABASE_URL.replace(PROD_HOST, RESTORE_HOST) }, 'database_url_not_pinned'],
      ['pms', { ...RUNTIME_ENV, LEGACY_MIGRATION_COMMAND: 'pms:channex:message-backfill', LEGACY_MIGRATION_ARGS: args, TARGET_DATABASE_URL: '' }, 'database_url_not_pinned'],
      ['pms', { ...RUNTIME_ENV, LEGACY_MIGRATION_COMMAND: 'pms:channex:message-backfill', LEGACY_MIGRATION_ARGS: args, AUTH_DATABASE_URL: IDENTITY_ENV.AUTH_DATABASE_URL }, 'unexpected_database_url'],
      ['pms', { ...RUNTIME_ENV, LEGACY_MIGRATION_COMMAND: 'pms:channex:message-backfill', LEGACY_MIGRATION_ARGS: args, LEGACY_MIGRATION_TLS_PRELOAD: '' }, 'tls_preload_invalid'],
    ]) {
      const refused = dispatch(kind, env, ['--require', join(dir, 'stub.cjs')]);
      assert.equal(refused.status, 64, `${kind} ${env.LEGACY_MIGRATION_COMMAND} ${refused.stdout}`);
      assert.deepEqual(JSON.parse(refused.stderr), { status: 'REFUSED', code });
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('channex message backfill plans the CLI dry run as the runtime login, then applies exactly that plan', () => {
  const root = mkdtempSync(join(tmpdir(), 'channex-message-backfill-'));
  try {
    mkdirSync(join(root, 'scripts'));
    mkdirSync(join(root, 'rehearsal'));
    for (const name of ['legacy-migration-oneoff.sh', 'legacy-migration-oneoff.mjs', 'legacy-migration-tls.cjs', 'next-api-split-compatible-images.txt'])
      copyFileSync(new URL(`./${name}`, import.meta.url), join(root, 'scripts', name));
    copyFileSync(new URL('../rehearsal/rds-ca-rsa2048-g1.pem', import.meta.url), join(root, 'rehearsal/rds-ca-rsa2048-g1.pem'));
    const evidence = join(root, 'evidence');
    mkdirSync(evidence, { mode: 0o700 });
    const OTHER_DIGEST = readFileSync(new URL('./next-api-split-compatible-images.txt', import.meta.url), 'utf8').trim().split('\n').map((line) => line.split(' ')[1]).filter((digest) => digest !== DIGEST).at(-1);
    const CLI_SHA = 'b'.repeat(64);
    const REF = 'VAY-2605';
    const FROM = '2026-12-07';
    const TIGA = '00000000-0000-4000-8000-00000000000b';
    const AETHER = '00000000-0000-4000-8000-00000000000a';
    const IDS = `${TIGA},${AETHER}`;
    const state = (name, value) => writeFileSync(join(root, name), value);
    state('account', '269416271598');
    state('digest', DIGEST);
    state('exit', '0');
    state('network', '{"awsvpcConfiguration":{"subnets":["subnet-1"]}}');
    const cliLines = (lines) => state('events', JSON.stringify({ events: lines.map((message) => ({ message })), nextForwardToken: 'f/1' }));
    const planLine = (overrides = {}) => JSON.stringify({ planSha256: CLI_SHA, applied: false, approvalRef: REF, plan: { totals: { threadsToCreate: 96, messagesToInsert: 263 } }, ...overrides });
    const applyLine = (overrides = {}) => JSON.stringify({ planSha256: CLI_SHA, applied: true, approvalRef: REF, result: { threadsCreated: 96, messagesInserted: 263 }, ...overrides });
    const progressLine = JSON.stringify({ progress: { thread: 'abcdef12', inserted: 3, duplicates: 0 } });
    const marker = (sha = CLI_SHA) => `CHANNEX_MESSAGE_BACKFILL_COMPLETE planSha256=${sha} threadsCreated=96 threadsExtended=0 messagesInserted=263 duplicates=0`;
    mkdirSync(join(root, 'bin'));
    writeFileSync(join(root, 'bin/aws'), `#!/usr/bin/env bash
[[ "$1 $2 $3 $4" == "--profile vayada --region eu-west-1" ]] || { echo "unexpected aws options: $*" >&2; exit 9; }
shift 4
echo "$1 $2" >> "${root}/aws.log"
args=("$@"); for ((i = 0; i < \${#args[@]}; i++)); do
  [[ "\${args[i]}" == --cli-input-json ]] && printf '%s\\n' "\${args[i+1]}" >> "${root}/definitions.jsonl"
done
case "$1 $2" in
  "sts get-caller-identity") cat "${root}/account" ;;
  "ecs describe-services")
    [[ "$*" == *networkConfiguration* ]] && cat "${root}/network" ||
      echo '{"desiredCount":1,"runningCount":1,"deployments":[{"rolloutState":"COMPLETED"}]}' ;;
  "ecs list-tasks")
    if [[ "$*" == *--family* ]]; then [[ -f "${root}/running" && "$*" == *"$(cat "${root}/running")"* ]] && echo 1 || echo 0
    else echo '{"taskArns":["arn:aws:ecs:eu-west-1:269416271598:task/vayada-backend-cluster/feed"]}'; fi ;;
  "ecs register-task-definition") echo arn:aws:ecs:eu-west-1:269416271598:task-definition/vayada-channex-message-backfill-oneoff:1 ;;
  "ecs run-task") echo '{"tasks":[{"taskArn":"arn:aws:ecs:eu-west-1:269416271598:task/vayada-target-database-runtime-preflight/0123456789abcdef0123456789abcdef"}],"failures":[]}' ;;
  "ecs describe-tasks")
    if [[ "$*" == *imageDigest* ]]; then cat "${root}/digest"
    elif [[ "$*" == *lastStatus* ]]; then echo STOPPED
    else echo "{\\"containers\\":[{\\"exitCode\\":$(cat "${root}/exit")}]}"; fi ;;
  "logs get-log-events") [[ "$*" == *next-token* ]] && echo '{"events":[],"nextForwardToken":"f/1"}' || cat "${root}/events" ;;
esac
`);
    chmodSync(join(root, 'bin/aws'), 0o755);
    const script = join(root, 'scripts/legacy-migration-oneoff.sh');
    // /bin/bash: macOS operators run bash 3.2.
    const run = (args) => {
      rmSync(join(root, 'aws.log'), { force: true });
      rmSync(join(root, 'definitions.jsonl'), { force: true });
      return spawnSync('/bin/bash', [script, ...args], { encoding: 'utf8', env: { PATH: `${join(root, 'bin')}:${process.env.PATH}`, EVIDENCE_DIR: evidence } });
    };
    const awsCalls = () => (existsSync(join(root, 'aws.log')) ? readFileSync(join(root, 'aws.log'), 'utf8') : '');
    const definitions = () => readFileSync(join(root, 'definitions.jsonl'), 'utf8').trim().split('\n').map((line) => JSON.parse(line));
    const recordFile = join(evidence, 'channex-message-backfill-plan.json');
    const resultFile = join(evidence, 'channex-message-backfill-result.json');
    const planSha = () => JSON.parse(readFileSync(recordFile, 'utf8')).planSha256;
    const go = (sha) => `CHANNEX_MESSAGE_BACKFILL:${sha}`;
    const plan = () => {
      cliLines(['{"status":"START","command":"pms:channex:message-backfill","flags":["--approval-ref"]}', planLine()]);
      const result = run(['channex-message-backfill-plan', REF, FROM, IDS]);
      assert.equal(result.status, 0, result.stderr);
      return result;
    };
    const ARGS = ['--approval-ref', REF, '--departing-from', FROM, '--property-id', AETHER, '--property-id', TIGA];

    // Every input check runs before any AWS call.
    for (const [args, message] of [
      [['channex-message-backfill-plan', 'x', FROM, IDS], /approval reference must be/],
      [['channex-message-backfill-plan', 'VAY 2605', FROM, IDS], /approval reference must be/],
      [['channex-message-backfill-plan', REF, '2026-13-01', IDS], /departure date must be/],
      [['channex-message-backfill-plan', REF, '07.12.2026', IDS], /departure date must be/],
      [['channex-message-backfill-plan', REF, FROM, 'Tiga'], /property ids must be/],
      [['channex-message-backfill-plan', REF, FROM, `${TIGA},`], /property ids must be/],
      [['channex-message-backfill-plan', REF, FROM, TIGA.toUpperCase()], /property ids must be/],
      [['channex-message-backfill-plan', REF, FROM, `${TIGA},${TIGA}`], /property ids must be/],
      [['channex-message-backfill-plan', REF, FROM, Array(11).fill(TIGA).map((id, i) => id.slice(0, -2) + String(i).padStart(2, '0')).join(',')], /property ids must be/],
      [['channex-message-backfill-plan', REF, FROM], /Usage/],
      [['channex-message-backfill-plan', REF, FROM, IDS, 'extra'], /Usage/],
      [['channex-message-backfill', REF, FROM, IDS], /Usage/],
      [['channex-message-backfill', REF, FROM, IDS, CLI_SHA], /Confirmation must be CHANNEX_MESSAGE_BACKFILL:<plan sha256>/],
      [['channex-message-backfill', REF, FROM, IDS, go(CLI_SHA)], /run channex-message-backfill-plan first/],
    ]) {
      const result = run(args);
      assert.equal(result.status, 2, `${JSON.stringify(args)} ${result.stderr}`);
      assert.match(result.stderr, message);
      assert.equal(awsCalls(), '');
    }
    // The generic migration path never reaches the backfill CLI.
    assert.match(run(['pms:channex:message-backfill', join(root, 'none.json'), '0'.repeat(64), 'x']).stderr, /allow-list/);

    // No plan for an unreviewed image, while another one-off runs, or from a failed or apply-shaped dry run.
    state('digest', `sha256:${'0'.repeat(64)}`);
    assert.match(run(['channex-message-backfill-plan', REF, FROM, IDS]).stderr, /not a reviewed pair/);
    assert.doesNotMatch(awsCalls(), /register/);
    state('digest', DIGEST);
    for (const family of ['vayada-channex-handover-oneoff', 'vayada-workos-user-resync-oneoff', 'vayada-channex-message-backfill-oneoff']) {
      state('running', family);
      assert.match(run(['channex-message-backfill-plan', REF, FROM, IDS]).stderr, /still running/);
      assert.doesNotMatch(awsCalls(), /register/);
    }
    rmSync(join(root, 'running'));
    for (const [lines, exit] of [
      [['{"status":"START"}', '{"status":"REFUSED","code":"connection_not_ready"}'], '64'],
      [['{"status":"START"}', planLine()], '1'],
      [['{"status":"START"}', planLine({ applied: true })], '0'],
      [['{"status":"START"}', planLine(), planLine()], '0'],
    ]) {
      cliLines(lines);
      state('exit', exit);
      assert.match(run(['channex-message-backfill-plan', REF, FROM, IDS]).stderr, /no plan recorded/);
      assert.equal(existsSync(recordFile), false);
    }
    state('exit', '0');

    // The plan: the CLI's own dry run on the running reviewed image, runtime login and Channex key only.
    const planned = plan();
    const firstGo = planSha();
    assert.notEqual(firstGo, CLI_SHA);
    assert.match(planned.stdout, new RegExp(`Run after the go: channex-message-backfill ${REF} ${FROM} ${IDS} CHANNEX_MESSAGE_BACKFILL:${firstGo}`));
    const [planDefinition] = definitions();
    assert.equal(planDefinition.family, 'vayada-channex-message-backfill-oneoff');
    assert.equal(planDefinition.taskRoleArn, undefined);
    const [planContainer] = planDefinition.containerDefinitions;
    assert.equal(planContainer.image, `269416271598.dkr.ecr.eu-west-1.amazonaws.com/vayada-next-api@${DIGEST}`);
    assert.deepEqual([...planContainer.entryPoint, ...planContainer.command], ['node', '--input-type=module', '--eval', dispatcher, 'pms']);
    assert.deepEqual(planContainer.secrets.map((x) => `${x.name}=${x.valueFrom.split(':parameter')[1]}`),
      ['TARGET_DATABASE_URL=/vayada/prod/target-database-runtime-url', 'CHANNEX_API_KEY=/vayada/prod/channex-api-key']);
    const planEnv = Object.fromEntries(planContainer.environment.map((e) => [e.name, e.value]));
    assert.equal(planEnv.LEGACY_MIGRATION_COMMAND, 'pms:channex:message-backfill');
    assert.equal(planEnv.CHANNEX_API_BASE_URL, 'https://app.channex.io');
    assert.deepEqual(JSON.parse(planEnv.LEGACY_MIGRATION_ARGS), ARGS);
    assert.equal(planEnv.LEGACY_MIGRATION_FILES, undefined);
    assert.equal(planContainer.logConfiguration.options['awslogs-stream-prefix'], 'channex-message-backfill');
    const record = JSON.parse(readFileSync(recordFile, 'utf8'));
    assert.deepEqual([record.approvalRef, record.departingFrom, record.cliPlanSha256, record.cliPlan],
      [REF, FROM, CLI_SHA, { totals: { threadsToCreate: 96, messagesToInsert: 263 } }]);
    assert.equal(statSync(recordFile).mode & 0o777, 0o600);

    // The go must name that plan and its arguments; anything the plan bound needs a new go.
    assert.match(run(['channex-message-backfill', REF, FROM, IDS, go(CLI_SHA)]).stderr, /names another plan/);
    assert.match(run(['channex-message-backfill', 'VAY-2606', FROM, IDS, go(firstGo)]).stderr, /names another plan/);
    assert.match(run(['channex-message-backfill', REF, '2026-12-08', IDS, go(firstGo)]).stderr, /names another plan/);
    assert.match(run(['channex-message-backfill', REF, FROM, TIGA, go(firstGo)]).stderr, /names another plan/);
    assert.equal(awsCalls(), '');
    const drift = (change, undo) => {
      change();
      const result = run(['channex-message-backfill', REF, FROM, IDS, go(firstGo)]);
      undo();
      assert.equal(result.status, 2, result.stderr);
      assert.match(result.stderr, /plan changed since the go/);
      assert.doesNotMatch(awsCalls(), /register/);
    };
    drift(() => state('digest', OTHER_DIGEST), () => state('digest', DIGEST));
    drift(() => state('network', '{"awsvpcConfiguration":{"subnets":["subnet-2"]}}'), () => state('network', '{"awsvpcConfiguration":{"subnets":["subnet-1"]}}'));
    const runnerText = readFileSync(script, 'utf8');
    drift(() => writeFileSync(script, `${runnerText}\n# edited\n`), () => writeFileSync(script, runnerText));
    // The same hotels in another order are the same plan.
    plan();
    assert.equal(planSha(), firstGo);
    cliLines(['{"status":"START"}', planLine()]);
    assert.equal(run(['channex-message-backfill-plan', REF, FROM, `${AETHER},${TIGA}`]).status, 0);
    assert.equal(planSha(), firstGo);

    // A refusal, a non-zero exit, an unapplied report, a missing marker or one for another plan writes no result.
    for (const [lines, exit, status] of [
      [['{"status":"START"}', '{"status":"REFUSED","code":"plan_changed"}'], '64', 64],
      [['{"status":"START"}', progressLine, applyLine(), marker()], '1', 1],
      [['{"status":"START"}', applyLine({ applied: false }), marker()], '0', 1],
      [['{"status":"START"}', progressLine, applyLine()], '0', 1],
      [['{"status":"START"}', applyLine(), marker('c'.repeat(64))], '0', 1],
    ]) {
      cliLines(lines);
      state('exit', exit);
      const result = run(['channex-message-backfill', REF, FROM, IDS, go(firstGo)]);
      assert.equal(result.status, status, result.stderr);
      assert.match(result.stderr, /did not complete; no result written/);
      assert.equal(existsSync(resultFile), false);
    }
    state('exit', '0');
    // After an apply ran, the plan it applied stays: a new plan needs a new folder.
    const replan = run(['channex-message-backfill-plan', REF, FROM, IDS]);
    assert.equal(replan.status, 2, replan.stderr);
    assert.match(replan.stderr, /apply already ran from this evidence folder/);
    assert.equal(awsCalls(), '');
    assert.equal(planSha(), firstGo);

    // The apply passes --apply <CLI plan sha> and keeps the result; the folder then refuses another apply.
    cliLines(['{"status":"START"}', progressLine, progressLine, applyLine(), marker()]);
    const applied = run(['channex-message-backfill', REF, FROM, IDS, go(firstGo)]);
    assert.equal(applied.status, 0, applied.stderr);
    const applyContainer = definitions()[0].containerDefinitions[0];
    const applyEnv = Object.fromEntries(applyContainer.environment.map((e) => [e.name, e.value]));
    assert.deepEqual(JSON.parse(applyEnv.LEGACY_MIGRATION_ARGS), [...ARGS, '--apply', CLI_SHA]);
    assert.deepEqual(applyContainer.secrets.map((x) => x.name), ['TARGET_DATABASE_URL', 'CHANNEX_API_KEY']);
    assert.match(awsCalls(), /ecs register-task-definition\necs run-task\n[\s\S]*ecs deregister-task-definition\necs delete-task-definitions\n$/);
    const result = JSON.parse(readFileSync(resultFile, 'utf8'));
    assert.deepEqual([result.result, result.goPlanSha256, result.marker], [{ threadsCreated: 96, messagesInserted: 263 }, firstGo, marker()]);
    const again = run(['channex-message-backfill', REF, FROM, IDS, go(firstGo)]);
    assert.equal(again.status, 2);
    assert.match(again.stderr, /already exists; use a new evidence folder/);
    assert.equal(awsCalls(), '');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
