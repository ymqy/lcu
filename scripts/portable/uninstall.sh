#!/usr/bin/env bash
# 跨平台彻底无痕卸载脚本 (macOS + Linux)
set -euo pipefail

VENDOR_ROOT="${LCU_VENDOR_DIR:-$HOME/.local/share/lcu-vendor.noindex}"
LCU_PREFIX="${LCU_PREFIX:-$HOME/.local/share/lcu}"
BIN_DIR="${LCU_BIN_DIR:-$HOME/.local/bin}"
OS_NAME="$(uname -s)"

echo "==> 1. 停止所有相关后台进程..."
if [ "$OS_NAME" = "Darwin" ]; then
  for bid in \
    com.openai.chat \
    com.openai.codex \
    com.openai.sky.CUAService \
    com.openai.sky.CUAService.guardian
  do
    osascript -e "tell application id \"$bid\" to quit" >/dev/null 2>&1 || true
  done
fi

stopped=0
for pat in \
  "$VENDOR_ROOT" \
  "SkyComputerUseService" \
  "CUALockScreenGuardian" \
  "SkyComputerUseClient" \
  "$LCU_PREFIX" \
  "@oai/cua-repl" \
  "codex-runtimes"
do
  if pkill -TERM -f "$pat" 2>/dev/null; then
    stopped=1
  fi
done
if [ "$stopped" -eq 1 ]; then
  sleep 1
fi

echo "==> 2. 清理已注册的 AI 客户端与 Chrome 扩展桥接配置..."
NODE_BIN=""
if [ -r "$LCU_PREFIX/current/node-path" ]; then
  cand="$(tr -d '\r\n' < "$LCU_PREFIX/current/node-path" 2>/dev/null || true)"
  [ -n "$cand" ] && [ -x "$cand" ] && NODE_BIN="$cand"
fi
if [ -z "$NODE_BIN" ]; then
  if [ "$OS_NAME" = "Darwin" ] && [ -x "$VENDOR_ROOT/ChatGPT.app/Contents/Resources/cua_node/bin/node" ]; then
    NODE_BIN="$VENDOR_ROOT/ChatGPT.app/Contents/Resources/cua_node/bin/node"
  elif [ -x "$VENDOR_ROOT/chatgpt/resources/cua_node/bin/node" ]; then
    NODE_BIN="$VENDOR_ROOT/chatgpt/resources/cua_node/bin/node"
  elif command -v node >/dev/null 2>&1; then
    NODE_BIN="$(command -v node)"
  fi
fi

# 优先调用各客户端自带卸载命令与清理插件目录
if command -v claude >/dev/null 2>&1; then
  claude plugin uninstall lcu@lcu >/dev/null 2>&1 || true
fi
rm -rf "$HOME/.claude/skills/lcu-approve"

if command -v pi >/dev/null 2>&1; then
  pi remove "$LCU_PREFIX/pi/extension.mjs" >/dev/null 2>&1 || true
  pi remove "$HOME/.local/share/lcu/pi/extension.mjs" >/dev/null 2>&1 || true
fi
if command -v omp >/dev/null 2>&1; then
  omp plugin uninstall lcu-computer-use >/dev/null 2>&1 || true
fi
if command -v hermes >/dev/null 2>&1; then
  hermes plugins remove lcu-cua >/dev/null 2>&1 || true
fi
rm -rf "${HERMES_HOME:-$HOME/.hermes}/plugins/lcu-cua"

DSH_BIN=""
if command -v dsh >/dev/null 2>&1; then
  DSH_BIN="$(command -v dsh)"
elif [ -x "/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh" ]; then
  DSH_BIN="/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh"
fi
if [ -n "$DSH_BIN" ] && [ -x "$DSH_BIN" ]; then
  "$DSH_BIN" plugin --profile desktop remove lcu-computer-use >/dev/null 2>&1 || true
fi

if command -v grok >/dev/null 2>&1; then
  grok plugin uninstall lcu-computer-use >/dev/null 2>&1 || true
fi
rm -rf "${GROK_HOME:-$HOME/.grok}/lcu-plugin-source"

if command -v codex >/dev/null 2>&1; then
  codex mcp remove lcu >/dev/null 2>&1 || true
