import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { readdirSync, readFileSync, realpathSync, rmSync, statSync } from 'node:fs';
import { createConnection } from 'node:net';
import { homedir, tmpdir } from 'node:os';
import { join } from 'node:path';
import { StringDecoder } from 'node:string_decoder';
import { pathToFileURL } from 'node:url';

/** The Devin hook events LCU registers, with the LCU turn end each ending event means. */
export const HOOK_EVENTS = {
  SessionStart: null,
  UserPromptSubmit: null,
  PreToolUse: null,
  PostCompaction: null,
  PostCompact: null,
  Stop: 'Stop',
  SessionEnd: 'Interrupt',
};
/** Seconds Devin gives each hook (`timeout` in config.json); Stop aligns with Devin's 45 s bounded-hook cap. */
export const HOOK_TIMEOUTS = {
  SessionStart: 10,
  UserPromptSubmit: 30,
  PreToolUse: 10,
  PostCompaction: 10,
  PostCompact: 10,
  Stop: 45,
  SessionEnd: 10,
};
const HOOK_ANCESTORS = 3;
const APPROVAL_REASON = 'Devin could not show the approval prompt';
/** Longest socket directory: macOS Unix sockets fit in 104 bytes, and the filename takes up to 24. */
const MAX_DIRECTORY_BYTES = 78;
const READY_WAIT_MS = 4_000;
const SESSION_START_BIND_BUDGET_MS = 600;
const PRE_TOOL_BIND_BUDGET_MS = 4_000;
const LARGE_GUIDE_MIN_BYTES = 8_192;
const COMPACT_OUTPUT_MAX_BYTES = 8_192;
/** Devin matches LCU's tools with this regex in the registered PreToolUse hook. */
export const DEVIN_TOOL_MATCHER = '^mcp__lcu__(js|js_reset)$';

const asError = (error) => (error instanceof Error ? error.message : String(error));

function isMainEntry(importMetaUrl) {
  if (!process.argv[1]) return false;
  try {
    return importMetaUrl === pathToFileURL(realpathSync(process.argv[1])).href;
  } catch {
    return false;
  }
}

/** The private directory of relay sockets: `LCU_DEVIN_CONTROL_DIR` (tests), else LCU's state or temporary one. */
export function controlDirectory({
  env = process.env, home = env.HOME || homedir(), temporary = env.TMPDIR || tmpdir(), uid = process.getuid?.(),
} = {}) {
  if (env.LCU_DEVIN_CONTROL_DIR) return env.LCU_DEVIN_CONTROL_DIR;
  const state = join(env.XDG_STATE_HOME || join(home, '.local', 'state'), 'lcu', 'devin');
  return Buffer.byteLength(state) <= MAX_DIRECTORY_BYTES ? state : join(temporary, `lcu-devin-${uid}`);
}

/**
 * Whether a relay with `relayTraceparent` (string or null/empty) owns a hook with `hookTraceparent`.
 * - When the relay has a `DEVIN_TRACEPARENT` (CLI in-process/daemon), only a hook with the exact same
 *   traceparent matches.
 * - When the relay has no `DEVIN_TRACEPARENT` (direct `devin acp` / Devin Desktop / legacy), only a hook
 *   that also has no traceparent matches; the hook side additionally verifies no second untraceparented relay
 *   shares the same host process.
 */
export function ownsHook(relayTraceparent, hookTraceparent) {
  const relayId = typeof relayTraceparent === 'string' && relayTraceparent ? relayTraceparent : null;
  const hookId = typeof hookTraceparent === 'string' && hookTraceparent ? hookTraceparent : null;
  if (relayId) return hookId === relayId;
  return hookId === null;
}

/**
 * Build the session context injected through Devin's `additionalContext` channel from the live connected
 * original server: exact original `initialize` instructions plus the live original `js`/`js_reset` descriptors
 * so Devin can call `mcp_call_tool` on `lcu` immediately without spending an extra `mcp_list_tools` turn.
 */
