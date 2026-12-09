import assert from 'node:assert/strict';
import { test } from 'node:test';
import { parseJsonc, updateJsoncText } from '../../lcu/jsonc.mjs';

test('parseJsonc accepts comments, trailing commas, BOM, and __proto__ own properties while rejecting malformed input', () => {
  assert.deepEqual(parseJsonc(String.raw`// leading
{
  "url": "https://example.test//not-a-comment",
  "escaped": "\\\"",
  "nested": /* before object */ { "a": 1, },
  "list": [1, 2,],
} // trailing
`), { url: 'https://example.test//not-a-comment', escaped: '\\"', nested: { a: 1 }, list: [1, 2] });
  assert.deepEqual(parseJsonc(''), {});
  assert.deepEqual(parseJsonc('  \n\t'), {});
  assert.deepEqual(parseJsonc('// only a comment\n/* and a block */'), {});
  assert.deepEqual(parseJsonc('\uFEFF{"bom": true}'), { bom: true });
  assert.deepEqual(parseJsonc('// cr comment\r{"ok": true}'), { ok: true });
  const protoObj = parseJsonc('{"__proto__": {"safe": true}}');
  assert.equal(Object.hasOwn(protoObj, '__proto__'), true);
  assert.equal(Object.getPrototypeOf(protoObj), Object.prototype);
  assert.deepEqual(protoObj.__proto__, { safe: true });
  assert.throws(() => parseJsonc('{"x": 1 /* unterminated'), SyntaxError);
  assert.throws(() => parseJsonc('{"x": }'), SyntaxError);
  assert.throws(() => parseJsonc('[,]'), SyntaxError);
  assert.throws(() => parseJsonc('{,}'), SyntaxError);
  assert.throws(() => parseJsonc('[1,,]'), SyntaxError);
  assert.throws(() => parseJsonc('{"a": 1, "a": 2}'), SyntaxError);
  assert.throws(() => parseJsonc('{"a": 1} trailing'), SyntaxError);
});

test('updateJsoncText preserves comments, BOM, CRLF, trailing commas, and __proto__ across edits', () => {
  const before = `// top-level note
{
  // user preference note
  "theme_mode": "dark",
  "hooks": {
    // explains the foreign hook group
    "PreToolUse": [
      { "matcher": "exec", "hooks": [{ "type": "command", "command": "mine" }] }
    ]
  }
}
`;
  const value = parseJsonc(before);
  value.hooks.PreToolUse[0].hooks.push({ type: 'command', command: 'lcu' });
  value.hooks.Stop = [{ hooks: [{ type: 'command', command: 'lcu-stop' }] }];
  const after = updateJsoncText(before, value);
  for (const comment of ['// top-level note', '// user preference note', '// explains the foreign hook group']) {
    assert.ok(after.includes(comment), comment);
  }
  assert.deepEqual(parseJsonc(after), value);

  const crlf = '// header\r\n{\r\n  "a": 1\r\n}\r\n';
  const crlfAfter = updateJsoncText(crlf, { a: 1, b: 2 });
  assert.ok(crlfAfter.includes('\r\n'), crlfAfter);
  assert.equal(crlfAfter.replaceAll('\r\n', '').includes('\n'), false);
  assert.deepEqual(parseJsonc(crlfAfter), { a: 1, b: 2 });

  const bomComment = updateJsoncText('\uFEFF// header\n', { a: 1 });
  assert.ok(bomComment.startsWith('\uFEFF// header\n'), bomComment);
  assert.deepEqual(parseJsonc(bomComment), { a: 1 });

  const inlineComment = '{\n  "a": 1 // keep me\n}\n';
  const withB = updateJsoncText(inlineComment, { a: 1, b: 2 });
  assert.ok(withB.includes('// keep me'), withB);
  assert.deepEqual(parseJsonc(withB), { a: 1, b: 2 });

  const removed = updateJsoncText('// keep\n{\n  "a": 1,\n  "b": 2\n}\n', { a: 1 });
  assert.ok(removed.startsWith('// keep\n'), removed);
  assert.deepEqual(parseJsonc(removed), { a: 1 });
  assert.doesNotMatch(removed, /,\s*\}/);

  const removedWithTrailing = updateJsoncText('{\n  "a": 1,\n  "b": 2,\n}\n', { a: 1 });
  assert.match(removedWithTrailing, /"a": 1,\s*\}/);
  assert.deepEqual(parseJsonc(removedWithTrailing), { a: 1 });

  const removedWithInlineComment = updateJsoncText('{\n  "a": 1,\n  "b": 2, // keep note\n  "c": 3\n}\n', { a: 1, c: 3 });
  assert.ok(removedWithInlineComment.includes('// keep note'), removedWithInlineComment);
  assert.deepEqual(parseJsonc(removedWithInlineComment), { a: 1, c: 3 });

  const swapped = updateJsoncText('{\n  "a": 1,\n  "b": 2\n}\n', { a: 1, c: 3 });
  assert.deepEqual(parseJsonc(swapped), { a: 1, c: 3 });

  const emptied = updateJsoncText('// outer\n{\n  "a": 1\n}\n', {});
  assert.ok(emptied.startsWith('// outer\n'), emptied);
  assert.deepEqual(parseJsonc(emptied), {});

  const singleLine = updateJsoncText('{"hooks":{"Stop":[1]}}', { hooks: { Stop: [1], SessionStart: [2] } });
  assert.deepEqual(parseJsonc(singleLine), { hooks: { Stop: [1], SessionStart: [2] } });

  const protoInput = '{\n  "__proto__": {"safe": true}\n}\n';
  const protoTarget = parseJsonc(protoInput);
  protoTarget.other = 1;
  const protoUpdated = updateJsoncText(protoInput, protoTarget);
  const protoParsed = parseJsonc(protoUpdated);
  assert.equal(Object.hasOwn(protoParsed, '__proto__'), true);
  assert.deepEqual(protoParsed.__proto__, { safe: true });
  assert.equal(protoParsed.other, 1);

  assert.equal(updateJsoncText(before, parseJsonc(before)), before);
});
