// The shared client when its original server exits on its own (a crash, a kill): the exit is noticed and logged, the
// next call starts a fresh server and tells the model the kernel was reset, turns of the exited server are dropped
// rather than retried forever, and repeated exits stop restarting.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createCuaClient, UPSTREAM_EXITED_RESTART_TEXT } from '../client.mjs';

const fixture = fileURLToPath(new URL('./app-update-fixture.mjs', import.meta.url));
const text = result => result.content.filter(item => item.type === 'text').map(item => item.text).join('\n');

function readRecords(path) {
  try {
    return readFileSync(path, 'utf8').split('\n').filter(Boolean).map(line => JSON.parse(line));
  } catch (error) {
    if (error.code === 'ENOENT') return [];
    throw error;
  }
}

function workspace() {
  const directory = mkdtempSync(join(tmpdir(), 'lcu-upstream-exit-'));
  const logPath = join(directory, 'fixture.jsonl');
  return {
    directory,
    logPath,
    starts: () => readRecords(logPath).filter(entry => entry.type === 'start').map(entry => entry.pid),
    calls: (name, code) => readRecords(logPath).filter(entry => entry.type === 'call' && entry.name === name &&
      (code === undefined || entry.args?.code === code)),
    failStart() { writeFileSync(join(directory, 'fail-start'), ''); },
    remove() { rmSync(directory, { recursive: true, force: true }); },
  };
}

function captureLog() {
  const events = [];
  return { events, path: undefined, event(type, fields) { events.push({ event: type, ...fields }); } };
}

function sharedClient(space, { log = captureLog(), ...options } = {}) {
  return createCuaClient({
    command: [process.execPath, fixture],
    env: { PATH: process.env.PATH ?? '/usr/bin:/bin', HOME: space.directory, LCU_FIXTURE_LOG: space.logPath,
      LCU_FIXTURE_FAIL_START: join(space.directory, 'fail-start') },
    // No app build: only an exit can restart these servers.
    appBuild: () => undefined,
    log,
    ...options,
  });
}

const turn = { sessionId: 'session-exit', turnId: 'turn-exit' };
const crash = bridge => bridge.call('js', { code: 'crash' }, turn).then(() => assert.fail('the crash call resolved'),
  error => error);
const named = (log, name) => log.events.filter(entry => entry.event === name);

test('an original server that exits mid-call is restarted by the next call, which reports the reset once', async () => {
  const space = workspace();
  const log = captureLog();
  const bridge = sharedClient(space, { log });
  try {
    await bridge.connect();
    assert.equal(text(await bridge.call('js', { code: 'a' }, turn)), `${space.starts()[0]}:a`);
    // The call in flight fails with the transport's error, saying what happened and with the last stderr lines.
    const error = await crash(bridge);
    assert.match(error.message, /Connection closed/);
    assert.match(error.message, /exited during this call; LCU starts a fresh one at the next call/);
    assert.match(error.message, /fixture: original server crashed/);
    const exits = named(log, 'upstream_exit');
    assert.equal(exits.length, 1);
    assert.equal(exits[0].generation, 1);
    assert.equal(exits[0].pid, space.starts()[0]);
    assert.equal(exits[0].has_stderr, true);
    assert.equal(typeof exits[0].uptime_ms, 'number');
    assert.equal(JSON.stringify(log.events).includes('original server crashed'), false, 'no stderr text is logged');

    // The next js call starts a fresh server and returns the reset notice instead of running.
    const notice = await bridge.call('js', { code: 'b' }, turn);
    assert.equal(notice.isError, true);
    assert.equal(text(notice), UPSTREAM_EXITED_RESTART_TEXT);
    assert.match(text(notice), /exited unexpectedly.*restarted computer use.*kernel reset.*rerun your request/);
    assert.equal(space.calls('js', 'b').length, 0, 'never retried or run');
    assert.equal(space.calls('js', 'crash').length, 1, 'the crashing call is not retried');
    const starts = space.starts();
    assert.equal(starts.length, 2);
    assert.notEqual(starts[0], starts[1]);

    // The call after that runs on the fresh server, under a fresh upstream turn id, as after js_reset.
    assert.equal(text(await bridge.call('js', { code: 'c' }, turn)), `${starts[1]}:c`);
    assert.notEqual(space.calls('js', 'c')[0].turn, turn.turnId);
    await bridge.turnEnded(turn);
    assert.equal(space.calls('turn_ended').length, 1);

    assert.deepEqual(named(log, 'upstream_close').map(entry => entry.cause), ['upstream_exited']);
    assert.deepEqual(named(log, 'upstream_restart_start').map(entry => entry.cause), ['upstream_exited']);
    const restarted = named(log, 'upstream_restart');
    assert.equal(restarted.length, 1);
    assert.equal(restarted[0].cause, 'upstream_exited');
    assert.equal(restarted[0].outcome, 'ok');
  } finally {
    await bridge.close();
    space.remove();
  }
  // Closing the client is not an exit.
  assert.equal(named(log, 'upstream_exit').length, 1);
});