export function buildSessionContext(client) {
  const instructions = client.instructions;
  if (!instructions) return '';
  let tools = [];
  try {
    tools = client.publicTools() ?? [];
  } catch {
    tools = [];
  }
  if (!tools.length) return instructions;
  const descriptors = tools.map(tool => JSON.stringify({
    name: tool.name,
    description: tool.description,
    inputSchema: tool.inputSchema,
  }, null, 2)).join('\n\n');
  return `${instructions}\n\n` +
    'LCU MCP server `lcu` tools (live descriptors from the local runtime; invoke directly via `mcp_call_tool` with `server_name: "lcu"` without needing `mcp_list_tools` first):\n\n' +
    descriptors;
}

/**
 * Devin truncates MCP tool results over its overflow threshold to a temporary file, keeping only the head inline.
 * On the first `js` call after connect or `js_reset`, the original runtime prepends a ~20 KB guide block before the
 * actual `js` output, hiding compact output in the overflow file and forcing extra `read` turns. When a first-call
 * result has a large leading text block followed by compact output, move the compact output ahead of the guide
 * without dropping or altering any original content.
 */
export function promoteCompactFirstJsOutput(result) {
  if (!result || result.isError || !Array.isArray(result.content) || result.content.length < 2) return result;
  const [first, ...rest] = result.content;
  if (first?.type !== 'text' || typeof first.text !== 'string') return result;
  if (Buffer.byteLength(first.text) < LARGE_GUIDE_MIN_BYTES) return result;
  let restTextBytes = 0;
  for (const block of rest) {
    if (block?.type === 'text' && typeof block.text === 'string') {
      restTextBytes += Buffer.byteLength(block.text);
      if (restTextBytes > COMPACT_OUTPUT_MAX_BYTES) return result;
    }
  }
  return { ...result, content: [...rest, first] };
}

/**
 * Run the relay on stdio. `createClient` (tests) replaces createCuaClient. Devin accepts the original tool
 * schemas, including top-level combinators, so the public descriptors pass through unchanged. The relay strips
 * only the ChatGPT-desktop-specific `::browser-complete` task-completion section, which Devin cannot act on.
 */
