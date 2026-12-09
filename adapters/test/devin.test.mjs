import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import { ElicitRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import { INSTRUCTIONS_HEADER, UNSHOWN_ANSWER_MS } from '../hook-relay.mjs';
import { ownsHook, promoteCompactFirstJsOutput } from '../devin.mjs';
import { isolatedEnv } from './isolated-env.mjs';
import { releaseTree } from './release-tree.mjs';

const relay = fileURLToPath(new URL('../devin.mjs', import.meta.url));
const relayUrl = new URL('../devin.mjs', import.meta.url).href;
const hookRelayUrl = new URL('../hook-relay.mjs', import.meta.url).href;
const fixture = name => fileURLToPath(new URL(name, import.meta.url));
const unix = { skip: process.platform === 'win32' && 'Devin lifecycle sockets are Unix-only' };

function host(t) {
  const home = mkdtempSync(join(tmpdir(), 'lcu-devin-'));
  const env = isolatedEnv(home, { LCU_DIAGNOSTIC_LOG: '0', LCU_DEVIN_CONTROL_DIR: join(home, 'sock'),
    LCU_FIXTURE_LOG: join(home, 'calls') });
  const clients = [];
  t.after(async () => {
    await Promise.all(clients.map(c => c.close()));
    rmSync(home, { recursive: true, force: true });
  });
  return {
    env,
    async open({ trace = 'trace-a', file = './mcp-fixture.mjs', command, onElicit, env: extra = {} } = {}) {
      const client = new Client({ name: 'devin-test', version: '1' },
        { capabilities: onElicit ? { elicitation: { form: {} } } : {} });
      if (onElicit) client.setRequestHandler(ElicitRequestSchema, onElicit);
      const childEnv = { ...env, ...extra };
      if (trace) childEnv.DEVIN_TRACEPARENT = trace;
      else delete childEnv.DEVIN_TRACEPARENT;
      await client.connect(new StdioClientTransport({ command: process.execPath, stderr: 'pipe',
        args: command ? [relay, ...command] : [relay, process.execPath, fixture(file)], env: childEnv }));
      clients.push(client);
      return client;
    },
    hook(event, sessionId, promptId, { trace = 'trace-a', input = {} } = {}) {
      const hookEnv = { ...env };
      if (trace) hookEnv.DEVIN_TRACEPARENT = trace;
      else delete hookEnv.DEVIN_TRACEPARENT;
      const result = spawnSync(process.execPath, [relay, '--hook'], {
        env: hookEnv, encoding: 'utf8', timeout: 15000,
        input: JSON.stringify({ hook_event_name: event, session_id: sessionId, prompt_id: promptId, ...input }),
      });
      assert.equal(result.status, 0, result.stderr);
      return result.stdout;
    },
    records: () => !existsSync(join(home, 'calls')) ? [] : readFileSync(join(home, 'calls'), 'utf8').trim().split('\n').map(JSON.parse),
  };
}

function stopChild(child) {
  return new Promise(resolve => {
    if (child.exitCode !== null || child.signalCode !== null) return resolve();
    child.once('exit', () => resolve());
    child.stdin.end();
    child.kill('SIGTERM');
  });
}

function waitStderr(child, token) {
  return new Promise((resolve, reject) => {
    let seen = '';
    child.once('error', reject);
    child.once('exit', (code, signal) => reject(new Error(`child exited early (${code ?? signal}): ${seen}`)));
    child.stderr.on('data', chunk => {
      seen += String(chunk);
      if (seen.includes(token)) resolve();
    });
  });
}

const js = (client, code) => client.callTool({ name: 'js', arguments: { code } });
const ended = h => h.records().filter(row => row.name === 'turn_ended').map(({ args }) => [args.session_id, args.turn_id, args.hook_event_name]);
const turnsOf = h => h.records().filter(row => row.name === 'js')
  .map(row => [row.meta['x-codex-turn-metadata'].session_id, row.meta['x-codex-turn-metadata'].turn_id]);

test('ownsHook matches identical traceparents and separates traced from untraceparented modes', () => {
  assert.equal(ownsHook('trace-a', 'trace-a'), true);
  assert.equal(ownsHook('trace-a', 'trace-b'), false);
  assert.equal(ownsHook('trace-a', ''), false);
  assert.equal(ownsHook('trace-a', undefined), false);
  assert.equal(ownsHook(null, null), true);
  assert.equal(ownsHook(null, ''), true);
  assert.equal(ownsHook(null, 'trace-a'), false);
});

test('promoteCompactFirstJsOutput puts compact output ahead of a large leading guide without altering content', () => {
  const guide = { type: 'text', text: 'G'.repeat(12_000) };
  const out = { type: 'text', text: 'APPS=42' };
  const img = { type: 'image', data: 'AAAA', mimeType: 'image/png' };
  const reordered = promoteCompactFirstJsOutput({ content: [guide, out, img] });
  assert.deepEqual(reordered.content, [out, img, guide]);

  const stateOut = { type: 'text', text: 'S'.repeat(5_000) };
  assert.deepEqual(promoteCompactFirstJsOutput({ content: [guide, stateOut] }).content, [stateOut, guide]);

  const bigOut = { type: 'text', text: 'X'.repeat(9_000) };
  const unchangedBig = promoteCompactFirstJsOutput({ content: [guide, bigOut] });
  assert.deepEqual(unchangedBig.content, [guide, bigOut]);

  const small = { content: [{ type: 'text', text: 'short' }, out] };
  assert.deepEqual(promoteCompactFirstJsOutput(small), small);
  const err = { isError: true, content: [guide, out] };
  assert.deepEqual(promoteCompactFirstJsOutput(err), err);
});

test('Devin injects instructions and live tool descriptors, keeps original schemas, uses prompt_id, and ends the turn', unix, async t => {
  const h = host(t);
  const c = await h.open();
  assert.match(c.getInstructions(), /^Original CUA initialization guide/);
  const start = h.hook('SessionStart', 'devin-session');
  const parsed = JSON.parse(start);
  assert.equal(parsed.hookSpecificOutput.hookEventName, 'SessionStart');
  assert.match(parsed.hookSpecificOutput.additionalContext, /^Original CUA initialization guide/);
  assert.match(parsed.hookSpecificOutput.additionalContext, /server_name: "lcu"/);
  assert.match(parsed.hookSpecificOutput.additionalContext, /"name": "js"/);
  assert.match(parsed.hookSpecificOutput.additionalContext, /"name": "js_reset"/);
  const submit = h.hook('UserPromptSubmit', 'devin-session', 'prompt-1');
  assert.equal(submit, '', 'instructions are injected once per session');
  assert.equal(h.hook('SessionStart', 'devin-session'), '', 'duplicate SessionStart keeps active prompt bound');
  const { tools } = await c.listTools();
  assert.deepEqual(tools.map(tool => tool.name), ['js', 'js_reset']);
  assert.equal(tools[0].description, 'Original JS description.');
  assert.equal((await js(c, 'work')).content[0].text, 'work');
  assert.deepEqual(turnsOf(h), [['devin-session', 'prompt-1']]);
  h.hook('Stop', 'devin-session', 'prompt-1');
  assert.deepEqual(ended(h), [['devin-session', 'prompt-1', 'Stop']]);
});

test('Devin refuses a tool call after SessionStart until a prompt turn is bound', unix, async t => {
  const h = host(t);
  const c = await h.open();
  h.hook('SessionStart', 's');
  await assert.rejects(js(c, 'too-early'), /has not received this prompt's Devin turn hook/);
  assert.equal(h.records().some(row => row.name === 'js'), false);
});

test('Devin direct ACP mode (no DEVIN_TRACEPARENT) works cleanly for a single session and fails closed on ambiguity', unix, async t => {
  const h = host(t);
  const single = await h.open({ trace: '' });
  const start = h.hook('SessionStart', 'acp-session', undefined, { trace: '' });
  assert.match(start, /Original CUA initialization guide/);
  h.hook('UserPromptSubmit', 'acp-session', 'acp-p1', { trace: '' });
  assert.equal((await js(single, 'acp-work')).content[0].text, 'acp-work');
  assert.deepEqual(turnsOf(h), [['acp-session', 'acp-p1']]);
  h.hook('Stop', 'acp-session', 'acp-p1', { trace: '' });
  assert.deepEqual(ended(h), [['acp-session', 'acp-p1', 'Stop']]);

  const second = await h.open({ trace: '' });
  assert.equal(h.hook('UserPromptSubmit', 'acp-session-2', 'acp-p2', { trace: '' }), '');
  await assert.rejects(js(second, 'never'), /has not received this session's Devin prompt hook/);
  await assert.rejects(js(single, 'never-either'), /has not received this session's Devin prompt hook/);
});

test('Devin untraceparented ambiguity before Stop interrupts open turns and clears bindings without affecting traced sessions', unix, async t => {
  const h = host(t);
  const first = await h.open({ trace: '' });
  const traced = await h.open({ trace: 'trace-healthy' });
  h.hook('UserPromptSubmit', 'acp-open', 'acp-p-open', { trace: '' });
  h.hook('UserPromptSubmit', 'traced-s', 'traced-p', { trace: 'trace-healthy' });
  assert.equal((await js(first, 'open-call')).content[0].text, 'open-call');
  assert.equal((await js(traced, 'traced-1')).content[0].text, 'traced-1');

  const second = await h.open({ trace: '' });
  assert.equal(h.hook('Stop', 'acp-open', 'acp-p-open', { trace: '' }), '');
  assert.deepEqual(ended(h), [['acp-open', 'acp-p-open', 'Interrupt']]);
  await assert.rejects(js(first, 'stale-first'), /has not received this session's Devin prompt hook/);
  await assert.rejects(js(second, 'stale-second'), /has not received this session's Devin prompt hook/);

  assert.equal((await js(traced, 'traced-2')).content[0].text, 'traced-2');
  h.hook('Stop', 'traced-s', 'traced-p', { trace: 'trace-healthy' });
  assert.deepEqual(ended(h), [
    ['acp-open', 'acp-p-open', 'Interrupt'],
    ['traced-s', 'traced-p', 'Stop'],
  ]);
});

test('Devin concurrent sessions are split by traceparent and mixed traced+untraced sessions stay isolated', unix, async t => {
  const h = host(t);
  const a = await h.open({ trace: 'trace-a' });
  const b = await h.open({ trace: 'trace-b' });
  const acp = await h.open({ trace: '' });
  const outA = h.hook('UserPromptSubmit', 'session-a', 'pa', { trace: 'trace-a' });
  const outB = h.hook('UserPromptSubmit', 'session-b', 'pb', { trace: 'trace-b' });
  const outAcp = h.hook('UserPromptSubmit', 'session-acp', 'pacp', { trace: '' });
  for (const out of [outA, outB, outAcp]) {
    assert.equal((out.match(/Original CUA initialization guide/g) ?? []).length, 1, out);
  }
  await Promise.all([js(a, 'a'), js(b, 'b'), js(acp, 'acp')]);
  assert.deepEqual(turnsOf(h).sort(), [['session-a', 'pa'], ['session-acp', 'pacp'], ['session-b', 'pb']]);
  h.hook('Stop', 'session-a', 'pa', { trace: 'trace-a' });
  h.hook('Stop', 'session-b', 'pb', { trace: 'trace-b' });
  h.hook('Stop', 'session-acp', 'pacp', { trace: '' });
  assert.deepEqual(ended(h), [
    ['session-a', 'pa', 'Stop'],
    ['session-b', 'pb', 'Stop'],
    ['session-acp', 'pacp', 'Stop'],
  ]);
});

test('Devin ignores foreign and untraceparented hooks without poisoning a healthy traced session', unix, async t => {
  const h = host(t);
  const c = await h.open({ trace: 'trace-a' });
  assert.equal(h.hook('UserPromptSubmit', 'foreign', 'fp', { trace: 'other-trace' }), '');
  assert.equal(h.hook('SessionStart', 'unscoped', undefined, { trace: '' }), '');
  await assert.rejects(js(c, 'never'), /has not received this session's Devin prompt hook/);
  h.hook('UserPromptSubmit', 'real-session', 'real-prompt', { trace: 'trace-a' });
  assert.equal((await js(c, 'ok')).content[0].text, 'ok');
  assert.deepEqual(turnsOf(h), [['real-session', 'real-prompt']]);
});

test('Devin PreToolUse late-binds a relay that missed UserPromptSubmit', unix, async t => {
  const h = host(t);
  const c = await h.open();
  h.hook('PreToolUse', 'late-session', 'late-prompt');
  const result = await js(c, 'late');
  assert.equal(result.content[0].text, `${INSTRUCTIONS_HEADER}\n\nOriginal CUA initialization guide.`);
  assert.deepEqual(turnsOf(h), [['late-session', 'late-prompt']]);
  h.hook('Stop', 'late-session', 'late-prompt');
  assert.deepEqual(ended(h), [['late-session', 'late-prompt', 'Stop']]);
});

test('Devin settles a completed prior turn at the next prompt, clears no-tool Stop, and ignores stale or subagent Stop', unix, async t => {
  const h = host(t);
  const c = await h.open();
  h.hook('UserPromptSubmit', 's', 'no-tool');
  h.hook('Stop', 's', 'no-tool');
  await assert.rejects(js(c, 'after-no-tool-stop'), /has not received this prompt's Devin turn hook/);

  h.hook('UserPromptSubmit', 's', 'first');
  await js(c, 'first');
  h.hook('Stop', 's', 'first', { input: { agent_id: 'sub-1' } });
  assert.deepEqual(ended(h), []);

  h.hook('UserPromptSubmit', 's', 'second');
  await js(c, 'second');
  h.hook('Stop', 's', 'first');
  assert.deepEqual(ended(h), [['s', 'first', 'Stop']]);
  assert.deepEqual(turnsOf(h), [['s', 'first'], ['s', 'second']]);
  h.hook('Stop', 's', 'second');
  assert.deepEqual(ended(h), [['s', 'first', 'Stop'], ['s', 'second', 'Stop']]);
});

test('Devin PostCompaction and PostCompact schedule instruction reinjection', unix, async t => {
  const h = host(t);
  const c = await h.open();
  h.hook('UserPromptSubmit', 's', 'p1');
  assert.equal((await js(c, 'before')).content[0].text, 'before');
  h.hook('PostCompaction', 's', 'p1');
  const result = await js(c, 'after-midturn');
  assert.equal(result.content[0].text, `${INSTRUCTIONS_HEADER}\n\nOriginal CUA initialization guide.`);
  h.hook('PostCompact', 's', 'p1');
  const nextPrompt = h.hook('UserPromptSubmit', 's', 'p2');
  assert.match(nextPrompt, /Original CUA initialization guide/);
});

test('Devin continuation after a blocked Stop gets a fresh upstream turn id', unix, async t => {
  const h = host(t);
  const c = await h.open();
  h.hook('UserPromptSubmit', 's', 'p');
  await js(c, 'first');
  h.hook('Stop', 's', 'p');
  h.hook('PreToolUse', 's', 'p');
  await js(c, 'continued');
  const turns = turnsOf(h);
  assert.equal(turns[0][0], 's');
  assert.equal(turns[0][1], 'p');
  assert.equal(turns[1][0], 's');
  assert.match(turns[1][1], /^p:continuation:/);
  h.hook('Stop', 's', 'p');
  assert.deepEqual(ended(h), [['s', 'p', 'Stop'], ['s', turns[1][1], 'Stop']]);
});

test('Devin immediately interrupts on aborted call (Ctrl-C) and issues a fresh id on continuation', unix, async t => {
  const h = host(t);
  const c = await h.open();
  h.hook('UserPromptSubmit', 's', 'p');
  const controller = new AbortController();
  const pending = c.callTool({ name: 'js', arguments: { code: 'sleep-10000' } }, undefined, { signal: controller.signal });
  setTimeout(() => controller.abort(), 100);
  await assert.rejects(pending);
  const deadline = Date.now() + 2000;
  while (ended(h).length === 0 && Date.now() < deadline) await new Promise(r => setTimeout(r, 25));
  assert.deepEqual(ended(h), [['s', 'p', 'Interrupt']]);
  h.hook('Stop', 's', 'p');
  assert.deepEqual(ended(h), [['s', 'p', 'Interrupt']]);
  h.hook('PreToolUse', 's', 'p');
  await js(c, 'after-abort');
  assert.match(turnsOf(h)[1][1], /^p:continuation:/);
});

test('Devin continuation uses a fresh id even when the first Stop cleanup fails', unix, async t => {
  const h = host(t);
  const c = await h.open();
  h.hook('UserPromptSubmit', 'fail-once-session', 'p');
  await js(c, 'first');
  h.hook('Stop', 'fail-once-session', 'p');
  // The fixture fails only the first turn_ended for this session, so one call so far means that Stop failed.
  assert.deepEqual(ended(h), [['fail-once-session', 'p', 'Stop']]);
  h.hook('PreToolUse', 'fail-once-session', 'p');
  await js(c, 'continued');
  // The failed end is retried for the same turn before the continuation runs under a fresh id.
  assert.deepEqual(h.records().map(row => row.name), ['js', 'turn_ended', 'turn_ended', 'js']);
  assert.deepEqual(ended(h), [['fail-once-session', 'p', 'Stop'], ['fail-once-session', 'p', 'Stop']]);
  const turns = turnsOf(h);
  assert.equal(turns[0][1], 'p');
  assert.match(turns[1][1], /^p:continuation:/);
});

test('Devin SessionEnd interrupts an unfinished turn and clears prompt bindings', unix, async t => {
  const h = host(t);
  const c = await h.open();
  h.hook('UserPromptSubmit', 's', 'p');
  await js(c, 'work');
  h.hook('SessionEnd', 's', 'p');
  assert.deepEqual(ended(h), [['s', 'p', 'Interrupt']]);
  await assert.rejects(js(c, 'after-end'), /has not received this prompt's Devin turn hook/);
});

test('Devin SessionStart waits for delayed upstream connect before delivering instructions', unix, async t => {
  const home = mkdtempSync(join(tmpdir(), 'lcu-devin-slow-'));
  const sockDir = join(home, 'sock');
  const script = `
    import { runDevinRelay } from ${JSON.stringify(relayUrl)};
    let connected = false;
    const relay = await runDevinRelay({
      env: process.env,
      directory: ${JSON.stringify(sockDir)},
      hostPid: process.ppid,
      command: ['fake'],
      createClient: () => ({
        async connect() {
          process.stderr.write('CONNECTING\\n');
          await new Promise(done => setTimeout(done, 250));
          connected = true;
        },
        get instructions() {
          if (!connected) throw new Error('LCU is not connected');
          return 'Delayed original guide.';
        },
        publicTools() {
          if (!connected) throw new Error('LCU is not connected');
          return [{ name: 'js', description: 'Run JS', inputSchema: { type: 'object' } }];
        },
        async close() {},
        async call() { return { content: [] }; },
        async turnEnded() {},
      }),
    });
    process.stdin.once('end', () => relay.close().finally(() => process.exit(0)));
  `;
  const child = spawn(process.execPath, ['--input-type=module', '-e', script], {
    env: { ...isolatedEnv(home), DEVIN_TRACEPARENT: 'slow-trace', LCU_DEVIN_CONTROL_DIR: sockDir },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  t.after(async () => {
    await stopChild(child);
    rmSync(home, { recursive: true, force: true });
  });
  await waitStderr(child, 'CONNECTING');
  const hook = spawnSync(process.execPath, [relay, '--hook'], {
    env: { ...isolatedEnv(home), DEVIN_TRACEPARENT: 'slow-trace', LCU_DEVIN_CONTROL_DIR: sockDir },
    encoding: 'utf8',
    timeout: 10000,
    input: JSON.stringify({ hook_event_name: 'SessionStart', session_id: 'slow-s' }),
  });
  assert.equal(hook.status, 0, hook.stderr);
  const ctx = JSON.parse(hook.stdout).hookSpecificOutput.additionalContext;
  assert.match(ctx, /Delayed original guide\./);
  assert.match(ctx, /"name": "js"/);
});

test('Devin SessionStart catches a relay whose socket opens slightly after the hook starts', unix, async t => {
  const home = mkdtempSync(join(tmpdir(), 'lcu-devin-race-'));
  const sockDir = join(home, 'sock');
  const script = `
    await import(${JSON.stringify(hookRelayUrl)});
    const { runDevinRelay } = await import(${JSON.stringify(relayUrl)});
    process.stderr.write('PRELOADED\\n');
    await new Promise(done => setTimeout(done, 120));
    const relay = await runDevinRelay({
      env: process.env,
      directory: ${JSON.stringify(sockDir)},
      hostPid: process.ppid,
      command: ['fake'],
      createClient: () => ({
        async connect() {},
        get instructions() { return 'Cold-start original guide.'; },
        publicTools() { return [{ name: 'js', description: 'Run JS', inputSchema: { type: 'object' } }]; },
        async close() {},
        async call() { return { content: [] }; },
        async turnEnded() {},
      }),
    });
    process.stdin.once('end', () => relay.close().finally(() => process.exit(0)));
  `;
  const child = spawn(process.execPath, ['--input-type=module', '-e', script], {
    env: { ...isolatedEnv(home), DEVIN_TRACEPARENT: 'race-trace', LCU_DEVIN_CONTROL_DIR: sockDir },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  t.after(async () => {
    await stopChild(child);
    rmSync(home, { recursive: true, force: true });
  });
  await waitStderr(child, 'PRELOADED');
  const hook = spawnSync(process.execPath, [relay, '--hook'], {
    env: { ...isolatedEnv(home), DEVIN_TRACEPARENT: 'race-trace', LCU_DEVIN_CONTROL_DIR: sockDir },
    encoding: 'utf8',
    timeout: 10000,
    input: JSON.stringify({ hook_event_name: 'SessionStart', session_id: 'race-s' }),
  });
  assert.equal(hook.status, 0, hook.stderr);
  const ctx = JSON.parse(hook.stdout).hookSpecificOutput.additionalContext;
  assert.match(ctx, /Cold-start original guide\./);
});

test('Devin preserves first-call guide promotion past errors, isolates non-abort throws, and guards SessionEnd/late aborts', unix, async t => {
  const home = mkdtempSync(join(tmpdir(), 'lcu-devin-edge-'));
  const sockDir = join(home, 'sock');
  const logPath = join(home, 'events.jsonl');
  const script = `
    import { appendFileSync } from 'node:fs';
    import { runDevinRelay } from ${JSON.stringify(relayUrl)};
    const record = (entry) => appendFileSync(${JSON.stringify(logPath)}, JSON.stringify(entry) + '\\n');
    const guide = { type: 'text', text: 'G'.repeat(12_000) };
    const relay = await runDevinRelay({
      env: process.env,
      directory: ${JSON.stringify(sockDir)},
      hostPid: process.ppid,
      command: ['fake'],
      createClient: () => ({
        async connect() {},
        get instructions() { return 'Guide.'; },
        publicTools() {
          return [
            { name: 'js', description: 'Run JS', inputSchema: { type: 'object' } },
            { name: 'js_reset', description: 'Reset', inputSchema: { type: 'object' } },
          ];
        },
        async close() {},
        async call(name, args, { sessionId, turnId, signal }) {
          record({ type: 'call', name, code: args.code, sessionId, turnId });
          if (args.code === 'throw-once') throw new Error('transient upstream failure');
          if (args.code === 'err-first') return { isError: true, content: [{ type: 'text', text: 'boom' }] };
          if (args.code === 'guide-call') return { content: [guide, { type: 'text', text: 'REAL_OUT' }] };
          if (args.code === 'late-abort') {
            await new Promise(resolve => {
              const timer = setTimeout(resolve, 5_000);
              signal?.addEventListener('abort', () => { clearTimeout(timer); setTimeout(resolve, 120); }, { once: true });
            });
            record({ type: 'late_abort_unwind', sessionId, turnId });
            throw new Error('aborted late');
          }
          return { content: [{ type: 'text', text: String(args.code ?? name) }] };
        },
        async turnEnded({ sessionId, turnId, event }) {
          if (sessionId === 'slow-end-session') {
            record({ type: 'turn_end_started', sessionId, turnId, event });
            await new Promise(r => setTimeout(r, 250));
          }
          record({ type: 'turn_ended', sessionId, turnId, event });
        },
      }),
    });
    process.stdin.once('end', () => relay.close().finally(() => process.exit(0)));
  `;
  const env = { ...isolatedEnv(home), DEVIN_TRACEPARENT: 'edge-trace', LCU_DEVIN_CONTROL_DIR: sockDir };
  const client = new Client({ name: 'devin-edge', version: '1' }, { capabilities: {} });
  t.after(async () => {
    await client.close();
    rmSync(home, { recursive: true, force: true });
  });
  await client.connect(new StdioClientTransport({
    command: process.execPath,
    args: ['--input-type=module', '-e', script],
    env,
    stderr: 'pipe',
  }));
  const hook = (event, sessionId, promptId) => {
    const res = spawnSync(process.execPath, [relay, '--hook'], {
      env, encoding: 'utf8', timeout: 10000,
      input: JSON.stringify({ hook_event_name: event, session_id: sessionId, prompt_id: promptId }),
    });
    assert.equal(res.status, 0, res.stderr);
  };
  const readEvents = () => {
    try {
      const text = readFileSync(logPath, 'utf8').trim();
      return text ? text.split('\n').map(JSON.parse) : [];
    } catch {
      return [];
    }
  };
  const waitForEvent = async (predicate, timeoutMs = 5_000) => {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const match = readEvents().find(predicate);
      if (match) return match;
      await new Promise(r => setTimeout(r, 10));
    }
    throw new Error('timed out waiting for recorded event');
  };

  hook('UserPromptSubmit', 's1', 'p1');
  await assert.rejects(js(client, 'throw-once'), /transient upstream failure/);
  const errRes = await js(client, 'err-first');
  assert.equal(errRes.isError, true);
  const promoted = await js(client, 'guide-call');
  assert.equal(promoted.content[0].text, 'REAL_OUT');
  assert.equal(promoted.content[1].text.length, 12_000);
  hook('Stop', 's1', 'p1');
  assert.deepEqual(
    readEvents().filter(e => e.type === 'turn_ended'),
    [{ type: 'turn_ended', sessionId: 's1', turnId: 'p1', event: 'Stop' }],
  );

  hook('UserPromptSubmit', 's1', 'p-abort');
  const controller = new AbortController();
  const slowCall = client.callTool({ name: 'js', arguments: { code: 'late-abort' } }, undefined, { signal: controller.signal });
  await waitForEvent(e => e.type === 'call' && e.code === 'late-abort');
  controller.abort();
  await assert.rejects(slowCall);
  hook('UserPromptSubmit', 's1', 'p-next');
  assert.equal((await js(client, 'after-next')).content[0].text, 'after-next');
  await waitForEvent(e => e.type === 'late_abort_unwind' && e.turnId === 'p-abort');
  await new Promise(r => setTimeout(r, 20));
  assert.equal((await js(client, 'still-alive')).content[0].text, 'still-alive');
  hook('Stop', 's1', 'p-next');
  const pNextEnds = readEvents().filter(e => e.type === 'turn_ended' && e.turnId === 'p-next');
  assert.deepEqual(pNextEnds, [{ type: 'turn_ended', sessionId: 's1', turnId: 'p-next', event: 'Stop' }]);

  hook('UserPromptSubmit', 'slow-end-session', 'p-slow');
  await js(client, 'work');
  const endProc = spawn(process.execPath, [relay, '--hook'], { env, stdio: ['pipe', 'pipe', 'pipe'] });
  endProc.stdin.end(JSON.stringify({ hook_event_name: 'SessionEnd', session_id: 'slow-end-session', prompt_id: 'p-slow' }));
  await waitForEvent(e => e.type === 'turn_end_started' && e.sessionId === 'slow-end-session');
  assert.equal(endProc.exitCode, null);
  await assert.rejects(js(client, 'too-late'), /has not received this prompt's Devin turn hook/);
  await new Promise(resolve => endProc.once('exit', resolve));
});

test('Devin promotes compact output past the guide again after an app-update restart', unix, async t => {
  const home = mkdtempSync(join(tmpdir(), 'lcu-devin-restart-'));
  const sockDir = join(home, 'sock');
  const clientUrl = new URL('../client.mjs', import.meta.url).href;
  const script = `
    import { APP_UPDATED_RESTART_TEXT } from ${JSON.stringify(clientUrl)};
    import { runDevinRelay } from ${JSON.stringify(relayUrl)};
    const guide = { type: 'text', text: 'G'.repeat(12_000) };
    const relay = await runDevinRelay({
      env: process.env,
      directory: ${JSON.stringify(sockDir)},
      hostPid: process.ppid,
      command: ['fake'],
      createClient: () => ({
        async connect() {},
        get instructions() { return 'Guide.'; },
        publicTools() { return [{ name: 'js', description: 'Run JS', inputSchema: { type: 'object' } }]; },
        async close() {},
        async call(name, args) {
          if (args.code === 'app-updated') return { isError: true, content: [{ type: 'text', text: APP_UPDATED_RESTART_TEXT }] };
          return { content: [guide, { type: 'text', text: 'OUT' }] };
        },
        async turnEnded() {},
      }),
    });
    process.stdin.once('end', () => relay.close().finally(() => process.exit(0)));
  `;
  const env = { ...isolatedEnv(home), DEVIN_TRACEPARENT: 'restart-trace', LCU_DEVIN_CONTROL_DIR: sockDir };
  const client = new Client({ name: 'devin-restart', version: '1' }, { capabilities: {} });
  t.after(async () => {
    await client.close();
    rmSync(home, { recursive: true, force: true });
  });
  await client.connect(new StdioClientTransport({
    command: process.execPath, args: ['--input-type=module', '-e', script], env, stderr: 'pipe',
  }));
  const res = spawnSync(process.execPath, [relay, '--hook'], {
    env, encoding: 'utf8', timeout: 10000,
    input: JSON.stringify({ hook_event_name: 'UserPromptSubmit', session_id: 's', prompt_id: 'p' }),
  });
  assert.equal(res.status, 0, res.stderr);
  const texts = result => result.content.map(item => item.text.length > 20 ? 'GUIDE' : item.text);
  assert.deepEqual(texts(await js(client, 'first')), ['OUT', 'GUIDE']);
  assert.deepEqual(texts(await js(client, 'second')), ['GUIDE', 'OUT']);
  const restarted = await js(client, 'app-updated');
  assert.equal(restarted.isError, true);
  assert.deepEqual(texts(await js(client, 'after-restart')), ['OUT', 'GUIDE']);
  assert.deepEqual(texts(await js(client, 'later')), ['GUIDE', 'OUT']);
});

test('Devin forwards a real native approval form, persists audio, and honors LCU_APPROVED_ORIGINS', unix, async t => {
  const h = host(t);
  let answer;
  let elicitCalls = 0;
  const c = await h.open({
    env: { LCU_APPROVED_ORIGINS: JSON.stringify(['http://127.0.0.1:8080']) },
    onElicit: async ({ params }) => {
      elicitCalls += 1;
      assert.deepEqual(params.requestedSchema.properties.choice.enum, ['once', 'session', 'always', 'decline']);
      await new Promise(resolve => setTimeout(resolve, UNSHOWN_ANSWER_MS + 50));
      return answer;
    },
  });
  h.hook('UserPromptSubmit', 's', 'p');
  answer = { action: 'accept', content: { choice: 'session' } };
  let result = await js(c, 'approval-native');
  assert.deepEqual(JSON.parse(result.content[0].text), { action: 'accept', content: {}, _meta: { persist: 'session' } });
  assert.equal(result.content.length, 1);
  answer = { action: 'decline' };
  result = await js(c, 'approval-native');
  assert.deepEqual(JSON.parse(result.content[0].text), { action: 'decline' });
  const beforeOrigin = elicitCalls;
  const originResult = await js(c, 'pi-origin-approval');
  assert.deepEqual(JSON.parse(originResult.content[0].text), { action: 'accept', content: {} });
  assert.equal(elicitCalls, beforeOrigin);
  const audioResult = await js(c, 'audio');
  assert.equal(audioResult.content[0].type, 'text');
  assert.match(audioResult.content[0].text, /audio\/wav/);
});

test('Devin unknown tool returns isError without ending the active turn', unix, async t => {
  const h = host(t);
  const c = await h.open();
  h.hook('UserPromptSubmit', 's', 'p1');
  const unknown = await c.callTool({ name: 'bogus', arguments: {} });
  assert.equal(unknown.isError, true);
  assert.equal((await js(c, 'ok-after')).content[0].text, 'ok-after');
  h.hook('Stop', 's', 'p1');
  assert.deepEqual(ended(h), [['s', 'p1', 'Stop']]);
});

test('Devin js_reset interrupts the active worker turn and keeps subsequent calls working', unix, async t => {
  const h = host(t);
  const c = await h.open();
  h.hook('UserPromptSubmit', 's', 'p1');
  await js(c, 'before-reset');
  await c.callTool({ name: 'js_reset', arguments: {} });
  await js(c, 'after-reset');
  h.hook('Stop', 's', 'p1');
  const turns = turnsOf(h);
  assert.equal(turns.length, 2);
  assert.equal(turns[0][1], 'p1');
  assert.notEqual(turns[1][1], 'p1', 'post-reset call gets a fresh upstream turn id');
  assert.deepEqual(ended(h), [
    ['s', 'p1', 'Interrupt'],
    ['s', turns[1][1], 'Stop'],
  ]);
});

test('Devin adds the manual approval hint when the form is not really shown', unix, async t => {
  const h = host(t);
  const instant = await h.open({ trace: 'instant', onElicit: () => ({ action: 'cancel' }) });
  const plain = await h.open({ trace: 'plain' });
  h.hook('UserPromptSubmit', 's', 'p', { trace: 'instant' });
  h.hook('UserPromptSubmit', 's', 'p', { trace: 'plain' });
  for (const c of [instant, plain]) {
    const result = await js(c, 'approval-native');
    assert.deepEqual(JSON.parse(result.content[0].text), { action: 'cancel' });
    assert.match(result.content.slice(1).map(block => block.text).join('\n'),
      /could not show the approval prompt\. Run `lcu apps allow dev\.lcu\.NativeFixture\.generated` yourself/);
  }
});

test('Devin applies the standard host guard: an agent host app is declined without asking the host', unix, async t => {
  const h = host(t);
  let asked = false;
  const c = await h.open({ onElicit: () => { asked = true; return { action: 'accept', content: { choice: 'session' } }; } });
  h.hook('UserPromptSubmit', 's', 'p');
  const result = await js(c, 'approval-native-host');
  assert.deepEqual(JSON.parse(result.content[0].text), { action: 'decline' });
  assert.equal(asked, false);
});

test('Devin strips the exact ChatGPT-only task-completion section but leaves the schema original', unix, async t => {
  const h = host(t);
  const section = 'Completion rule.\n\nEmit ::browser-complete{title="done"} before replying.';
  const { launcher, instructions } = releaseTree(join(h.env.HOME, 'tree'), { server: fixture('./mcp-fixture.mjs'), files: {
    'task-completion.md': `${section}\n`, 'task-completion-dot.md': 'Other ::browser-complete{title="dot"}\n',
  } });
  const c = await h.open({ command: [launcher], env: {
    LCU_FIXTURE_TASK_COMPLETION: join(instructions, 'task-completion.md'),
    LCU_FIXTURE_JS_ONE_OF: '1',
  } });
  const { tools } = await c.listTools();
  assert.equal(tools[0].description, 'Original JS description.');
  assert.ok(Array.isArray(tools[0].inputSchema.oneOf), 'Devin receives the original top-level oneOf schema');
});