test('a turn end for an exited server is dropped, not retried, and the next call recovers', async () => {
  const space = workspace();
  const log = captureLog();
  const bridge = sharedClient(space, { log });
  try {
    await bridge.connect();
    await bridge.call('js', { code: 'a' }, turn);
    await crash(bridge);
    // Its hooks went with the server: nothing to end, and no error that would keep the turn pending.
    assert.equal(await bridge.turnEnded({ ...turn, event: 'Stop' }), undefined);
    assert.equal(await bridge.turnEnded({ ...turn, event: 'Interrupt' }), undefined);
    assert.equal(space.calls('turn_ended').length, 0);
    const dropped = named(log, 'turn_end');
    assert.equal(dropped.length, 2);
    assert.deepEqual(dropped.map(entry => [entry.outcome, entry.cause]),
      [['dropped', 'upstream_exited'], ['dropped', 'upstream_exited']]);
    assert.equal(space.starts().length, 1, 'a turn end alone starts no server');

    const next = { sessionId: turn.sessionId, turnId: 'turn-next' };
    assert.equal(text(await bridge.call('js', { code: 'b' }, next)), UPSTREAM_EXITED_RESTART_TEXT);
    assert.equal(text(await bridge.call('js', { code: 'c' }, next)), `${space.starts()[1]}:c`);
  } finally {
    await bridge.close();
    space.remove();
  }
});

test('js_reset after an exit runs on the fresh server and concurrent js calls share one restart', async () => {
  const space = workspace();
  const bridge = sharedClient(space);
  try {
    await bridge.connect();
    await crash(bridge);
    assert.equal(text(await bridge.call('js_reset', {}, turn)), 'js_reset');
    assert.equal(space.starts().length, 2);
    assert.equal(space.calls('js_reset').length, 1);
    assert.equal(text(await bridge.call('js', { code: 'a' }, turn)), `${space.starts()[1]}:a`);

    await crash(bridge);
    const results = await Promise.all([1, 2, 3].map(n => bridge.call('js', { code: `p${n}` }, turn)));
    for (const result of results) assert.equal(text(result), UPSTREAM_EXITED_RESTART_TEXT);
    assert.equal(space.starts().length, 3, 'one restart for all of them');
    assert.equal(text(await bridge.call('js', { code: 'b' }, turn)), `${space.starts()[2]}:b`);
  } finally {
    await bridge.close();
    space.remove();
  }
});

test('repeated exits stop restarting within the window and resume once it frees a slot', async () => {
  const space = workspace();
  const log = captureLog();
  let clock = 1_000_000;
  const bridge = sharedClient(space, { log, exitRestartLimit: 2, exitRestartWindowMs: 60_000, now: () => clock });
  try {
    await bridge.connect();
    for (let round = 0; round < 2; round++) {
      await crash(bridge);
      assert.equal(text(await bridge.call('js', { code: `r${round}` }, turn)), UPSTREAM_EXITED_RESTART_TEXT);
      clock += 1_000;
    }
    await crash(bridge);
    const limited = await bridge.call('js', { code: 'limited' }, turn);
    assert.equal(limited.isError, true);
    assert.match(text(limited), /exited 3 times within 1 minute, so LCU stopped restarting it.*Restart the LCU MCP server/);
    // js_reset and turn ends get no restart either; the refusal is logged once.
    assert.equal(text(await bridge.call('js_reset', {}, turn)), text(limited));
    assert.equal(await bridge.turnEnded(turn), undefined);
    assert.equal(space.starts().length, 3);
    const refusals = named(log, 'upstream_restart').filter(entry => entry.outcome === 'limited');
    assert.equal(refusals.length, 1);
    assert.equal(refusals[0].restarts, 2);

    // Once the oldest restart leaves the window, the next call restarts again.
    clock += 60_000;
    assert.equal(text(await bridge.call('js', { code: 'again' }, turn)), UPSTREAM_EXITED_RESTART_TEXT);
    assert.equal(text(await bridge.call('js', { code: 'works' }, turn)), `${space.starts()[3]}:works`);
  } finally {
    await bridge.close();
    space.remove();
  }
});

test('a restart after an exit that cannot start a fresh server says so for later calls', async () => {
  const space = workspace();
  const log = captureLog();
  const bridge = sharedClient(space, { log });
  try {
    await bridge.connect();
    await crash(bridge);
    space.failStart();
    const failed = await bridge.call('js', { code: 'a' }, turn);
    assert.equal(failed.isError, true);
    assert.match(text(failed), /^The original computer-use server exited unexpectedly, and LCU could not restart computer use/);
    assert.equal(text(await bridge.call('js', { code: 'b' }, turn)), text(failed));
    assert.ok(named(log, 'upstream_restart').some(entry => entry.cause === 'upstream_exited' && entry.outcome === 'error'));
  } finally {
    await bridge.close();
    space.remove();
  }
});