export async function runDevinRelay({ env = process.env, directory = controlDirectory({ env }), ...options } = {}) {
  const { elicitThroughClient, runHookRelay } = await import('./hook-relay.mjs');
  const { APP_UPDATED_RESTART_TEXT, UPSTREAM_EXITED_RESTART_TEXT } = await import('./client.mjs');
  const traceparent = typeof env.DEVIN_TRACEPARENT === 'string' && env.DEVIN_TRACEPARENT ? env.DEVIN_TRACEPARENT : null;
  return runHookRelay({
    ...options, env, directory, name: 'devin', host: 'Devin', approvalReason: APPROVAL_REASON,
    stripBrowserComplete: true, listenEarly: true,
    harness: (relay) => {
      const { client, sessions, stateOf, finish, scheduleFinish, isReady, waitReady } = relay;
      let current;
      let currentPrompt;
      let currentTurnId;
      let currentTurnEnded = false;
      let expectFirstJsGuide = true;

      async function instructionsFor(state) {
        if (state.told) return {};
        if (!isReady()) {
          const ready = await waitReady(READY_WAIT_MS);
          if (!ready || state.told) return {};
        }
        const context = buildSessionContext(client);
        if (!context) return {};
        state.told = true;
        return { additional_context: context };
      }

      function useSession(sessionId) {
        if (current === sessionId) return;
        const previous = current;
        current = sessionId;
        currentPrompt = undefined;
        currentTurnId = undefined;
        currentTurnEnded = false;
        if (previous && sessions.has(previous)) scheduleFinish(previous, 'Interrupt');
      }

      async function onHook(payload = {}) {
        const { event, sessionId, promptId, traceparent: hookTraceparent, subagent } = payload;
        if (event === '__probe') {
          return { unscoped: traceparent === null };
        }
        if (event === '__ambiguous') {
          if (traceparent !== null) return {};
          current = undefined;
          currentPrompt = undefined;
          currentTurnId = undefined;
          currentTurnEnded = false;
          await Promise.allSettled([...sessions.keys()].map(id => finish(id, 'Interrupt')));
          return {};
        }
        if (!ownsHook(traceparent, hookTraceparent)) {
          return {};
        }
        if (!Object.hasOwn(HOOK_EVENTS, event) || typeof sessionId !== 'string' || !sessionId) {
          throw new Error('Expected a Devin hook event and session id');
        }
        if (event === 'SessionStart') {
          useSession(sessionId);
          return instructionsFor(stateOf(sessionId));
        }
        if (event === 'UserPromptSubmit') {
          if (typeof promptId !== 'string' || !promptId) throw new Error('Expected a Devin prompt id');
          useSession(sessionId);
          const state = stateOf(sessionId);
          if (state.active && state.active.turnId !== promptId) {
            scheduleFinish(sessionId, state.active.calls > 0 ? 'Interrupt' : 'Stop');
          }
          currentPrompt = promptId;
          currentTurnId = promptId;
          currentTurnEnded = false;
          return instructionsFor(state);
        }
        if (event === 'PostCompaction' || event === 'PostCompact') {
          // Devin does not accept additionalContext on compaction hooks.
          if (current === sessionId && sessions.has(sessionId)) sessions.get(sessionId).told = false;
          return {};
        }
        if (event === 'PreToolUse') {
          if (typeof promptId !== 'string' || !promptId) return {};
          useSession(sessionId);
          if (promptId !== currentPrompt) {
            currentPrompt = promptId;
            currentTurnId = promptId;
            currentTurnEnded = false;
          } else if (currentTurnEnded || currentTurnId === undefined) {
            currentTurnId = currentTurnEnded ? `${promptId}:continuation:${randomUUID()}` : promptId;
            currentTurnEnded = false;
          }
          return {};
        }
        if (event === 'Stop') {
          if (subagent) return {};
          if (current !== sessionId) return {};
          if (promptId && currentPrompt && promptId !== currentPrompt) return {};
          const state = sessions.get(sessionId);
          const endingTurnId = state?.active?.turnId ?? state?.pending?.turnId;
          currentTurnId = undefined;
          if (endingTurnId) {
            currentTurnEnded = true;
          }
          if (state) await finish(sessionId, 'Stop');
          return {};
        }
        if (current === sessionId) {
          currentPrompt = undefined;
          currentTurnId = undefined;
          currentTurnEnded = false;
        }
        if (sessions.has(sessionId)) await finish(sessionId, 'Interrupt');
        return {};
      }

      return {
        onHook: async (payload) => {
          const result = await onHook(payload);
          if (payload?.event === '__probe' || payload?.event === '__ambiguous') return result;
          return ownsHook(traceparent, payload?.traceparent) ? { ...result, lcu_owned: true } : result;
        },
        sessionOf: () => {
          if (current === undefined) {
            throw new Error("LCU has not received this session's Devin prompt hook, so it cannot safely start computer use; try the prompt again");
          }
          return current;
        },
        turnIdOf: () => {
          if (!currentTurnId) {
            throw new Error("LCU has not received this prompt's Devin turn hook, so it cannot safely start computer use; try the prompt again");
          }
          return currentTurnId;
        },
        onCallEnd: async (sessionId, { turn, aborted } = {}) => {
          if (!aborted) return;
          const state = sessions.get(sessionId);
          if (!state || state.active !== turn) return;
          if (current === sessionId && currentTurnId === turn.turnId) {
            currentTurnEnded = true;
            currentTurnId = undefined;
          }
          await finish(sessionId, 'Interrupt').catch(() => {});
        },
        onElicitation: (params, extra) => elicitThroughClient(relay, params, extra),
        formatResult: (_sessionId, tool, result) => {
          if (tool === 'js_reset') {
            expectFirstJsGuide = true;
            return result;
          }
          // After an app update, or after the original server exited on its own, the shared client restarts it, and
          // the fresh server's first js call leads with the guide again.
          if (tool === 'js' && result?.isError && [APP_UPDATED_RESTART_TEXT, UPSTREAM_EXITED_RESTART_TEXT]
            .includes(result.content?.[0]?.text)) {
            expectFirstJsGuide = true;
            return result;
          }
          if (tool === 'js' && expectFirstJsGuide && !result?.isError) {
            const first = result?.content?.[0];
            if (first?.type === 'text' && typeof first.text === 'string' &&
                Buffer.byteLength(first.text) >= LARGE_GUIDE_MIN_BYTES) {
              expectFirstJsGuide = false;
              return promoteCompactFirstJsOutput(result);
            }
          }
          return result;
        },
      };
    },
  });
}

