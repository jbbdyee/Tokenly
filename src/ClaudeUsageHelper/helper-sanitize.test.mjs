import assert from 'node:assert/strict';
import test from 'node:test';
import { sanitizeUsage } from './claude-usage-helper.mjs';

test('keeps only allow-listed windows and fields', () => {
  const out = sanitizeUsage({
    rate_limits_available: true,
    session: { total_cost_usd: 0 },
    rate_limits: {
      five_hour: { utilization: 12.5, resets_at: '2026-12-03T05:30:00Z', used_dollars: 3, locked_reason: 'x' },
      seven_day: { utilization: 49, resets_at: null },
      seven_day_opus: null,
      seven_day_sonnet: { utilization: 'high', resets_at: 42 },
      seven_day_oauth_apps: { utilization: 1, resets_at: null },
      spend: { used: { amount_minor: 0 } },
      promo_credits: null,
    },
  });
  assert.deepEqual(out, {
    rate_limits_available: true,
    rate_limits: {
      five_hour: { utilization: 12.5, resets_at: '2026-12-03T05:30:00Z' },
      seven_day: { utilization: 49, resets_at: null },
      seven_day_opus: null,
      seven_day_sonnet: { utilization: null, resets_at: null },
    },
  });
});

test('extra usage keeps on/off and percentage, never money amounts', () => {
  const out = sanitizeUsage({ rate_limits_available: true, rate_limits: {
    extra_usage: { is_enabled: true, monthly_limit: 5000, used_credits: 1234, utilization: 24.68,
                   currency: 'USD', decimal_places: 2 },
  } });
  assert.deepEqual(out.rate_limits.extra_usage, { is_enabled: true, utilization: 24.68 });
});

test('a missing reset key stays missing and a null reset key stays null', () => {
  const missing = sanitizeUsage({ rate_limits_available: true, rate_limits: { five_hour: null } });
  assert.equal('cedar_ember' in missing.rate_limits, false);
  assert.equal('juniper_tide' in missing.rate_limits, false);
  const none = sanitizeUsage({ rate_limits_available: true,
                               rate_limits: { cedar_ember: null, juniper_tide: null } });
  assert.deepEqual(none.rate_limits, { cedar_ember: null, juniper_tide: null });
});

test('reset grants drop ids and unknown fields, cap the list and reject unsafe text', () => {
  const grant = (index) => ({
    id: `grant_${index}`, label: index === 0 ? 'Welcome\nreset' : 'Thanks', resets_total: 2,
    resets_left: 1, starts_at: null, ends_at: '2026-12-10T00:00:00Z', usable_now: true,
    paused: false, clears: ['five_hour'], percent_used: { five_hour: 90 }, blocking: [],
  });
  const out = sanitizeUsage({ rate_limits_available: true, rate_limits: {
    cedar_ember: { eligible: true, at_limit: false, next_grant_id: 'grant_1',
                   grants: [...Array.from({ length: 12 }, (_, index) => grant(index)), { resets_left: -1 }, 'x'],
                   weekly_resets_at: '2026-12-06T02:00:00Z', cooldown_until: null,
                   event_props: { tier: 'claude_pro' } },
  } });
  const ember = out.rate_limits.cedar_ember;
  assert.equal(ember.grants.length, 10);
  assert.deepEqual(ember.grants[0], { label: null, resets_total: 2, resets_left: 1, starts_at: null,
    ends_at: '2026-12-10T00:00:00Z', usable_now: true, paused: false });
  assert.equal(ember.grants[1].label, 'Thanks');
  assert.equal('next_grant_id' in ember, false);
  assert.equal('event_props' in ember, false);
  assert.equal(JSON.stringify(out).includes('grant_'), false);
});

test('session reset offer keeps availability and dates only', () => {
  const out = sanitizeUsage({ rate_limits_available: true, rate_limits: {
    juniper_tide: { eligible: true, available: false, arm: 'reset', in_experiment: true,
                    next_available_at: '2026-12-08T01:00:00Z', weekly_resets_at: null, resets_per_week: 1,
                    event_props: { tier: 'claude_pro' } },
  } });
  assert.deepEqual(out.rate_limits.juniper_tide, { eligible: true, available: false,
    next_available_at: '2026-12-08T01:00:00Z', weekly_resets_at: null, resets_per_week: 1 });
});

test('non-object containers are reported as no data', () => {
  assert.deepEqual(sanitizeUsage({ rate_limits_available: true, rate_limits: null }),
                   { rate_limits_available: true, rate_limits: null });
  assert.deepEqual(sanitizeUsage({ rate_limits_available: false, rate_limits: [] }),
                   { rate_limits_available: false, rate_limits: null });
});
