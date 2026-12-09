const isObject = (value) => value !== null && typeof value === 'object' && !Array.isArray(value);

const same = (left, right) => {
  if (Object.is(left, right)) return true;
  if (Array.isArray(left) && Array.isArray(right)) {
    return left.length === right.length && left.every((value, index) => same(value, right[index]));
  }
  if (isObject(left) && isObject(right)) {
    const keys = Object.keys(left);
    return keys.length === Object.keys(right).length &&
      keys.every((key) => Object.hasOwn(right, key) && same(left[key], right[key]));
  }
  return false;
};

function parseAst(text) {
  let at = 0;
  const len = text.length;

  const fail = (message) => {
    const line = text.slice(0, at).split(/\r\n|\r|\n/).length;
    throw new SyntaxError(`${message} at line ${line}`);
  };

  const skipTrivia = () => {
    while (at < len) {
      const ch = text[at];
      if (ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r') {
        at += 1;
        continue;
      }
      if (ch === '/' && text[at + 1] === '/') {
        at += 2;
        while (at < len && text[at] !== '\n' && text[at] !== '\r') at += 1;
        continue;
      }
      if (ch === '/' && text[at + 1] === '*') {
        const end = text.indexOf('*/', at + 2);
        if (end < 0) fail('Unterminated block comment');
        at = end + 2;
        continue;
      }
      break;
    }
  };

  const parseString = () => {
    const start = at;
    at += 1;
    while (at < len) {
      const ch = text[at];
      if (ch === '\\') {
        at += 2;
        continue;
      }
      if (ch === '"') {
        at += 1;
        const raw = text.slice(start, at);
        try {
          return { type: 'primitive', start, end: at, value: JSON.parse(raw) };
        } catch (error) {
          fail(error.message);
        }
      }
      if (ch.charCodeAt(0) < 0x20) fail('Unescaped control character in string');
      at += 1;
    }
    fail('Unterminated string');
  };

  const parseNumber = () => {
    const start = at;
    const match = /^-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?/.exec(text.slice(start));
    if (!match) fail('Invalid number');
    at += match[0].length;
    const next = text[at];
    if (next && !/[\s,}\]/]/.test(next)) fail('Unexpected character after number');
    return { type: 'primitive', start, end: at, value: JSON.parse(match[0]) };
  };

  const parseLiteral = (word, value) => {
    const start = at;
    if (!text.startsWith(word, start)) fail('Unexpected token');
    at += word.length;
    const next = text[at];
    if (next && !/[\s,}\]/]/.test(next)) fail('Unexpected character after literal');
    return { type: 'primitive', start, end: at, value };
  };

  const parseObject = () => {
    const start = at;
    at += 1;
    const props = [];
    const seen = new Set();
    const obj = {};
    skipTrivia();
    if (text[at] === '}') {
      at += 1;
      return { type: 'object', start, end: at, props, value: obj };
    }
    for (;;) {
      skipTrivia();
      if (text[at] !== '"') fail('Expected property name');
      const keyNode = parseString();
      if (seen.has(keyNode.value)) fail(`Duplicate key ${JSON.stringify(keyNode.value)}`);
      seen.add(keyNode.value);
      skipTrivia();
      if (text[at] !== ':') fail("Expected ':' after property name");
      at += 1;
      skipTrivia();
      const valueNode = parseValue();
      Object.defineProperty(obj, keyNode.value, {
        value: valueNode.value, enumerable: true, writable: true, configurable: true,
      });
      skipTrivia();
      let commaPos = -1;
      if (text[at] === ',') {
        commaPos = at;
        at += 1;
        props.push({ key: keyNode.value, keyStart: keyNode.start, keyEnd: keyNode.end, valueNode, commaPos });
        skipTrivia();
        if (text[at] === '}') {
          at += 1;
          return { type: 'object', start, end: at, props, value: obj };
        }
        continue;
      }
      props.push({ key: keyNode.value, keyStart: keyNode.start, keyEnd: keyNode.end, valueNode, commaPos });
      if (text[at] === '}') {
        at += 1;
        return { type: 'object', start, end: at, props, value: obj };
      }
      fail("Expected ',' or '}' in object");
    }
  };

  const parseArray = () => {
    const start = at;
    at += 1;
    const items = [];
    const arr = [];
    skipTrivia();
    if (text[at] === ']') {
      at += 1;
      return { type: 'array', start, end: at, items, value: arr };
    }
    for (;;) {
      skipTrivia();
      const node = parseValue();
      arr.push(node.value);
      skipTrivia();
      let commaPos = -1;
      if (text[at] === ',') {
        commaPos = at;
        at += 1;
        items.push({ node, commaPos });
        skipTrivia();
        if (text[at] === ']') {
          at += 1;
          return { type: 'array', start, end: at, items, value: arr };
        }
        continue;
      }
      items.push({ node, commaPos });
      if (text[at] === ']') {
        at += 1;
        return { type: 'array', start, end: at, items, value: arr };
      }
      fail("Expected ',' or ']' in array");
    }
  };

  const parseValue = () => {
    skipTrivia();
    if (at >= len) fail('Unexpected end of JSONC input');
    const ch = text[at];
    if (ch === '{') return parseObject();
    if (ch === '[') return parseArray();
    if (ch === '"') return parseString();
    if (ch === 't') return parseLiteral('true', true);
    if (ch === 'f') return parseLiteral('false', false);
    if (ch === 'n') return parseLiteral('null', null);
    if (ch === '-' || (ch >= '0' && ch <= '9')) return parseNumber();
    fail(`Unexpected token ${JSON.stringify(ch)}`);
  };

  skipTrivia();
  if (at >= len) return null;
  const root = parseValue();
  skipTrivia();
  if (at < len) fail(`Unexpected token ${JSON.stringify(text[at])}`);
  return root;
}