function parentOf(pid) {
  try {
    const parent = Number(execFileSync('/bin/ps', ['-o', 'ppid=', '-p', String(pid)],
      { encoding: 'utf8', timeout: 5_000, stdio: ['ignore', 'pipe', 'ignore'] }).trim());
    return Number.isInteger(parent) && parent > 1 ? parent : undefined;
  } catch {
    return undefined;
  }
}

function askSocket(socketPath, request, timeoutMs) {
  return new Promise((resolve, reject) => {
    let buffer = '';
    const decoder = new StringDecoder('utf8');
    const socket = createConnection(socketPath);
    const timer = setTimeout(() => { socket.destroy(); reject(new Error('timed out')); }, timeoutMs);
    const done = (error, value) => {
      clearTimeout(timer);
      socket.destroy();
      if (error) reject(error); else resolve(value);
    };
    socket.on('error', error => done(error));
    socket.on('connect', () => socket.write(`${JSON.stringify(request)}\n`));
    socket.on('data', chunk => {
      buffer += decoder.write(chunk);
      const newline = buffer.indexOf('\n');
      if (newline < 0) return;
      try {
        const response = JSON.parse(buffer.slice(0, newline));
        if (response?.ok) done(undefined, response.result ?? {});
        else done(new Error(typeof response?.error === 'string' ? response.error : 'relay refused the hook'));
      } catch (error) {
        done(error);
      }
    });
    socket.on('end', () => done(new Error('relay closed the connection')));
  });
}

async function deliverToRelays(payload, { directory, ancestors, timeoutMs, cachedPids }) {
  let names;
  try {
    if (!statSync(directory).isDirectory()) return [];
    names = readdirSync(directory);
  } catch {
    return [];
  }
  if (!names.some(name => name.endsWith('.sock'))) return [];

  const getPidAt = (depth) => {
    while (cachedPids.length <= depth) {
      const prev = cachedPids.at(-1);
      if (!prev) break;
      const next = parentOf(prev);
      if (!next) break;
      cachedPids.push(next);
    }
    return cachedPids[depth];
  };

  for (let depth = 0; depth < ancestors; depth++) {
    const pid = getPidAt(depth);
    if (!pid) break;
    const sockets = names.filter(name => name.startsWith(`${pid}-`) && name.endsWith('.sock'))
      .map(name => join(directory, name));
    if (!sockets.length) continue;

    let targets = sockets;
    if (!payload.traceparent && sockets.length > 1) {
      const unscoped = [];
      const unknown = [];
      let anyLive = false;
      await Promise.all(sockets.map(async socketPath => {
        try {
          const info = await askSocket(socketPath, { event: '__probe' }, Math.min(timeoutMs, 1_000));
          anyLive = true;
          if (info?.unscoped === true) unscoped.push(socketPath);
        } catch (error) {
          if (['ECONNREFUSED', 'ENOENT'].includes(error?.code)) rmSync(socketPath, { force: true });
          else {
            anyLive = true;
            unknown.push(socketPath);
          }
        }
      }));
      if (!anyLive) continue;
      if (unscoped.length > 1 || unknown.length > 0) {
        await Promise.all([
          ...unscoped.map(socketPath => askSocket(socketPath, { event: '__ambiguous' }, timeoutMs).catch(() => {})),
          ...unknown.map(socketPath => askSocket(socketPath, { event: '__ambiguous' }, Math.min(timeoutMs, 2_000)).catch(() => {})),
        ]);
        return [{ lcu_ambiguous: true }];
      }
      if (unscoped.length === 0) return [];
      targets = unscoped;
    }

    const results = [];
    let reached = false;
    await Promise.all(targets.map(async socketPath => {
      try {
        results.push(await askSocket(socketPath, payload, timeoutMs));
        reached = true;
      } catch (error) {
        if (['ECONNREFUSED', 'ENOENT'].includes(error?.code)) rmSync(socketPath, { force: true });
        else reached = true;
      }
    }));
    if (reached) return results;
  }
  return [];
}

