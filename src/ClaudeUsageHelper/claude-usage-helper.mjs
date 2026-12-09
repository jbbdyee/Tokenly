// SDK usage bridge. The app's build route and refresh gate decide when account access is allowed.
// stdout is one minimal JSON object on success; never print SDK errors or raw responses.
import { mkdtempSync, readFileSync, realpathSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
export const EXIT = { unavailable: 20, unexpectedMessage: 21, failed: 22, incompatible: 23,
                      authentication: 24, permission: 25, rateLimited: 26, network: 27 };
const NETWORK_CODES = new Set(['ENOTFOUND', 'EAI_AGAIN', 'ECONNRESET', 'ECONNREFUSED', 'ECONNABORTED',
  'ETIMEDOUT', 'ENETUNREACH', 'ENETDOWN', 'EHOSTUNREACH', 'EHOSTDOWN', 'EPIPE', 'ENOTCONN',
  'UND_ERR_SOCKET', 'UND_ERR_CONNECT_TIMEOUT', 'UND_ERR_HEADERS_TIMEOUT', 'UND_ERR_BODY_TIMEOUT',
  'UND_ERR_CLOSED']);
const NETWORK_NAMES = new Set(['APIConnectionError', 'APIConnectionTimeoutError', 'FetchError',
  'ConnectTimeoutError', 'HeadersTimeoutError', 'SocketError']);
const MAX_RETRY_AFTER = 6 * 3600;

function numericStatus(error) {
  return [error?.status, error?.statusCode, error?.response?.status]
    .find((value) => typeof value === 'number');
}

// Walks the error and its `cause` chain (fetch wraps the socket error) without reading message bodies.
function causes(error) {
  const chain = [];
  for (let current = error, depth = 0; current && typeof current === 'object' && depth < 5;
       current = current.cause, depth += 1) chain.push(current);
  return chain;
}

function isNetworkFailure(error) {
  return causes(error).some((item) => NETWORK_CODES.has(item.code) || NETWORK_NAMES.has(item.name) ||
    item.message === 'timeout' ||
    (item.name === 'TypeError' && typeof item.message === 'string' && /^fetch failed$/i.test(item.message)));
}

// Maps a thrown error to an exit code. Account, permission, rate-limit and model-activity outcomes are
// decided before any network check, so a wrapped connection error can never hide them.
export function classifyFailure(error, { messageSeen = false } = {}) {
  if (messageSeen) return EXIT.unexpectedMessage;
  if (error?.message === 'incompatible_sdk') return EXIT.incompatible;
  if (['ERR_MODULE_NOT_FOUND', 'ENOENT'].includes(error?.code)) return EXIT.unavailable;
  const status = numericStatus(error);
  if (status === 401) return EXIT.authentication;
  if (status === 403) return EXIT.permission;
  if (status === 429) return EXIT.rateLimited;
  if (status === 408 || (typeof status === 'number' && status >= 500 && status <= 599)) return EXIT.network;
  if (typeof status === 'number') return EXIT.failed;
  return isNetworkFailure(error) ? EXIT.network : EXIT.failed;
}

function header(headers, name) {
  if (!headers) return undefined;
  if (typeof headers.get === 'function') return headers.get(name) ?? undefined;
  const key = Object.keys(headers).find((candidate) => candidate.toLowerCase() === name);
  return key === undefined ? undefined : headers[key];
}

// Reads only the Retry-After header (seconds or HTTP date) and returns whole seconds within 0...6 h.
export function retryAfterSeconds(error, now = Date.now()) {
  const raw = header(error?.headers, 'retry-after') ?? header(error?.response?.headers, 'retry-after');
  if (typeof raw !== 'string' && typeof raw !== 'number') return undefined;
  const text = String(raw).trim();
  if (text.length === 0 || text.length > 64) return undefined;
  let seconds;
  if (/^\d+$/.test(text)) seconds = Number(text);
  else {
    const date = Date.parse(text);
    if (Number.isNaN(date)) return undefined;
    seconds = Math.ceil((date - now) / 1000);
  }
  if (!Number.isFinite(seconds)) return undefined;
  return Math.min(Math.max(seconds, 0), MAX_RETRY_AFTER);
}

const WINDOW_KEYS = ['five_hour', 'seven_day', 'seven_day_opus', 'seven_day_sonnet'];
const MAX_GRANTS = 10;
const isObject = (value) => !!value && typeof value === 'object' && !Array.isArray(value);
const shortText = (value, max = 64) =>
  typeof value === 'string' && value.length <= max && !/[\u0000-\u001f\u007f]/.test(value) ? value : null;
const finite = (value) => typeof value === 'number' && Number.isFinite(value) ? value : null;
const count = (value) => Number.isInteger(value) && value >= 0 && value <= 1000 ? value : null;
const flag = (value) => typeof value === 'boolean' ? value : null;

function safeWindow(window) {
  if (window === null) return null;
  if (!isObject(window)) return undefined;
  return { utilization: finite(window.utilization), resets_at: shortText(window.resets_at) };
}

// Plan extra usage: on/off and the percentage only. Money amounts are left out because the response
// does not state their unit (minor units or display value), and Tokenly never guesses a figure.
function safeExtraUsage(value) {
  if (value === null) return null;
  if (!isObject(value)) return undefined;
  return { is_enabled: flag(value.is_enabled), utilization: finite(value.utilization) };
}

// Limit-reset grants (`cedar_ember`, shown as "제한 초기화" in the Claude app). Undocumented: the CLI
// passes the usage endpoint's body through the SDK. Read-only; ids are dropped so nothing can be claimed.
function safeResetGrants(value) {
  if (value === null) return null;
  if (!isObject(value)) return undefined;
  const grants = Array.isArray(value.grants) ? value.grants.filter(isObject).slice(0, MAX_GRANTS)
    .map((grant) => ({
      label: shortText(grant.label), resets_total: count(grant.resets_total),
      resets_left: count(grant.resets_left), starts_at: shortText(grant.starts_at),
      ends_at: shortText(grant.ends_at), usable_now: flag(grant.usable_now), paused: flag(grant.paused),
    })).filter((grant) => grant.resets_left !== null) : null;
  return { eligible: flag(value.eligible), at_limit: flag(value.at_limit), grants,
           weekly_resets_at: shortText(value.weekly_resets_at), cooldown_until: shortText(value.cooldown_until) };
}

// Session-limit reset offer (`juniper_tide`). Undocumented like `cedar_ember`; read-only.
function safeSessionReset(value) {
  if (value === null) return null;
  if (!isObject(value)) return undefined;
  return { eligible: flag(value.eligible), available: flag(value.available),
           next_available_at: shortText(value.next_available_at),
           weekly_resets_at: shortText(value.weekly_resets_at), resets_per_week: count(value.resets_per_week) };
}

/// Reduces the SDK usage response to the allow-listed fields Tokenly displays. A key missing from the
/// response stays missing (the CLI did not report it); a null stays null (reported as none).
export function sanitizeUsage(response) {
  const limits = response.rate_limits;
  if (!isObject(limits)) return { rate_limits_available: response.rate_limits_available, rate_limits: null };
  const entries = [];
  for (const key of WINDOW_KEYS) if (key in limits) entries.push([key, safeWindow(limits[key])]);
  if ('extra_usage' in limits) entries.push(['extra_usage', safeExtraUsage(limits.extra_usage)]);
  if ('cedar_ember' in limits) entries.push(['cedar_ember', safeResetGrants(limits.cedar_ember)]);
  if ('juniper_tide' in limits) entries.push(['juniper_tide', safeSessionReset(limits.juniper_tide)]);
  return {
    rate_limits_available: response.rate_limits_available,
    rate_limits: Object.fromEntries(entries.filter(([, value]) => value !== undefined)),
  };
}

async function main() {
  let session;
  let timer;
  let workDir;
  let messageSeen = false;
  try {
    const cliPath = process.argv[2];
    if (!cliPath?.startsWith('/')) { process.exitCode = EXIT.unavailable; }
    else {
      const sdkManifest = JSON.parse(readFileSync(
        new URL('./node_modules/@anthropic-ai/claude-agent-sdk/package.json', import.meta.url), 'utf8'));
      if (sdkManifest.version !== '0.3.169') throw new Error('incompatible_sdk');
      const { query } = await import('@anthropic-ai/claude-agent-sdk');
      if (typeof query !== 'function') throw new Error('incompatible_sdk');
      const childEnv = { ...process.env, CLAUDE_CODE_SAFE_MODE: '1', CLAUDE_CODE_MAX_RETRIES: '0' };
      for (const key of ['CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC', 'ANTHROPIC_API_KEY',
                         'ANTHROPIC_AUTH_TOKEN', 'CLAUDE_CODE_OAUTH_TOKEN', 'ANTHROPIC_BASE_URL']) delete childEnv[key];
      async function* noMessages() { await new Promise(() => {}); }
      // The CLI lists every file under its working directory when a session starts. Tokenly is started
      // with "/" as its working directory, so without this each query walked the whole disk with ripgrep
      // (about 6 s of CPU per minute on the developer Mac). An empty folder of its own keeps that walk empty.
      workDir = mkdtempSync(join(tmpdir(), 'tokenly-claude-usage-'));
      session = query({ prompt: noMessages(), options: {
        pathToClaudeCodeExecutable: cliPath, cwd: workDir,
        env: childEnv, settingSources: [], strictMcpConfig: true,
        persistSession: false, tools: [], promptSuggestions: false,
      } });
      const observed = (async () => {
        try {
          for await (const message of session) {
            if (message.type === 'assistant' || message.type === 'user') {
              messageSeen = true;
              session.close();
              break;
            }
          }
        } catch { /* Session closed; never print SDK messages. */ }
      })();
      const deadline = new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error('timeout')), 25000);
      });
      await Promise.race([session.initializationResult(), deadline]);
      if (typeof session.usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET !== 'function') {
        throw new Error('incompatible_sdk');
      }
      const response = await Promise.race([
        session.usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET(), deadline,
      ]);
      if (messageSeen || (typeof response?.session?.total_cost_usd === 'number' &&
                          response.session.total_cost_usd > 0)) {
        process.exitCode = EXIT.unexpectedMessage;
      } else if (typeof response?.rate_limits_available !== 'boolean' ||
                 !('rate_limits' in response)) {
        process.exitCode = EXIT.incompatible;
      } else {
        process.stdout.write(JSON.stringify(sanitizeUsage(response)) + '\n');
      }
      session.close();
      await Promise.race([observed, new Promise((resolve) => setTimeout(resolve, 100))]);
    }
  } catch (error) {
    // Inspect only status numbers, error codes/names and the Retry-After header; never print SDK error
    // text or a response body. The SDK's actual error shape is not yet verified against a real failure.
    process.exitCode = classifyFailure(error, { messageSeen });
    if (process.exitCode === EXIT.rateLimited) {
      const retryAfter = retryAfterSeconds(error);
      if (retryAfter !== undefined) process.stdout.write(JSON.stringify({ retry_after_seconds: retryAfter }) + '\n');
    }
  } finally {
    if (timer) clearTimeout(timer);
    session?.close();
    if (workDir) { try { rmSync(workDir, { recursive: true, force: true }); } catch {} }
  }
}

// Runs only as the bundled entry point; tests import the classifiers without starting a session.
const entry = process.argv[1];
let isEntry = false;
try { isEntry = !!entry && realpathSync(entry) === realpathSync(fileURLToPath(import.meta.url)); } catch {}
if (isEntry) await main();