/**
 * Parse JSONC text (`//` and `/* ... *\/` comments, trailing commas, leading UTF-8 BOM).
 * Empty, whitespace-only, or comment-only input returns `{}`; duplicate object keys and malformed commas throw SyntaxError.
 */
export function parseJsonc(data) {
  if (!data?.length) return {};
  const raw = Buffer.isBuffer(data) ? data.toString('utf8') : String(data);
  const body = raw.startsWith('\uFEFF') ? raw.slice(1) : raw;
  const root = parseAst(body);
  return root === null ? {} : root.value;
}

function lineIndent(text, offset) {
  const nl = text.lastIndexOf('\n', offset - 1);
  const start = nl < 0 ? 0 : nl + 1;
  const match = /^[ \t]*/.exec(text.slice(start, offset));
  return match ? match[0] : '';
}

function isLineStart(text, offset) {
  const nl = text.lastIndexOf('\n', offset - 1);
  const start = nl < 0 ? 0 : nl + 1;
  return /^[ \t]*$/.test(text.slice(start, offset));
}

function lineStartOf(text, offset) {
  const nl = text.lastIndexOf('\n', offset - 1);
  return nl < 0 ? 0 : nl + 1;
}

function formatValue(value, baseIndent, step, eol) {
  const raw = JSON.stringify(value, null, step);
  if (!raw.includes('\n')) return raw;
  return raw.split('\n').map((line, index) => (index === 0 ? line : `${baseIndent}${line}`)).join(eol);
}