/**
 * Devin command hook: tell the relay of the Devin process that runs this hook about the event, and print
 * `additionalContext` for SessionStart/UserPromptSubmit when the relay returns original instructions. The hook
 * never blocks or fails Devin: malformed input and relay problems exit 0 silently.
 */
export async function runDevinHook({
  stdin = readFileSync(0, 'utf8'), env = process.env, directory = controlDirectory({ env }),
  parent = process.ppid, write = text => process.stdout.write(text),
} = {}) {
  let input;
  try {
    input = JSON.parse(stdin);
  } catch {
    return;
  }
  const event = input?.hook_event_name;
  if (!Object.hasOwn(HOOK_EVENTS, event) || typeof input.session_id !== 'string' || !input.session_id) return;
  const subagent = Boolean(
    (typeof input.agent_id === 'string' && input.agent_id) ||
    (typeof input.subagent_type === 'string' && input.subagent_type) ||
    (typeof input.subagentType === 'string' && input.subagentType)
  );
  const payload = {
    event,
    sessionId: input.session_id,
    ...(typeof input.prompt_id === 'string' && input.prompt_id ? { promptId: input.prompt_id } : {}),
    ...(typeof env.DEVIN_TRACEPARENT === 'string' && env.DEVIN_TRACEPARENT
      ? { traceparent: env.DEVIN_TRACEPARENT } : {}),
    ...(subagent ? { subagent: true } : {}),
  };
  const cachedPids = Number.isInteger(parent) && parent > 1 ? [parent] : [];
  const hookBudgetMs = Math.max(1_000, (HOOK_TIMEOUTS[event] - 2) * 1_000);
  const deliver = (timeoutMs) => deliverToRelays(payload, {
    directory, ancestors: HOOK_ANCESTORS, timeoutMs, cachedPids,
  });

  let results;
  if (event === 'PreToolUse' || event === 'SessionStart') {
    // Devin starts MCP servers concurrently with SessionStart and lazily on PreToolUse.
    const budget = event === 'PreToolUse' ? PRE_TOOL_BIND_BUDGET_MS : SESSION_START_BIND_BUDGET_MS;
    const deadline = Date.now() + budget;
    const callTimeout = () => (event === 'PreToolUse'
      ? Math.min(1_000, Math.max(200, deadline - Date.now()))
      : hookBudgetMs);
    results = await deliver(callTimeout());
    let delay = 40;
    while (!results.some(result => result.lcu_owned === true || result.lcu_ambiguous === true)) {
      const remaining = deadline - Date.now();
      if (remaining <= 0) break;
      await new Promise(resolve => setTimeout(resolve, Math.min(delay, remaining)));
      delay = Math.min(delay + 40, 200);
      results = await deliver(callTimeout());
    }
  } else {
    results = await deliver(hookBudgetMs);
  }

  const contexts = [...new Set(results.map(result => result.additional_context)
    .filter(context => typeof context === 'string' && context))];
  if ((event === 'SessionStart' || event === 'UserPromptSubmit') && contexts.length) {
    write(JSON.stringify({ hookSpecificOutput: { hookEventName: event, additionalContext: contexts.join('\n\n') } }));
  }
}

async function main() {
  const argv = process.argv.slice(2);
  if (argv.length === 1 && argv[0] === '--hook') {
    await runDevinHook().catch(() => {});
    return;
  }
  if (!argv.length) throw new Error('Usage: devin.mjs ORIGINAL_MCP_COMMAND [ARG ...] | devin.mjs --hook');
  let relay;
  let closing = false;
  const shutdown = () => {
    closing = true;
    if (relay) relay.close().finally(() => process.exit(0));
  };
  // Handle termination and hangup, not SIGINT: Ctrl-C cancels a Devin turn rather than killing the MCP server.
  for (const signal of ['SIGTERM', 'SIGHUP']) process.once(signal, shutdown);
  relay = await runDevinRelay({ command: argv, cwd: process.cwd() });
  if (closing) {
    await relay.close();
    process.exit(0);
  }
}

if (isMainEntry(import.meta.url)) {
  main().catch(error => {
    console.error('Devin MCP relay failed:', asError(error));
    process.exitCode = 1;
  });
}
