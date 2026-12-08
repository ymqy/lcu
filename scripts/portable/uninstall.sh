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

if [ "$OS_NAME" = "Darwin" ]; then
  echo "==> 2. 重置隐私权限 (TCC) 与偏好项，并注销 macOS LaunchServices 注册..."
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
    "$HOME/.local/state/lcu" \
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
  rm -rf /tmp/codex-browser-use /tmp/codex-* /tmp/com.openai.sky.CUAService /tmp/lcu-ml-* 2>/dev/null || true
  [ -n "$DARWIN_TMP" ] && [ -d "$DARWIN_TMP" ] && rm -rf "$DARWIN_TMP"/com.openai.sky.CUAService* "$DARWIN_TMP"/com.openai.chat* "$DARWIN_TMP"/com.openai.codex* "$DARWIN_TMP"/lcu-* 2>/dev/null || true
  [ -n "$DARWIN_CACHE" ] && [ -d "$DARWIN_CACHE" ] && rm -rf "$DARWIN_CACHE"/com.openai.sky.CUAService* "$DARWIN_CACHE"/com.openai.chat* "$DARWIN_CACHE"/com.openai.codex* 2>/dev/null || true
  "$LSREG" -gc 2>/dev/null || true
  killall -u "$USER" cfprefsd 2>/dev/null || true
else
  echo "==> 2. 清理 Linux 隐藏运行时、缓存与状态目录..."
  rm -rf \
    "$VENDOR_ROOT" \
    "$LCU_PREFIX" \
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
    /tmp/codex-*
fi

echo "==> 3. 清理 Antigravity MCP 缓存与配置..."
rm -rf \
  "$HOME/.gemini/antigravity/mcp/lcu" \
  "$HOME/.gemini/antigravity-cli/mcp/lcu"

if command -v python3 >/dev/null 2>&1; then
  python3 -c '
import json, pathlib
for p in [pathlib.Path.home()/".gemini/config/mcp_config.json", pathlib.Path.home()/".gemini/config/hooks.json"]:
    if not p.exists(): continue
    try:
        data = json.loads(p.read_text())
    except Exception:
        continue
    changed = False
    if "mcpServers" in data and isinstance(data["mcpServers"], dict) and "lcu" in data["mcpServers"]:
        del data["mcpServers"]["lcu"]
        changed = True
    if p.name == "hooks.json" and "lcu" in data:
        del data["lcu"]
        changed = True
    if "hooks" in data and isinstance(data["hooks"], dict):
        for ev, lst in list(data["hooks"].items()):
            if not isinstance(lst, list): continue
            new_lst = [item for item in lst if "lcu" not in json.dumps(item)]
            if len(new_lst) != len(lst):
                changed = True
                if new_lst: data["hooks"][ev] = new_lst
                else: del data["hooks"][ev]
    if changed:
        p.write_text(json.dumps(data, indent=2) + "\n")
' 2>/dev/null || true
fi

echo "✅ 卸载完成：隐藏目录、LCU 实例、缓存、通信管道与系统权限已全部清理！"