function detectIndent(text) {
  for (const line of text.split(/\r?\n/)) {
    const match = /^([ \t]+)(?=")/.exec(line);
    if (match) return match[1].includes('\t') ? '\t' : match[1];
  }
  return '  ';
}

/**
 * Serialize `after` into existing JSONC `data`, preserving a leading UTF-8 BOM, line endings, and comments outside
 * edited spans. Comments inside an array whose length changes can be lost; comments elsewhere survive.
 */
export function updateJsoncText(data, after) {
  const raw = data?.length ? (Buffer.isBuffer(data) ? data.toString('utf8') : String(data)) : '';
  const bom = raw.startsWith('\uFEFF') ? '\uFEFF' : '';
  const body = bom ? raw.slice(1) : raw;
  const eol = body.includes('\r\n') ? '\r\n' : '\n';
  const step = detectIndent(body);

  if (!body.trim()) return `${bom}${JSON.stringify(after, null, 2).replaceAll('\n', eol)}${eol}`;
  const root = parseAst(body);
  if (root === null) {
    const sep = body.endsWith('\n') || body.endsWith('\r') ? '' : eol;
    return `${bom}${body}${sep}${JSON.stringify(after, null, 2).replaceAll('\n', eol)}${eol}`;
  }
  if (same(root.value, after)) return raw;

  const edits = [];
  const pushEdit = (start, end, text) => edits.push({ start, end, text, order: edits.length });

  const diffNode = (node, target) => {
    if (same(node.value, target)) return;

    if (node.type === 'object' && isObject(target)) {
      const kept = node.props.filter((prop) => Object.hasOwn(target, prop.key));
      const removed = node.props.filter((prop) => !Object.hasOwn(target, prop.key));
      const added = Object.keys(target).filter((key) => !node.props.some((prop) => prop.key === key));

      if (!kept.length && !added.length) {
        pushEdit(node.start, node.end, '{}');
        return;
      }

      const multiline = body.slice(node.start, node.end).includes('\n');
      const objIndent = lineIndent(body, node.start);
      const memberIndent = kept.length && isLineStart(body, kept[0].keyStart)
        ? lineIndent(body, kept[0].keyStart)
        : node.props.length && isLineStart(body, node.props[0].keyStart)
          ? lineIndent(body, node.props[0].keyStart)
          : `${objIndent}${step}`;

      for (const prop of kept) diffNode(prop.valueNode, target[prop.key]);

      for (const prop of removed) {
        let start = prop.keyStart;
        let end = prop.commaPos >= 0 ? prop.commaPos + 1 : prop.valueNode.end;
        if (isLineStart(body, start)) {
          start = lineStartOf(body, start);
          let cursor = end;
          while (cursor < body.length && (body[cursor] === ' ' || body[cursor] === '\t')) cursor += 1;
          if (body[cursor] === '\r' && body[cursor + 1] === '\n') end = cursor + 2;
          else if (body[cursor] === '\n') end = cursor + 1;
        } else {
          while (end < body.length && (body[end] === ' ' || body[end] === '\t')) end += 1;
        }
        pushEdit(start, end, '');
      }

      const lastKept = kept.at(-1);
      if (lastKept) {
        if (!added.length && lastKept.commaPos >= 0 && removed.length) {
          const originalHadTrailingComma = node.props.at(-1)?.commaPos >= 0;
          if (!originalHadTrailingComma) {
            pushEdit(lastKept.commaPos, lastKept.commaPos + 1, '');
          }
        } else if (added.length && lastKept.commaPos < 0) {
          pushEdit(lastKept.valueNode.end, lastKept.valueNode.end, ',');
        }
      }

      if (added.length) {
        const closingBracePos = node.end - 1;
        const isMultilineInsert = multiline || node.props.length === 0;
        if (isMultilineInsert) {
          const rendered = added.map((key) =>
            `${memberIndent}${JSON.stringify(key)}: ${formatValue(target[key], memberIndent, step, eol)}`
          ).join(`,${eol}`);
          if (isLineStart(body, closingBracePos)) {
            const insertAt = lineStartOf(body, closingBracePos);
            pushEdit(insertAt, insertAt, `${rendered}${eol}`);
          } else {
            pushEdit(closingBracePos, closingBracePos, `${eol}${rendered}${eol}${objIndent}`);
          }
        } else {
          const rendered = added.map((key) => `${JSON.stringify(key)}: ${JSON.stringify(target[key])}`).join(', ');
          const needSpace = kept.length > 0 && body[closingBracePos - 1] !== ' ';
          pushEdit(closingBracePos, closingBracePos, `${needSpace ? ' ' : ''}${rendered}`);
        }
      }
      return;
    }

    if (node.type === 'array' && Array.isArray(target) && node.items.length === target.length) {
      for (let index = 0; index < node.items.length; index += 1) {
        diffNode(node.items[index].node, target[index]);
      }
      return;
    }

    const baseIndent = lineIndent(body, node.start);
    pushEdit(node.start, node.end, formatValue(target, baseIndent, step, eol));
  };

  diffNode(root, after);
  edits.sort((left, right) => right.start - left.start || right.end - left.end || right.order - left.order);
  let out = body;
  let lastStart = Infinity;
  for (const edit of edits) {
    if (edit.end > lastStart) throw new Error('Internal JSONC edit overlap');
    out = out.slice(0, edit.start) + edit.text + out.slice(edit.end);
    lastStart = edit.start;
  }
  return bom + out;
}