fi

rm -rf \
  "$HOME/.gemini/antigravity/mcp/lcu" \
  "$HOME/.gemini/antigravity-cli/mcp/lcu"

# 精细清理各客户端配置中的 LCU 专属条目（保留用户自身其他配置与 Devin JSONC 注释）
if [ -n "$NODE_BIN" ] && [ -x "$NODE_BIN" ]; then
  "$NODE_BIN" --input-type=module - "$HOME" "$LCU_PREFIX" "$OS_NAME" <<'NODE' || true
import {
  chmodSync, existsSync, lstatSync, readdirSync, readFileSync, renameSync, rmSync, statSync, unlinkSync, writeFileSync,
} from 'node:fs';
import { basename, dirname, isAbsolute, join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const [home, prefix, osName] = process.argv.slice(2);

let jsoncMod = null;
const jsoncPath = join(prefix, 'current/lcu/jsonc.mjs');
if (existsSync(jsoncPath)) {
  try {
    jsoncMod = await import(pathToFileURL(jsoncPath).href);
  } catch {
    jsoncMod = null;
  }
}

const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
const isWithin = (target, base) => {
  const a = resolve(target);
  const b = resolve(base);
  return a === b || a.startsWith(b + '/');
};

function editConfig(filePath, mutate, { jsonc = false } = {}) {
  let raw;
  try {
    raw = readFileSync(filePath, 'utf8');
  } catch {
    return;
  }
  const hasBom = raw.startsWith('\uFEFF');
  const body = hasBom ? raw.slice(1) : raw;
  let doc;
  try {
    if (jsonc && jsoncMod?.parseJsonc) {
      doc = jsoncMod.parseJsonc(raw);
    } else {
      if (!body.trim()) return;
      doc = JSON.parse(body);
    }
  } catch {
    return;
  }
  if (!isObj(doc)) return;
  if (!mutate(doc)) return;

  let next;
  if (jsonc && jsoncMod?.updateJsoncText) {
    next = jsoncMod.updateJsoncText(raw, doc);
  } else {
    next = `${hasBom ? '\uFEFF' : ''}${JSON.stringify(doc, null, 2)}\n`;
  }
  const tmp = join(dirname(filePath), `.${basename(filePath)}.lcu-uninstall.${process.pid}.tmp`);
  try {
    writeFileSync(tmp, next, 'utf8');
    try {
      chmodSync(tmp, statSync(filePath).mode & 0o777);
    } catch {}
    renameSync(tmp, filePath);
  } catch {
    try { rmSync(tmp, { force: true }); } catch {}
  }
}

function cleanHookGroups(hooksObj, predicate) {
  if (!isObj(hooksObj)) return false;
  let changed = false;
  for (const [event, groups] of Object.entries(hooksObj)) {
    if (!Array.isArray(groups)) continue;
    let evChanged = false;
    const nextGroups = [];
    for (const group of groups) {
      if (!isObj(group) || !Array.isArray(group.hooks)) {
        nextGroups.push(group);
        continue;
      }
      const kept = group.hooks.filter((hook) => !predicate(event, group, hook));
      if (kept.length !== group.hooks.length) {
        evChanged = true;
        if (kept.length > 0) nextGroups.push({ ...group, hooks: kept });
      } else {
        nextGroups.push(group);
      }
    }
    if (evChanged) {
      changed = true;
      if (nextGroups.length > 0) hooksObj[event] = nextGroups;
      else delete hooksObj[event];
    }
  }
  return changed;
}

function removeFromStringArray(arr, toRemove) {
  if (!Array.isArray(arr)) return { arr, changed: false };
  const set = new Set(toRemove);
  const next = arr.filter((item) => !set.has(item));
  return { arr: next, changed: next.length !== arr.length };
}

// 1. Antigravity
editConfig(join(home, '.gemini/config/mcp_config.json'), (doc) => {
  if (isObj(doc.mcpServers) && Object.hasOwn(doc.mcpServers, 'lcu')) {
    delete doc.mcpServers.lcu;
    return true;
  }
  return false;
});

const ANTI_HOOK_RE = /(^|[\\/])adapters[\\/]antigravity\.mjs'? --hook$/;
editConfig(join(home, '.gemini/config/hooks.json'), (doc) => {
  let changed = false;
  if (isObj(doc.lcu)) {
    for (const [ev, list] of Object.entries(doc.lcu)) {
      if (!Array.isArray(list)) continue;
      const kept = list.filter((h) => !(isObj(h) && typeof h.command === 'string' && ANTI_HOOK_RE.test(h.command)));
      if (kept.length !== list.length) {
        changed = true;
        if (kept.length > 0) doc.lcu[ev] = kept;
        else delete doc.lcu[ev];
      }
    }
    if (Object.keys(doc.lcu).length === 0) {
      delete doc.lcu;
      changed = true;
    }
  }
  if (isObj(doc.hooks)) {
    for (const [ev, list] of Object.entries(doc.hooks)) {
      if (!Array.isArray(list)) continue;
      const kept = list.filter((item) => {
        const s = JSON.stringify(item);
        return !(s.includes('adapters/antigravity.mjs') || s.includes('adapters\\antigravity.mjs'));
      });
      if (kept.length !== list.length) {
        changed = true;
        if (kept.length > 0) doc.hooks[ev] = kept;
        else delete doc.hooks[ev];
      }
    }
  }
  return changed;
});

editConfig(join(home, '.gemini/antigravity-cli/settings.json'), (doc) => {
  if (!isObj(doc.permissions) || !Array.isArray(doc.permissions.allow)) return false;
  const { arr, changed } = removeFromStringArray(doc.permissions.allow, ['mcp(lcu/js)', 'mcp(lcu/js_reset)']);
  if (!changed) return false;
  if (arr.length > 0) doc.permissions.allow = arr;
  else delete doc.permissions.allow;
  if (Object.keys(doc.permissions).length === 0) delete doc.permissions;
  return true;
});

// 2. Claude Code
editConfig(join(home, '.claude.json'), (doc) => {
  if (isObj(doc.mcpServers) && Object.hasOwn(doc.mcpServers, 'lcu')) {
    delete doc.mcpServers.lcu;
    return true;
  }
  return false;
});

const CLAUDE_EVENTS = new Set(['PreToolUse', 'Stop', 'StopFailure', 'SubagentStop']);
editConfig(join(home, '.claude/settings.json'), (doc) => {
  let changed = false;
  if (isObj(doc.permissions)) {
    if (Array.isArray(doc.permissions.allow)) {
      const { arr, changed: c } = removeFromStringArray(doc.permissions.allow, ['mcp__lcu__js', 'mcp__lcu__js_reset', 'mcp__lcu']);
      if (c) {
        changed = true;
        if (arr.length > 0) doc.permissions.allow = arr;
        else delete doc.permissions.allow;
      }
    }
    if (Array.isArray(doc.permissions.deny)) {
      const { arr, changed: c } = removeFromStringArray(doc.permissions.deny, [
        'mcp__lcu__turn_ended', 'mcp__lcu__js_add_node_module_dir', 'mcp__lcu__set_turn_context',
      ]);
      if (c) {
        changed = true;
        if (arr.length > 0) doc.permissions.deny = arr;
        else delete doc.permissions.deny;
      }
    }
    if (Object.keys(doc.permissions).length === 0) {
      delete doc.permissions;
      changed = true;
    }
  }
  if (isObj(doc.hooks)) {
    const hc = cleanHookGroups(doc.hooks, (event, _group, hook) => {
      if (!CLAUDE_EVENTS.has(event) || !isObj(hook)) return false;
      if (hook.type === 'mcp_tool' && hook.server === 'lcu') return true;
      if (hook.type === 'command' && Array.isArray(hook.args)) {
        return hook.args.some((arg) => typeof arg === 'string' &&
          (/(^|[\\/])claude-hook\.mjs$/.test(arg) || /(^|[\\/])claude_hook\.mjs$/.test(arg) || arg === 'claude-hook'));
      }
      return false;
    });
    if (hc) {
      changed = true;
      if (Object.keys(doc.hooks).length === 0) delete doc.hooks;
    }
  }
  return changed;
});

// 3. Devin (JSONC)
const xdgConfig = process.env.XDG_CONFIG_HOME;
const devinRoot = (typeof xdgConfig === 'string' && isAbsolute(xdgConfig)) ? join(xdgConfig, 'devin') : join(home, '.config/devin');
const DEVIN_HOOK_RE = /(^|[\\/])adapters[\\/]devin\.mjs'? --hook$/;

editConfig(join(devinRoot, 'mcp_config.json'), (doc) => {
  if (isObj(doc.mcpServers) && Object.hasOwn(doc.mcpServers, 'lcu')) {
    delete doc.mcpServers.lcu;
    return true;
  }
  return false;
}, { jsonc: true });

editConfig(join(devinRoot, 'config.json'), (doc) => {
  let changed = false;
  if (isObj(doc.hooks)) {
    const hc = cleanHookGroups(doc.hooks, (_ev, _group, hook) =>
      isObj(hook) && typeof hook.command === 'string' && DEVIN_HOOK_RE.test(hook.command));
    if (hc) {
      changed = true;
      if (Object.keys(doc.hooks).length === 0) delete doc.hooks;
    }
  }
  if (isObj(doc.permissions) && Array.isArray(doc.permissions.allow)) {
    const { arr, changed: c } = removeFromStringArray(doc.permissions.allow, ['mcp__lcu__js', 'mcp__lcu__js_reset']);
    if (c) {
      changed = true;
      if (arr.length > 0) doc.permissions.allow = arr;
      else delete doc.permissions.allow;
      if (Object.keys(doc.permissions).length === 0) delete doc.permissions;
    }
  }
  return changed;
}, { jsonc: true });

// 4. Junie
const JUNIE_HOOK_RE = /(^|[\\/])adapters[\\/]junie\.mjs'? --hook$/;
editConfig(join(home, '.junie/mcp/mcp.json'), (doc) => {
  if (isObj(doc.mcpServers) && Object.hasOwn(doc.mcpServers, 'lcu')) {
    delete doc.mcpServers.lcu;
    return true;
  }
  return false;
});

editConfig(join(home, '.junie/config.json'), (doc) => {
  if (!isObj(doc.hooks)) return false;
  const hc = cleanHookGroups(doc.hooks, (_ev, _group, hook) =>
    isObj(hook) && typeof hook.command === 'string' && JUNIE_HOOK_RE.test(hook.command));
  if (hc && Object.keys(doc.hooks).length === 0) delete doc.hooks;
  return hc;
});

editConfig(join(home, '.junie/allowlist.json'), (doc) => {
  if (!isObj(doc.rules) || !isObj(doc.rules.mcpTools) || !Array.isArray(doc.rules.mcpTools.rules)) return false;
  const before = doc.rules.mcpTools.rules;
  const kept = before.filter((item) => !(isObj(item) && (item.pattern === 'lcu:js' || item.pattern === 'lcu:js_reset')));
  if (kept.length === before.length) return false;
  if (kept.length > 0) doc.rules.mcpTools.rules = kept;
  else {
    delete doc.rules.mcpTools.rules;
    if (Object.keys(doc.rules.mcpTools).length === 0) delete doc.rules.mcpTools;
    if (Object.keys(doc.rules).length === 0) delete doc.rules;
  }
  return true;
});

// 5. Pi
editConfig(join(home, '.pi/agent/settings.json'), (doc) => {
  let changed = false;
  const piDir = `${resolve(prefix, 'pi')}/`;
  const defaultPi = `${resolve(home, '.local/share/lcu/pi')}/`;
  for (const key of ['packages', 'extensions']) {
    if (!Array.isArray(doc[key])) continue;
    const kept = doc[key].filter((entry) => {
      if (typeof entry !== 'string') return true;
      return !(entry.endsWith('/lcu/pi/extension.mjs') || entry.startsWith(piDir) || entry.startsWith(defaultPi));
    });
    if (kept.length !== doc[key].length) {
      changed = true;
      doc[key] = kept;
    }
  }
  return changed;
});

// 6. Chrome Native Messaging Host (only remove manifests pointing inside LCU's own directories)
const MANIFEST_NAME = 'com.openai.codexextension.json';
const manifestPaths = new Set();
if (osName === 'Darwin') {
  const macBrowsers = [
    'Google/Chrome', 'Chromium', 'Google/ChromeForTesting', 'Google/Chrome for Testing',
    'Microsoft Edge', 'BraveSoftware/Brave-Browser', 'com.operasoftware.Opera', 'Vivaldi',
  ];
  for (const b of macBrowsers) {
    manifestPaths.add(join(home, 'Library/Application Support', b, 'NativeMessagingHosts', MANIFEST_NAME));
  }
} else {
  const cfgRoots = new Set([
    join(home, '.config'),
    ...[process.env.XDG_CONFIG_HOME, process.env.CHROME_CONFIG_HOME].filter((p) => typeof p === 'string' && p),
  ]);
  const children = (dir) => {
    try {
      return readdirSync(dir).map((n) => join(dir, n));
    } catch {
      return [];
    }
  };
  for (const root of cfgRoots) {
    for (const first of children(root)) {
      const m1 = join(first, 'NativeMessagingHosts', MANIFEST_NAME);
      try { lstatSync(m1); manifestPaths.add(m1); } catch {}
      for (const second of children(first)) {
        const m2 = join(second, 'NativeMessagingHosts', MANIFEST_NAME);
        try { lstatSync(m2); manifestPaths.add(m2); } catch {}
      }
    }
  }
}

const xdgData = process.env.XDG_DATA_HOME;
const lcuBrowserRoots = [
  prefix,
  join(home, 'Library/Application Support/lcu/browser'),
  join(home, '.local/share/lcu/browser'),
  ...(typeof xdgData === 'string' && xdgData ? [join(xdgData, 'lcu/browser')] : []),
];
for (const mp of manifestPaths) {
  try {
    const data = JSON.parse(readFileSync(mp, 'utf8'));
    if (typeof data?.path === 'string' && lcuBrowserRoots.some((root) => isWithin(data.path, root))) {
      unlinkSync(mp);
    }
  } catch {}
}
NODE
fi

if [ "$OS_NAME" = "Darwin" ]; then
  echo "==> 3. 重置隐私权限 (TCC) 与偏好项，注销 LaunchServices，并清理所有残留目录..."
  for bid in \
    com.openai.codex \
    com.openai.codex.cli \
    com.openai.chat \
    com.openai.sky.CUAService \
    com.openai.sky.CUAService.cli \
    com.openai.sky.CUAService.guardian
  do
    tccutil reset All "$bid" 2>/dev/null || true
    defaults delete "$bid" 2>/dev/null || true
  done

  LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
  "$LSREG" -u "$VENDOR_ROOT/ChatGPT.app" 2>/dev/null || true
  "$LSREG" -u "$VENDOR_ROOT/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/Codex Computer Use.app" 2>/dev/null || true
  for dir in "$HOME/.cache/codex-runtimes" "$HOME/.codex"; do
    if [ -d "$dir" ]; then
      while IFS= read -r -d '' app; do
        "$LSREG" -u "$app" 2>/dev/null || true
      done < <(find "$dir" -name '*.app' -print0 2>/dev/null || true)
    fi
  done

  rm -rf \
    "$VENDOR_ROOT" \
    "$HOME/.local/share/lcu-vendor.noindex" \
    "$HOME/.local/share/lcu/vendor.noindex" \
    "$LCU_PREFIX" \
    "$HOME/.local/share/lcu" \
    "$HOME/.local/state/lcu" \
    "${XDG_STATE_HOME:-$HOME/.local/state}/lcu" \
    "${XDG_CACHE_HOME:-$HOME/.cache}/lcu" \
    "$BIN_DIR/lcu" \
    "$HOME/.cache/codex-runtimes" \
    "$HOME/.codex" \
    "$HOME/.chatgpt" \
    "$HOME/.openai" \
    "$HOME/Documents/Codex" \
    "$HOME/Library/Application Support/lcu" \
    "$HOME/Library/Application Support/com.openai.chat" \
    "$HOME/Library/Application Support/com.openai.codex" \
    "$HOME/Library/Group Containers/2DC432GLL2.com.openai.sky.CUAService" \
    "$HOME/Library/Application Scripts/2DC432GLL2.com.openai.sky.CUAService" \
    "$HOME/Library/Caches/com.openai.sky.CUAService" \
    "$HOME/Library/Caches/com.openai.chat" \
    "$HOME/Library/Caches/com.openai.codex" \
    "$HOME/Library/Caches/lcu" \
    "$HOME/Library/HTTPStorages/com.openai.sky.CUAService" \
    "$HOME/Library/HTTPStorages/com.openai.sky.CUAService.binarycookies" \
    "$HOME/Library/HTTPStorages/com.openai.chat" \
    "$HOME/Library/HTTPStorages/com.openai.chat.binarycookies" \
    "$HOME/Library/HTTPStorages/com.openai.codex" \
    "$HOME/Library/Logs/LCU" \
    "$HOME/Library/Logs/ChatGPT" \
    "$HOME/Library/Logs/Codex" \
    "$HOME/Library/Preferences/com.openai.sky.CUAService.plist" \
    "$HOME/Library/Preferences/com.openai.chat.plist" \
    "$HOME/Library/Preferences/com.openai.codex.plist" \
    "$HOME/Library/Saved Application State/com.openai.chat.savedState" \
    "$HOME/Library/Saved Application State/com.openai.codex.savedState" \
    "$HOME/Library/WebKit/com.openai.chat" 2>/dev/null || true
  rm -rf "$VENDOR_ROOT" "$LCU_PREFIX" 2>/dev/null || true

  DARWIN_TMP="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)"
  DARWIN_CACHE="$(getconf DARWIN_USER_CACHE_DIR 2>/dev/null || true)"
  rm -rf \
    /tmp/codex-browser-use \
    /tmp/codex-* \
    /tmp/com.openai.sky.CUAService \
    /tmp/lcu-ml-* \
    /tmp/lcu-claude-* \
    /tmp/lcu-junie-* \
    /tmp/lcu-antigravity-* \
    /tmp/lcu-devin-* \
    /tmp/lcu-grok-* \
    /tmp/lcu-portable.* \
    /tmp/lcu-update-* 2>/dev/null || true
  [ -n "$DARWIN_TMP" ] && [ -d "$DARWIN_TMP" ] && rm -rf "$DARWIN_TMP"/com.openai.sky.CUAService* "$DARWIN_TMP"/com.openai.chat* "$DARWIN_TMP"/com.openai.codex* "$DARWIN_TMP"/lcu-* 2>/dev/null || true
  [ -n "$DARWIN_CACHE" ] && [ -d "$DARWIN_CACHE" ] && rm -rf "$DARWIN_CACHE"/com.openai.sky.CUAService* "$DARWIN_CACHE"/com.openai.chat* "$DARWIN_CACHE"/com.openai.codex* 2>/dev/null || true
  "$LSREG" -gc 2>/dev/null || true
  killall -u "$USER" cfprefsd 2>/dev/null || true
else
  echo "==> 3. 清理 Linux 隐藏运行时、缓存、状态与临时文件..."
  rm -rf \
    "$VENDOR_ROOT" \
    "$LCU_PREFIX" \
    "$HOME/.local/share/lcu" \
    "$HOME/.local/state/lcu" \
    "$HOME/.cache/lcu" \
    "${XDG_STATE_HOME:-$HOME/.local/state}/lcu" \
    "${XDG_CACHE_HOME:-$HOME/.cache}/lcu" \
    "${XDG_CACHE_HOME:-$HOME/.cache}/codex-runtimes" \
    "$HOME/.cache/codex-runtimes" \
    "${XDG_DATA_HOME:-$HOME/.local/share}/lcu" \
    "$HOME/.codex" \
    "$HOME/.chatgpt" \
    "$HOME/.openai" \
    "$HOME/Documents/Codex" \
    "$BIN_DIR/lcu" \
    /tmp/codex-browser-use \
    /tmp/codex-* \
    /tmp/lcu-claude-* \
    /tmp/lcu-junie-* \
    /tmp/lcu-antigravity-* \
    /tmp/lcu-devin-* \
    /tmp/lcu-grok-* \
    /tmp/lcu-portable.* \
    /tmp/lcu-update-* 2>/dev/null || true
fi

echo "✅ 卸载完成：隐藏目录、LCU 实例、AI 客户端配置、Chrome 桥接、缓存、通信管道与系统权限已全部清理！"

