import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { copyFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';

const infra = (name) => new URL(`../infra/${name}`, import.meta.url);
const read = (name) => readFileSync(infra(name), 'utf8');
const KALIMA = 'www.kalimalombok.com';

// Evaluates the switch offline with a few stand-in load-balancer rules: no providers or state.
const evaluate = (switchedOff, hosts) => {
  const dir = mkdtempSync(join(tmpdir(), 'legacy-switch-off-'));
  try {
    copyFileSync(infra('legacy_switch_off.tf'), join(dir, 'legacy_switch_off.tf'));
    writeFileSync(join(dir, 'stand-in.tf'), `locals {
      legacy_booking_custom_domain_hosts = ${JSON.stringify(hosts)}
      listener_rules = {
        old-page = { priority = 50, host = "*.booking.vayada.com", target_group = "booking-frontend" }
        old-admin = { priority = 10, host = "admin.booking.vayada.com", target_group = "booking-admin" }
        old-pms = { priority = 40, host = "pms.vayada.com", target_group = "pms-frontend" }
        old-api = { priority = 20, host = "booking-api.vayada.com", target_group = "booking-backend" }
        old-pms-api = { priority = 30, host = "pms-api.vayada.com", target_group = "pms-backend" }
        new-api = { priority = 48, host = "next-api.vayada.com", target_group = "next-target-backend" }
        redirect = { priority = 15, host = "admin.vayada.com", redirect = { host = "next-admin.vayada.com", path = "/" } }
      }
    }\n`);
    const result = spawnSync('terraform', ['console', '-no-color', `-var=legacy_system_switched_off=${switchedOff}`], {
      cwd: dir,
      input: 'jsonencode({ closed = local.legacy_closed_listener_rules, kalima = local.legacy_kalima_redirect_rules })\n',
      encoding: 'utf8',
    });
    assert.equal(result.error, undefined, 'terraform must be on PATH');
    assert.equal(result.status, 0, result.stderr);
    return JSON.parse(JSON.parse(result.stdout.trim()));
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
};

test('while the old system is on, no rule changes', () => {
  assert.deepEqual(evaluate(false, [KALIMA]), { closed: {}, kalima: {} });
});

test('switched off, every old address answers 503 and no new or redirected address does', () => {
  const { closed } = evaluate(true, ['www.nonalodge.com']);
  assert.deepEqual(Object.keys(closed).sort(), ['old-admin', 'old-api', 'old-page', 'old-pms', 'old-pms-api']);
  for (const [name, response] of Object.entries(closed)) {
    assert.equal(response.status_code, '503', name);
    assert.ok(response.message_body.length <= 1024, `${name}: the load balancer allows 1024 characters`);
  }
  assert.match(closed['old-page'].message_body, /contact the property directly/);
});

test("switched off, Kalima's old addresses go to its new page, ahead of every old rule", () => {
  const rule = (hosts) => evaluate(true, hosts).kalima['legacy-kalima-to-new-page'];
  assert.deepEqual(rule(['www.nonalodge.com', KALIMA]), {
    priority: 47,
    hosts: ['kalimahotellombok.booking.vayada.com', KALIMA],
    redirect: { host: 'kalima-hotel-lombok.next-booking.vayada.com', path: '/' },
  });
  // Once the domain has moved (VAY-2616) it must serve the new page itself, or guests would loop.
  assert.deepEqual(rule(['www.nonalodge.com']).hosts, ['kalimahotellombok.booking.vayada.com']);
  assert.match(read('alb.tf'), /^    local\.legacy_kalima_redirect_rules,$/m);
});

test('the five services are exactly the old ones in ecs.tf', () => {
  const base = read('ecs.tf').match(/\n  base_services = \{([\s\S]*?)\n  \}\n/)[1];
  const old = [...base.matchAll(/^    ([a-z-]+) = \{$/gm)].map((m) => m[1]).sort();
  const block = read('legacy_switch_off.tf').match(/legacy_service_closed_responses = \{([\s\S]*?)\n  \}/)[1];
  assert.deepEqual([...block.matchAll(/^    ([a-z-]+)\s+=/gm)].map((m) => m[1]).sort(), old);
  assert.equal(old.length, 5);
});
