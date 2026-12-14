#!/usr/bin/env bash
# 跨平台无痕安装脚本 (macOS arm64 / Linux arm64 / Linux x86_64)
# 自动识别系统与架构，将官方 ChatGPT 运行时藏入 ~/.local/share/lcu-vendor.noindex（或 --use-system-app 原地复用），零污染安装 LCU。
set -euo pipefail

VENDOR_ROOT="${LCU_VENDOR_DIR:-$HOME/.local/share/lcu-vendor.noindex}"
LCU_PREFIX="${LCU_PREFIX:-$HOME/.local/share/lcu}"
BIN_DIR="${LCU_BIN_DIR:-$HOME/.local/bin}"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/lcu/downloads"
LCU_STAMP_FILE="$LCU_PREFIX/.portable-lcu.sha256"

# 仅在本地脚本文件运行时加载同目录 env.conf，避免 curl | bash 误加载当前工作目录文件
if [ -n "${BASH_SOURCE[0]:-}" ]; then
  SCRIPT_DIR="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P || pwd -P)"
  [ -f "$SCRIPT_DIR/env.conf" ] && . "$SCRIPT_DIR/env.conf"
else
  SCRIPT_DIR="$PWD"
fi
LCU_REPO_URL="${LCU_REPO_URL:-https://github.com/ymqy/lcu}"
CHATGPT_APPCAST_URL="${CHATGPT_APPCAST_URL:-https://persistent.oaistatic.com/codex-app-prod/appcast.xml}"
CHATGPT_DMG_URL="${CHATGPT_DMG_URL:-https://persistent.oaistatic.com/codex-app-prod/ChatGPT.dmg}"
CHATGPT_LINUX_DEB_BASE="${CHATGPT_LINUX_DEB_BASE:-https://persistent.oaistatic.com/codex-app-prod/linux/deb/latest}"
LCU_GH_PROXY="${GH_PROXY:-${LCU_GH_PROXY:-}}"
LCU_VERSION_OVERRIDE="${LCU_VERSION:-${LCU_TAG:-}}"

OFFLINE=0
INSTALL_DEPS=0
FORCE_PRIVACY=0
SKIP_PRIVACY=0
RUNTIME_ONLY=0
SKIP_APP=0
USE_SYSTEM_APP=0
FORCE=0
VERBOSE=0
NO_BIN_LINK=0
APP_ARCHIVE=""
LCU_ARCHIVE_PATH=""
CHROME_FLAG=""
AUDIO_FLAG=""
APPROVAL_MODE=""
AGENTS=()

TOTAL_STEPS=4
CURL_META_ARGS=(--connect-timeout 15 --max-time 30 --retry 3 --retry-delay 2)
CURL_DL_ARGS=(--connect-timeout 15 --speed-time 30 --speed-limit 1024 --retry 3 --retry-delay 2)
if [ -t 2 ]; then
  CURL_PROGRESS=(--progress-bar)
else
  CURL_PROGRESS=(-sS)
fi

usage() {
  cat <<'EOF'
用法: ./install.sh [选项]

自动识别当前系统与架构 (Darwin-arm64 / Linux-arm64 / Linux-x86_64)，
把官方 ChatGPT 运行包藏入 ~/.local/share/lcu-vendor.noindex（不污染应用列表/启动台），并完成 LCU 安装。

选项:
  --agent <名称>       指定要配置的 AI 客户端（可重复传，如 claude-code / codex / antigravity / devin / pi / junie / grok / omp / hermes / dsh；默认不传时自动检测本机已安装客户端并全部配置）
  --runtime-only       仅安装/更新 LCU 运行时，跳过自动检测和配置 AI 客户端
  --use-system-app     直接原地复用本机已安装的官方应用（macOS: /Applications/ChatGPT.app，Linux: /usr/lib/chatgpt），免下载 665 MB
  --app-archive <路径> 指定本地已下载的 ChatGPT 安装包（macOS .zip/.dmg 或 Linux .deb）
  --lcu-archive <路径> 指定本地已下载的 lcu-<ver>-<target>.tar.gz 发行包
  --skip-app           本地已有隐藏 ChatGPT 运行时时跳过检测与下载（快速更新 LCU）
  --force              即使本地 ChatGPT 或 LCU 版本/校验一致也强制重新下载并重装
  --chrome             启用外部 Chrome 浏览器控制支持
  --audio              启用系统音频内录支持
  --approval <ask|auto> 工具调用审批策略（默认保持客户端原设置）
  --offline            纯离线安装（读取同目录 payload/<target>/ 下的预置安装包，不联网）
  --install-deps       [仅 Linux] 若检测到缺少 X11/AT-SPI/bubblewrap 依赖库，自动调用 sudo apt-get 补齐
  --open-privacy       [仅 macOS] 强制打开分步权限引导与复检向导
  --skip-privacy       [仅 macOS] 跳过自动权限检测与系统设置引导（适用于无人值守场景）
  --no-bin-link        不在 ~/.local/bin/lcu 生成快捷启动命令
  -v, --verbose        输出底层安装与客户端配置的完整日志
  -h, --help           查看帮助

在线一键示例 (curl | bash):
  # 默认一键安装 / 更新（断点续传、自动跳过同版本、自动检测本机客户端）
  curl -fsSL https://github.com/ymqy/lcu/releases/latest/download/install.sh | bash

  # 启用 Chrome 支持并输出详细日志
  curl -fsSL https://github.com/ymqy/lcu/releases/latest/download/install.sh | bash -s -- --chrome --verbose

  # 快速仅更新 LCU（跳过 ChatGPT 运行时检测）/ 彻底无痕卸载
  curl -fsSL https://github.com/ymqy/lcu/releases/latest/download/install.sh | bash -s -- --skip-app
  curl -fsSL https://github.com/ymqy/lcu/releases/latest/download/uninstall.sh | bash

  # 本机已安装官方 ChatGPT.app 时原地复用（省去大包下载），或通过代理/固定版本安装
  curl -fsSL https://github.com/ymqy/lcu/releases/latest/download/install.sh | bash -s -- --use-system-app
  GH_PROXY="https://ghfast.top/" curl -fsSL https://ghfast.top/https://github.com/ymqy/lcu/releases/latest/download/install.sh | bash
  LCU_VERSION="v0.17.0" curl -fsSL https://github.com/ymqy/lcu/releases/latest/download/install.sh | bash
EOF
}

step() {
  printf '\n[%s/%s] %s\n' "$1" "$TOTAL_STEPS" "$2"
}

info() {
  printf '  -> %s\n' "$*"
}

ok() {
  printf '  ✅ %s\n' "$*"
}

warn() {
  printf '  ⚠️  %s\n' "$*" >&2
}

die() {
  printf '\n❌ 错误: %s\n' "$*" >&2
  exit 1
}

net_die() {
  printf '\n❌ 网络请求失败: %s\n' "$*" >&2
  printf '   💡 排查建议:\n' >&2
  printf '      1. 如访问 GitHub / OpenAI CDN 较慢或超时，可设置代理: export HTTPS_PROXY=http://127.0.0.1:7890\n' >&2
  printf '      2. GitHub 发行包可设置加速镜像前缀: GH_PROXY="https://ghfast.top/" curl -fsSL ...\n' >&2
  printf '      3. 或提前手动下载后离线安装: --app-archive <路径> --lcu-archive <路径>\n' >&2
  exit 1
}

has_tty() {
  ( : </dev/tty ) 2>/dev/null
}

github_url() {
  local url="$1"
  local proxy="${LCU_GH_PROXY%/}"
  if [ -n "$proxy" ]; then
    case "$url" in
      "$proxy"/*) printf '%s\n' "$url" ;;
      https://github.com/*|http://github.com/*) printf '%s/%s\n' "$proxy" "$url" ;;
      *) printf '%s\n' "$url" ;;
    esac
  else
    printf '%s\n' "$url"
  fi
}

file_size() {
  local p="$1"
  [ -f "$p" ] || { printf '0\n'; return 0; }
  if [ "$OS_NAME" = "Darwin" ]; then
    stat -f '%z' "$p" 2>/dev/null || wc -c < "$p" | tr -d ' '
  else
    stat -c '%s' "$p" 2>/dev/null || wc -c < "$p" | tr -d ' '
  fi
}

sha256_file() {
  if [ "$OS_NAME" = "Darwin" ]; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

sha256_verify() {
  if [ "$OS_NAME" = "Darwin" ]; then
    shasum -a 256 -c "$1"
  else
    sha256sum -c "$1"
  fi
}

realpath_portable() {
  local target="$1"
  [ -e "$target" ] || [ -L "$target" ] || return 1
  while [ -L "$target" ]; do
    local link dir
    link="$(readlink -- "$target")" || return 1
    case "$link" in
      /*) target="$link" ;;
      *)
        case "$target" in
          */*) dir="${target%/*}" ;;
          *) dir="." ;;
        esac
        target="${dir:-/}/$link"
        ;;
    esac
  done
  if [ -d "$target" ]; then
    (cd -P -- "$target" 2>/dev/null && pwd -P)
  else
    local base dir
    case "$target" in
      */*) dir="${target%/*}"; base="${target##*/}" ;;
      *) dir="."; base="$target" ;;
    esac
    dir="$(cd -P -- "${dir:-/}" 2>/dev/null && pwd -P)" || return 1
    if [ "$dir" = "/" ]; then
      printf '/%s\n' "$base"
    else
      printf '%s/%s\n' "$dir" "$base"
    fi
  fi
}

header_content_length() {
  tr -d '\r' | awk -F': *' '
    /^HTTP\/[0-9]/ { cl = ""; next }
    tolower($1) == "content-length" { cl = $2 }
    END {
      gsub(/[^0-9]/, "", cl)
      if (cl != "") print cl
    }
  '
}

http_stamp() {
  tr -d '\r' | awk -F': *' '
    /^HTTP\/[0-9]/ { etag = ""; lm = ""; cl = ""; next }
    { key = tolower($1); sub(/^[^:]*:[[:space:]]*/, "", $0) }
    key == "etag" { etag = $0 }
    key == "last-modified" { lm = $0 }
    key == "content-length" { cl = $0 }
    END {
      if (etag != "") print etag
      else if (lm != "" || cl != "") print lm "|" cl
    }
  '
}

while [ $# -gt 0 ]; do
  case "$1" in
    --agent)
      [ $# -ge 2 ] || die "--agent 需要指定客户端名称"
      AGENTS+=("$2")
      shift 2
      ;;
    --agent=*)
      AGENTS+=("${1#--agent=}")
      shift
      ;;
    --app-archive)
      [ $# -ge 2 ] || die "--app-archive 需要文件路径"
      APP_ARCHIVE="$2"
      shift 2
      ;;
    --app-archive=*)
      APP_ARCHIVE="${1#--app-archive=}"
      shift
      ;;
    --lcu-archive)
      [ $# -ge 2 ] || die "--lcu-archive 需要文件路径"
      LCU_ARCHIVE_PATH="$2"
      shift 2
      ;;
    --lcu-archive=*)
      LCU_ARCHIVE_PATH="${1#--lcu-archive=}"
      shift
      ;;
    --chrome)
      CHROME_FLAG="--chrome"
      shift
      ;;
    --audio)
      AUDIO_FLAG="--audio"
      shift
      ;;
    --approval)
      [ $# -ge 2 ] || die "--approval 需要指定 ask 或 auto"
      APPROVAL_MODE="$2"
      shift 2
      ;;
    --approval=*)
      APPROVAL_MODE="${1#--approval=}"
      shift
      ;;
    --offline)
      OFFLINE=1
      shift
      ;;
    --install-deps)
      INSTALL_DEPS=1
      shift
      ;;
    --open-privacy)
      FORCE_PRIVACY=1
      shift
      ;;
    --skip-privacy)
      SKIP_PRIVACY=1
      shift
      ;;
    --runtime-only)
      RUNTIME_ONLY=1
      shift
      ;;
    --skip-app)
      SKIP_APP=1
      shift
      ;;
    --use-system-app)
      USE_SYSTEM_APP=1
      shift
      ;;
    --force)
      FORCE=1
      shift
      ;;
    -v|--verbose)
      VERBOSE=1
      shift
      ;;
    --no-bin-link)
      NO_BIN_LINK=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "未知参数: $1（运行 ./install.sh --help 查看用法）"
      ;;
  esac
done

if [ "$RUNTIME_ONLY" -eq 1 ] && [ "${#AGENTS[@]}" -gt 0 ]; then
  die "--runtime-only 不能与 --agent 同时使用"
fi
if [ "$USE_SYSTEM_APP" -eq 1 ] && [ -n "$APP_ARCHIVE" ]; then
  die "--use-system-app 不能与 --app-archive 同时使用"
fi
if [ "$USE_SYSTEM_APP" -eq 1 ] && [ "$SKIP_APP" -eq 1 ]; then
  die "--use-system-app 不能与 --skip-app 同时使用"
fi
if [ -n "$APP_ARCHIVE" ] && [ ! -f "$APP_ARCHIVE" ]; then
  die "未找到指定的 ChatGPT 安装包: $APP_ARCHIVE"
fi
if [ -n "$LCU_ARCHIVE_PATH" ] && [ ! -f "$LCU_ARCHIVE_PATH" ]; then
  die "未找到指定的 LCU 发行包: $LCU_ARCHIVE_PATH"
fi

if [ "$(id -u)" -eq 0 ]; then
  die "请直接使用日常桌面普通用户运行此脚本，不要加 sudo（Linux 缺系统依赖时传 --install-deps 会按需提权）。"
fi

# [1/4] 检查平台与运行环境
step 1 "检查平台与运行环境"
OS_NAME="$(uname -s)"
ARCH_NAME="$(uname -m)"
case "${OS_NAME}-${ARCH_NAME}" in
  Darwin-arm64)
    TARGET="darwin-arm64"
    DEB_ARCH=""
    SYSTEM_APP_PATH="/Applications/ChatGPT.app"
    APP_PATH="$VENDOR_ROOT/ChatGPT.app"
    ;;
  Linux-aarch64|Linux-arm64)
    TARGET="linux-arm64"
    DEB_ARCH="arm64"
    SYSTEM_APP_PATH="/usr/lib/chatgpt"
    APP_PATH="$VENDOR_ROOT/chatgpt"
    ;;
  Linux-x86_64|Linux-amd64)
    TARGET="linux-x64"
    DEB_ARCH="amd64"
    SYSTEM_APP_PATH="/usr/lib/chatgpt"
    APP_PATH="$VENDOR_ROOT/chatgpt"
    ;;
  Darwin-x86_64)
    die "不支持 Intel Mac (Darwin-x86_64)：官方 Computer Use 与 LCU 仅支持 Apple Silicon (arm64)。"
    ;;
  *)
    die "不支持的系统或架构: ${OS_NAME}-${ARCH_NAME}（仅支持 Darwin-arm64、Linux-arm64、Linux-x86_64）。"
    ;;
esac

if [ "$USE_SYSTEM_APP" -eq 1 ]; then
  [ -d "$SYSTEM_APP_PATH" ] || die "指定了 --use-system-app，但未找到系统已安装的官方 ChatGPT 应用: $SYSTEM_APP_PATH"
  APP_PATH="$SYSTEM_APP_PATH"
fi

ok "平台识别完成: ${OS_NAME} (${ARCH_NAME}) -> ${TARGET}"

# macOS 用户名长度预检（官方 SkyComputerUseService Socket 路径硬上限 103 字节）
if [ "$OS_NAME" = "Darwin" ]; then
  SOCK_TEST="$HOME/Library/Group Containers/2DC432GLL2.com.openai.sky.CUAService/IPC/computeruse.sock"
  SOCK_LEN=$(printf '%s' "$SOCK_TEST" | wc -c | tr -d ' ')
  if [ "$SOCK_LEN" -gt 103 ]; then
    die "当前用户主目录路径过长（Socket 路径 ${SOCK_LEN} 字节 > macOS 上限 103 字节），请使用短用户名（<= 13 字符）。"
  fi
fi

# Linux 系统库与目录权限预检（LCU 要求从 / 到运行时的用户目录不能开启组写/全局写权限）
LINUX_SYSTEM_PKGS=(
  at-spi2-core bubblewrap ca-certificates dbus-x11 ffmpeg
  libasound2t64 libatk-bridge2.0-0t64 libatk1.0-0t64 libatspi2.0-0t64
  libc6 libcairo2 libcups2t64 libdbus-1-3 libdrm2 libexpat1
  libgbm1 libgcc-s1 libgdk-pixbuf-2.0-0 libgl1 libglib2.0-bin
  libglib2.0-0t64 libgtk-3-0t64 libnotify4 libnspr4 libnss3
  libpango-1.0-0 libssl3t64 libstdc++6 libtss2-esys-3.0.2-0t64
  libtss2-mu-4.0.1-0t64 libtss2-tcti-device0t64 libudev1 libusb-1.0-0
  libx11-6 libx11-xcb1 libxcb-dri3-0 libxcb1 libxcomposite1
  libxdamage1 libxext6 libxfixes3 libxi6 libxkbcommon0 libxrandr2
  libxtst6 mesa-vulkan-drivers pulseaudio pulseaudio-utils
  x11-utils xdg-utils xz-utils
)

if [ "$OS_NAME" = "Linux" ]; then
  if command -v dpkg-query >/dev/null 2>&1; then
    MISSING_PKGS=()
    for pkg in "${LINUX_SYSTEM_PKGS[@]}"; do
      if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "install ok installed"; then
        MISSING_PKGS+=("$pkg")
      fi
    done
    if [ "${#MISSING_PKGS[@]}" -gt 0 ]; then
      if [ "$INSTALL_DEPS" -eq 1 ]; then
        info "正在通过 sudo apt-get 补齐缺失的 ${#MISSING_PKGS[@]} 个 Linux 系统运行库..."
        sudo apt-get update && sudo apt-get install -y "${MISSING_PKGS[@]}"
      else
        warn "检测到部分 Linux 系统库未安装 (${MISSING_PKGS[0]} 等共 ${#MISSING_PKGS[@]} 个)。若稍后校验报错，可重跑并加上 --install-deps。"
      fi
    fi
  fi
fi

WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/lcu-portable.XXXXXX")"
MOUNT_DIR=""
ACTIVE_BG_PID=""
cleanup() {
  local rc=$?
  if [ -n "${ACTIVE_BG_PID:-}" ]; then
    kill "$ACTIVE_BG_PID" 2>/dev/null || true
    wait "$ACTIVE_BG_PID" 2>/dev/null || true
    ACTIVE_BG_PID=""
  fi
  if [ -n "${MOUNT_DIR:-}" ] && [ -d "$MOUNT_DIR" ]; then
    hdiutil detach "$MOUNT_DIR" -quiet 2>/dev/null || hdiutil detach -force "$MOUNT_DIR" -quiet 2>/dev/null || true
  fi
  rm -rf "$WORK_TMP"
  exit "$rc"
}
on_signal() {
  printf '\n' >&2
  exit 130
}
trap cleanup EXIT
trap on_signal INT TERM

run_logged() {
  local label="$1"
  local log_path="$2"
  shift 2
  if [ "$VERBOSE" -eq 1 ]; then
    info "$label"
    "$@"
    return $?
  fi
  if "$@" >"$log_path" 2>&1; then
    return 0
  else
    local rc=$?
    warn "${label} 失败 (退出码: $rc)，详细日志如下："
    sed 's/^/     /' "$log_path" >&2 || true
    return "$rc"
  fi
}

run_with_spinner() {
  local msg="$1"
  shift
  if [ "$VERBOSE" -eq 1 ] || [ ! -t 1 ]; then
    info "$msg"
    "$@"
    return $?
  fi
  local log_file
  log_file="$(mktemp "$WORK_TMP/spinner.XXXXXX")"
  "$@" >"$log_file" 2>&1 &
  local pid=$!
  ACTIVE_BG_PID="$pid"
  local frames='|/-\'
  local i=0
  local start_ts
  start_ts="$(date +%s)"
  while kill -0 "$pid" 2>/dev/null; do
    local now_ts elapsed ch
    now_ts="$(date +%s)"
    elapsed=$((now_ts - start_ts))
    ch="${frames:$((i % 4)):1}"
    printf '\r  [%s] %s (%ss)...' "$ch" "$msg" "$elapsed"
    i=$((i + 1))
    sleep 0.2
  done
  local rc=0
  wait "$pid" || rc=$?
  ACTIVE_BG_PID=""
  printf '\r\033[K'
  if [ "$rc" -eq 0 ]; then
    local end_ts
    end_ts="$(date +%s)"
    ok "${msg} 完成 ($((end_ts - start_ts))s)"
    rm -f "$log_file"
    return 0
  else
    warn "${msg} 失败 (退出码: $rc)，详细日志如下："
    sed 's/^/     /' "$log_file" >&2 || true
    rm -f "$log_file"
    return "$rc"
  fi
}

download_resumable() {
  local url="$1"
  local dest="$2"
  local header_out="${3:-}"
  local expected_len="${4:-}"
  mkdir -p "$(dirname "$dest")"
  local header_args=()
  if [ -n "$header_out" ]; then
    header_args=(-D "$header_out")
  fi

  local local_size
  local_size="$(file_size "$dest")"
  if [ "$local_size" -gt 0 ]; then
    local remote_len="$expected_len"
    if [ -z "$remote_len" ] || [ -n "$header_out" ]; then
      local head_tmp="$WORK_TMP/head.headers"
      rm -f "$head_tmp"
      if curl -fsSI -L "${CURL_META_ARGS[@]}" -D "$head_tmp" -o /dev/null "$url" 2>/dev/null; then
        if [ -n "$header_out" ] && [ -s "$head_tmp" ]; then
          cp "$head_tmp" "$header_out"
        fi
        if [ -z "$remote_len" ] && [ -s "$head_tmp" ]; then
          remote_len="$(header_content_length < "$head_tmp" || true)"
        fi
      fi
    fi

    if [ -n "$remote_len" ] && [ "$remote_len" -gt 0 ] 2>/dev/null; then
      if [ "$local_size" -eq "$remote_len" ]; then
        ok "复用完整本地缓存: ${dest##*/} (${local_size} 字节)"
        return 0
      elif [ "$local_size" -gt "$remote_len" ]; then
        warn "本地缓存大小异常 (${local_size} > ${remote_len} 字节)，正在清理并重新下载..."
        rm -f "$dest"
      else
        info "检测到未完成下载 (${local_size}/${remote_len} 字节)，正在断点续传: ${dest##*/}"
        if curl -fL -C - "${CURL_DL_ARGS[@]}" "${CURL_PROGRESS[@]}" ${header_args[@]+"${header_args[@]}"} -o "$dest" "$url"; then
          return 0
        fi
        warn "断点续传失败，清理残片缓存后重试完整下载..."
        rm -f "$dest"
      fi
    else
      info "检测到未完成下载 (${local_size} 字节)，尝试断点续传: ${dest##*/}"
      if curl -fL -C - "${CURL_DL_ARGS[@]}" "${CURL_PROGRESS[@]}" ${header_args[@]+"${header_args[@]}"} -o "$dest" "$url"; then
        return 0
      fi
      warn "断点续传失败，清理残片缓存后重试完整下载..."
      rm -f "$dest"
    fi
  fi

  curl -fL "${CURL_DL_ARGS[@]}" "${CURL_PROGRESS[@]}" ${header_args[@]+"${header_args[@]}"} -o "$dest" "$url"
}

list_matching_pids_by_comm() {
  local uid
  uid="$(id -u)"
  /bin/ps -ww -u "$uid" -o pid=,comm= 2>/dev/null | awk -v self="$$" '
    {
      pid = $1
      sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "", $0)
      if (pid != self && pid > 1 && ($0 ~ /\/(SkyComputerUseService|CUALockScreenGuardian|SkyComputerUseClient)$/ || $0 == "SkyComputerUseService" || $0 == "CUALockScreenGuardian" || $0 == "SkyComputerUseClient")) {
        print pid
      }
    }
  ' || true
}

restart_sky_service() {
  [ "$OS_NAME" = "Darwin" ] || return 0
  local killed=0
  if pkill -TERM -x SkyComputerUseService 2>/dev/null; then
    killed=1
  fi
  if pkill -TERM -x CUALockScreenGuardian 2>/dev/null; then
    killed=1
  fi
  pkill -TERM -x SkyComputerUseClient 2>/dev/null || true

  local extra_pids
  extra_pids="$(list_matching_pids_by_comm)"
  if [ -n "$extra_pids" ]; then
    # shellcheck disable=SC2086
    kill -TERM $extra_pids 2>/dev/null || true
    killed=1
  fi

  if [ "$killed" -eq 1 ]; then
    local waited=0
    while [ "$waited" -lt 10 ]; do
      if ! pgrep -x SkyComputerUseService >/dev/null 2>&1; then
        local left
        left="$(/bin/ps -ww -u "$(id -u)" -o pid=,comm= 2>/dev/null | awk -v self="$$" '
          {
            pid = $1
            sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "", $0)
            if (pid != self && pid > 1 && ($0 ~ /\/SkyComputerUseService$/ || $0 == "SkyComputerUseService")) print pid
          }
        ' || true)"
        [ -n "$left" ] || break
      fi
      sleep 0.2
      waited=$((waited + 1))
    done
  fi
}

stop_app_processes() {
  local target_dir="$1"
  [ -d "$target_dir" ] || return 0
  local real_dir
  real_dir="$(realpath_portable "$target_dir" 2>/dev/null || printf '%s' "$target_dir")"
  local pids=""
  if [ "$OS_NAME" = "Darwin" ]; then
    restart_sky_service
    local uid
    uid="$(id -u)"
    pids="$(/bin/ps -ww -u "$uid" -o pid=,comm= 2>/dev/null | awk -v dir="$real_dir/" -v raw="$target_dir/" -v self="$$" '
      {
        pid = $1
        sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "", $0)
        if (pid != self && pid > 1 && (index($0, dir) == 1 || index($0, raw) == 1)) print pid
      }
    ' || true)"
  else
    local p exe pid
    for p in /proc/[0-9]*/exe; do
      [ -L "$p" ] || continue
      pid="${p#/proc/}"
      pid="${pid%/exe}"
      [ "$pid" != "$$" ] || continue
      exe="$(readlink "$p" 2>/dev/null || true)"
      case "$exe" in
        "$real_dir"/*|"$target_dir"/*) pids="${pids:+$pids }$pid" ;;
      esac
    done
    if [ -z "$pids" ]; then
      local uid
      uid="$(id -u)"
      pids="$(ps -ww -u "$uid" -o pid=,comm= 2>/dev/null | awk -v dir="$real_dir/" -v raw="$target_dir/" -v self="$$" '
        {
          pid = $1
          sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "", $0)
          if (pid != self && pid > 1 && (index($0, dir) == 1 || index($0, raw) == 1)) print pid
        }
      ' || true)"
    fi
  fi
  if [ -n "$pids" ]; then
    # shellcheck disable=SC2086
    kill -TERM $pids 2>/dev/null || true
    sleep 0.5
  fi
}

PAYLOAD_DIR="$SCRIPT_DIR/payload/$TARGET"
if [ "$USE_SYSTEM_APP" -eq 0 ]; then
  mkdir -p "$VENDOR_ROOT"
fi

if [ "$OS_NAME" = "Linux" ]; then
  for dir in "$HOME" "$HOME/.local" "$HOME/.local/share" "$VENDOR_ROOT"; do
    if [ -d "$dir" ] && [ "$(stat -c '%u' "$dir")" = "$(id -u)" ]; then
      chmod go-w "$dir"
    fi
  done
fi

# [2/4] 获取并静默解包官方 ChatGPT 运行时到 .noindex 隐藏目录（或原地复用）
step 2 "准备官方 ChatGPT 运行时"

install_mac_app() {
  local zip_src="" dmg_src="" zip_from_cache=0 dmg_from_cache=0
  if [ -n "$APP_ARCHIVE" ]; then
    case "$APP_ARCHIVE" in
      *.zip) zip_src="$APP_ARCHIVE" ;;
      *.dmg) dmg_src="$APP_ARCHIVE" ;;
      *) die "--app-archive 在 macOS 上需为 .zip 或 .dmg 文件" ;;
    esac
  elif [ -d "$PAYLOAD_DIR" ]; then
    zip_src="$(find "$PAYLOAD_DIR" -maxdepth 1 -name 'ChatGPT-darwin-arm64*.zip' | head -n 1 || true)"
    dmg_src="$(find "$PAYLOAD_DIR" -maxdepth 1 -name 'ChatGPT*.dmg' | head -n 1 || true)"
  fi

  if [ -z "$zip_src" ] && [ -z "$dmg_src" ]; then
    [ "$OFFLINE" -eq 0 ] || die "离线模式下未找到本地安装包"
    [ -n "${CHATGPT_APPCAST_URL:-}" ] || [ -n "${CHATGPT_DMG_URL:-}" ] || die "请先配置 env.conf 下载源或通过 --app-archive 传入安装包"
    local zip_url="" zip_len="" remote_ver=""
    if [ -n "${CHATGPT_APPCAST_URL:-}" ]; then
      info "正在查询官方 macOS 最新版本源..."
      local appcast_xml enclosure_line
      appcast_xml="$(curl -fsSL "${CURL_META_ARGS[@]}" "$CHATGPT_APPCAST_URL" 2>/dev/null || true)"
      enclosure_line="$(printf '%s\n' "$appcast_xml" | grep -E 'ChatGPT-darwin-arm64-[0-9.]+\.zip' | head -n 1 || true)"
      zip_url="$(printf '%s\n' "$enclosure_line" | grep -Eo 'https://[^"'"'"'<> ]+ChatGPT-darwin-arm64-[0-9.]+\.zip' | head -n 1 || true)"
      zip_len="$(printf '%s\n' "$enclosure_line" | sed -nE 's/.*length=["'"'"']([0-9]+)["'"'"'].*/\1/p' | head -n 1 || true)"
    fi
    if [ -n "$zip_url" ]; then
      remote_ver="${zip_url##*ChatGPT-darwin-arm64-}"
      remote_ver="${remote_ver%.zip}"
      if [ "$FORCE" -eq 0 ] && [ -d "$APP_PATH" ]; then
        local local_ver
        local_ver="$(defaults read "$APP_PATH/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || defaults read "$APP_PATH/Contents/Info.plist" CFBundleVersion 2>/dev/null || true)"
        if [ -n "$local_ver" ] && [ "$local_ver" = "$remote_ver" ]; then
          ok "本地 ChatGPT.app ($local_ver) 已是最新版，跳过下载与解包（加 --force 可强制重装）"
          return 0
        fi
      fi
      mkdir -p "$CACHE_DIR"
      local cache_zip="$CACHE_DIR/ChatGPT-darwin-arm64-${remote_ver}.zip"
      local old_cache
      for old_cache in "$CACHE_DIR"/ChatGPT-darwin-arm64-*.zip "$CACHE_DIR"/ChatGPT.dmg; do
        [ -e "$old_cache" ] || continue
        [ "$old_cache" = "$cache_zip" ] || rm -f "$old_cache"
      done
      info "正在下载官方免挂载压缩包: ${zip_url##*/} ..."
      if ! download_resumable "$zip_url" "$cache_zip" "" "$zip_len"; then
        net_die "下载 ${zip_url##*/} 失败（已保留局部缓存，重跑脚本可断点续传）"
      fi
      zip_src="$cache_zip"
      zip_from_cache=1
    elif [ -n "${CHATGPT_DMG_URL:-}" ]; then
      mkdir -p "$CACHE_DIR"
      local cache_dmg="$CACHE_DIR/ChatGPT.dmg"
      info "未从 appcast 获取到压缩包，正在下载官方镜像: ChatGPT.dmg ..."
      if ! download_resumable "$CHATGPT_DMG_URL" "$cache_dmg"; then
        net_die "下载 ChatGPT.dmg 失败（已保留局部缓存，重跑脚本可断点续传）"
      fi
      dmg_src="$cache_dmg"
      dmg_from_cache=1
    else
      net_die "无法从 $CHATGPT_APPCAST_URL 获取 macOS 下载地址"
    fi
  fi

  rm -rf "$APP_PATH.staging"
  mkdir -p "$APP_PATH.staging"
  if [ -n "$zip_src" ]; then
    run_with_spinner "正在使用 ditto 解压官方签名包到隐藏目录" ditto -x -k "$zip_src" "$APP_PATH.staging" || die "解压 $zip_src 失败"
    [ -d "$APP_PATH.staging/ChatGPT.app" ] || die "压缩包中未找到 ChatGPT.app"
  else
    info "正在静默挂载 ChatGPT.dmg（无弹窗）并提取到隐藏目录..."
    MOUNT_DIR="$WORK_TMP/dmg_mnt"
    mkdir -p "$MOUNT_DIR"
    hdiutil attach -nobrowse -readonly -mountpoint "$MOUNT_DIR" "$dmg_src" >/dev/null
    run_with_spinner "正在复制 ChatGPT.app 到隐藏目录" ditto "$MOUNT_DIR/ChatGPT.app" "$APP_PATH.staging/ChatGPT.app" || die "从 DMG 复制 ChatGPT.app 失败"
    hdiutil detach "$MOUNT_DIR" -quiet || true
    MOUNT_DIR=""
  fi

  run_with_spinner "正在验证 OpenAI 官方签名完整性" /usr/bin/codesign --verify --deep --strict "$APP_PATH.staging/ChatGPT.app" || die "OpenAI 官方签名校验未通过"
  stop_app_processes "$APP_PATH"
  rm -rf "$APP_PATH.old"
  if [ -d "$APP_PATH" ]; then
    mv "$APP_PATH" "$APP_PATH.old"
  fi
  if mv "$APP_PATH.staging/ChatGPT.app" "$APP_PATH"; then
    rm -rf "$APP_PATH.old"
  else
    [ -d "$APP_PATH.old" ] && mv "$APP_PATH.old" "$APP_PATH" || true
    die "替换 $APP_PATH 失败，已恢复旧版本。"
  fi
  rm -rf "$APP_PATH.staging"
  [ "$zip_from_cache" -eq 1 ] && rm -f "$zip_src"
  [ "$dmg_from_cache" -eq 1 ] && rm -f "$dmg_src"
  return 0
}

install_linux_app() {
  local deb_src="$APP_ARCHIVE"
  local deb_from_cache=0
  local downloaded_stamp=""
  local stamp_file="$VENDOR_ROOT/.linux-deb-stamp-${DEB_ARCH}"
  if [ -z "$deb_src" ] && [ -d "$PAYLOAD_DIR" ]; then
    deb_src="$(find "$PAYLOAD_DIR" -maxdepth 1 -name "chatgpt*_${DEB_ARCH}.deb" | head -n 1 || true)"
  fi

  if [ -z "$deb_src" ]; then
    [ "$OFFLINE" -eq 0 ] || die "离线模式下未找到 $PAYLOAD_DIR/chatgpt*_${DEB_ARCH}.deb"
    [ -n "${CHATGPT_LINUX_DEB_BASE:-}" ] || die "请先配置 env.conf 中的 CHATGPT_LINUX_DEB_BASE 或通过 --app-archive 传入 .deb 包"
    local deb_url="${CHATGPT_LINUX_DEB_BASE%/}/chatgpt_${DEB_ARCH}.deb"
    if [ "$FORCE" -eq 0 ] && [ -d "$APP_PATH" ] && [ -f "$stamp_file" ]; then
      local local_stamp remote_stamp
      remote_stamp="$(curl -fsSI -L "${CURL_META_ARGS[@]}" "$deb_url" 2>/dev/null | http_stamp || true)"
      local_stamp="$(cat "$stamp_file" 2>/dev/null || true)"
      if [ -n "$remote_stamp" ] && [ "$remote_stamp" = "$local_stamp" ]; then
        ok "本地 Linux ChatGPT 运行时已是最新版，跳过下载与解包（加 --force 可强制重装）"
        return 0
      fi
    fi
    mkdir -p "$CACHE_DIR"
    local cache_deb="$CACHE_DIR/chatgpt_${DEB_ARCH}.deb"
    info "正在下载官方 Linux (${DEB_ARCH}) 安装包: ${deb_url##*/} ..."
    rm -f "$WORK_TMP/deb.headers"
    if ! download_resumable "$deb_url" "$cache_deb" "$WORK_TMP/deb.headers"; then
      net_die "下载 ${deb_url##*/} 失败（已保留局部缓存，重跑脚本可断点续传）"
    fi
    deb_src="$cache_deb"
    deb_from_cache=1
    if [ -s "$WORK_TMP/deb.headers" ]; then
      downloaded_stamp="$(http_stamp < "$WORK_TMP/deb.headers" || true)"
    fi
  fi

  local extract_dir="$WORK_TMP/deb_extract"
  mkdir -p "$extract_dir"
  if command -v dpkg-deb >/dev/null 2>&1; then
    run_with_spinner "正在静态解包 .deb 到隐藏目录" dpkg-deb -x "$deb_src" "$extract_dir" || die "dpkg-deb 解包失败"
  elif command -v ar >/dev/null 2>&1; then
    unpack_deb_ar() {
      (
        cd "$1"
        ar x "$2"
        tar -xf data.tar.*
      )
    }
    run_with_spinner "正在静态解包 .deb 到隐藏目录" unpack_deb_ar "$extract_dir" "$deb_src" || die "ar/tar 解包失败"
  else
    die "系统缺少 dpkg-deb 或 ar（binutils），无法解包 .deb 文件"
  fi

  [ -d "$extract_dir/usr/lib/chatgpt" ] || die ".deb 包结构异常：未找到 usr/lib/chatgpt"
  chmod -R go-w "$extract_dir/usr/lib/chatgpt"
  stop_app_processes "$APP_PATH"
  rm -rf "$APP_PATH.old"
  if [ -d "$APP_PATH" ]; then
    mv "$APP_PATH" "$APP_PATH.old"
  fi
  if mv "$extract_dir/usr/lib/chatgpt" "$APP_PATH"; then
    rm -rf "$APP_PATH.old"
  else
    [ -d "$APP_PATH.old" ] && mv "$APP_PATH.old" "$APP_PATH" || true
    die "替换 $APP_PATH 失败，已恢复旧版本。"
  fi
  if [ -n "$downloaded_stamp" ]; then
    printf '%s\n' "$downloaded_stamp" > "$stamp_file"
  else
    rm -f "$stamp_file"
  fi
  [ "$deb_from_cache" -eq 1 ] && rm -f "$deb_src"
  return 0
}

WAS_INSTALLED=0
if [ -d "$APP_PATH" ]; then
  WAS_INSTALLED=1
fi

if [ "$USE_SYSTEM_APP" -eq 1 ]; then
  ok "原地复用系统已安装的官方 ChatGPT 应用: $APP_PATH"
elif [ "$SKIP_APP" -eq 1 ]; then
  if [ -d "$APP_PATH" ]; then
    ok "已跳过 ChatGPT 运行时更新（--skip-app），复用路径: $APP_PATH"
  else
    die "指定了 --skip-app，但未找到本地运行时目录: $APP_PATH"
  fi
elif [ "$OS_NAME" = "Darwin" ]; then
  install_mac_app
else
  install_linux_app
fi

# [3/4] 获取、校验并安装对应架构的 LCU 发行包
step 3 "安装 / 更新 LCU 本体"

lcu_is_up_to_date() {
  local expected_sha="$1"
  [ "$FORCE" -eq 0 ] || return 1
  [ -n "$expected_sha" ] || return 1
  [ -x "$LCU_PREFIX/current/bin/lcu" ] || return 1
  [ -f "$LCU_STAMP_FILE" ] || return 1
  local installed_sha
  installed_sha="$(awk '{print $1; exit}' "$LCU_STAMP_FILE" 2>/dev/null || true)"
  [ "$installed_sha" = "$expected_sha" ] || return 1
  [ -L "$LCU_PREFIX/current/app" ] || return 1
  local linked_app expected_app
  linked_app="$(realpath_portable "$LCU_PREFIX/current/app" 2>/dev/null || true)"
  expected_app="$(realpath_portable "$APP_PATH" 2>/dev/null || true)"
  [ -n "$linked_app" ] && [ "$linked_app" = "$expected_app" ] || return 1
  "$LCU_PREFIX/current/bin/lcu" --version >/dev/null 2>&1 || return 1
  return 0
}

LCU_TAR="$LCU_ARCHIVE_PATH"
LCU_SHA=""
LCU_TAG=""
REMOTE_LCU_SHA=""
SKIP_LCU_INSTALL=0

if [ -z "$LCU_TAR" ] && [ -d "$PAYLOAD_DIR" ]; then
  LCU_TAR="$(find "$PAYLOAD_DIR" -maxdepth 1 -name "lcu-*-${TARGET}.tar.gz" | head -n 1 || true)"
fi
[ -n "$LCU_TAR" ] && [ -f "${LCU_TAR}.sha256" ] && LCU_SHA="${LCU_TAR}.sha256"

if [ -z "$LCU_TAR" ]; then
  [ "$OFFLINE" -eq 0 ] || die "离线模式下未找到 $PAYLOAD_DIR/lcu-*-${TARGET}.tar.gz"
  [ -n "${LCU_REPO_URL:-}" ] || die "请配置 env.conf 中的 LCU_REPO_URL 或通过 --lcu-archive 传入发行包"
  if [ -n "$LCU_VERSION_OVERRIDE" ]; then
    case "$LCU_VERSION_OVERRIDE" in
      v*) LCU_TAG="$LCU_VERSION_OVERRIDE" ;;
      *) LCU_TAG="v$LCU_VERSION_OVERRIDE" ;;
    esac
    info "使用指定 LCU 版本: ${LCU_TAG}"
  else
    info "正在查询 LCU 最新发行版本..."
    LCU_REDIRECT="$(curl -fsSI "${CURL_META_ARGS[@]}" -o /dev/null -w '%{redirect_url}' "${LCU_REPO_URL%/}/releases/latest" 2>/dev/null || true)"
    LCU_TAG="${LCU_REDIRECT##*/}"
    case "$LCU_TAG" in
      v[0-9]*) ;;
      *)
        if [ -n "$LCU_GH_PROXY" ]; then
          PROXY_LATEST_URL="$(github_url "${LCU_REPO_URL%/}/releases/latest")"
          LCU_REDIRECT="$(curl -fsSI "${CURL_META_ARGS[@]}" -o /dev/null -w '%{redirect_url}' "$PROXY_LATEST_URL" 2>/dev/null || true)"
          LCU_TAG="${LCU_REDIRECT##*/}"
          case "$LCU_TAG" in
            v[0-9]*) ;;
            *)
              LCU_REDIRECT="$(curl -fsSIL "${CURL_META_ARGS[@]}" -o /dev/null -w '%{url_effective}' "$PROXY_LATEST_URL" 2>/dev/null || true)"
              LCU_TAG="${LCU_REDIRECT##*/}"
              ;;
          esac
        fi
        ;;
    esac
    case "$LCU_TAG" in
      v[0-9]*) ;;
      *) net_die "无法解析 LCU 最新版本号（重定向结果: ${LCU_REDIRECT:-空}）" ;;
    esac
  fi

  LCU_ARCHIVE="lcu-${LCU_TAG#v}-${TARGET}.tar.gz"
  LCU_BASE_URL="${LCU_REPO_URL%/}/releases/download/${LCU_TAG}"
  mkdir -p "$WORK_TMP/lcu-dl"
  LCU_SHA_URL="$(github_url "$LCU_BASE_URL/$LCU_ARCHIVE.sha256")"
  LCU_TAR_URL="$(github_url "$LCU_BASE_URL/$LCU_ARCHIVE")"

  if ! curl -fsSL "${CURL_META_ARGS[@]}" -o "$WORK_TMP/lcu-dl/$LCU_ARCHIVE.sha256" "$LCU_SHA_URL"; then
    net_die "下载校验文件 $LCU_ARCHIVE.sha256 失败"
  fi
  REMOTE_LCU_SHA="$(awk '{print $1; exit}' "$WORK_TMP/lcu-dl/$LCU_ARCHIVE.sha256" 2>/dev/null || true)"
  if ! printf '%s' "$REMOTE_LCU_SHA" | grep -Eq '^[0-9a-fA-F]{64}$'; then
    die "远端 SHA-256 文件格式异常: ${REMOTE_LCU_SHA:-空}"
  fi

  if lcu_is_up_to_date "$REMOTE_LCU_SHA"; then
    ok "本地 LCU (${LCU_TAG}) 已是最新版且校验一致，跳过下载与重装（加 --force 可强制重装）"
    SKIP_LCU_INSTALL=1
  else
    info "正在下载 ${LCU_ARCHIVE} ..."
    if ! curl -fL "${CURL_DL_ARGS[@]}" "${CURL_PROGRESS[@]}" -o "$WORK_TMP/lcu-dl/$LCU_ARCHIVE" "$LCU_TAR_URL"; then
      net_die "下载 ${LCU_ARCHIVE} 失败"
    fi
    (
      cd "$WORK_TMP/lcu-dl"
      run_logged "校验 ${LCU_ARCHIVE} SHA-256" "$WORK_TMP/lcu-sha.log" sha256_verify "$LCU_ARCHIVE.sha256"
    ) || die "LCU 发行包 SHA-256 校验失败"
    LCU_TAR="$WORK_TMP/lcu-dl/$LCU_ARCHIVE"
  fi
elif [ -n "$LCU_SHA" ]; then
  REMOTE_LCU_SHA="$(awk '{print $1; exit}' "$LCU_SHA" 2>/dev/null || true)"
  if lcu_is_up_to_date "$REMOTE_LCU_SHA"; then
    ok "本地 LCU 已与离线校验文件一致，跳过重装（加 --force 可强制重装）"
    SKIP_LCU_INSTALL=1
  else
    info "正在校验离线包 ${LCU_TAR##*/} 的 SHA-256..."
    (
      cd "$(dirname "$LCU_TAR")"
      run_logged "校验 ${LCU_TAR##*/} SHA-256" "$WORK_TMP/lcu-sha.log" sha256_verify "$(basename "$LCU_SHA")"
    ) || die "离线 LCU 发行包 SHA-256 校验失败"
  fi
else
  REMOTE_LCU_SHA="$(sha256_file "$LCU_TAR")"
  if lcu_is_up_to_date "$REMOTE_LCU_SHA"; then
    ok "本地 LCU 已与安装包一致，跳过重装（加 --force 可强制重装）"
    SKIP_LCU_INSTALL=1
  fi
fi

if [ "$SKIP_LCU_INSTALL" -eq 0 ]; then
  mkdir -p "$WORK_TMP/lcu-src"
  tar -xzf "$LCU_TAR" -C "$WORK_TMP/lcu-src"
  LCU_EXTRACTED="$(find "$WORK_TMP/lcu-src" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
  [ -x "$LCU_EXTRACTED/scripts/install.sh" ] || die "LCU 发行包解压异常"

  INSTALL_ARGS=(--prefix "$LCU_PREFIX" --existing-app "$APP_PATH" --yes --runtime-only)
  if [ "$OS_NAME" = "Linux" ]; then
    INSTALL_ARGS+=(--skip-system)
  fi
  if [ "$OFFLINE" -eq 1 ]; then
    INSTALL_ARGS+=(--offline)
  fi

  info "正在安装 LCU 运行时到 ${LCU_PREFIX}..."
  run_logged "安装 LCU 运行时" "$WORK_TMP/lcu-install.log" "$LCU_EXTRACTED/scripts/install.sh" "${INSTALL_ARGS[@]}" || die "LCU 本体安装失败"

  INSTALLED_SHA="${REMOTE_LCU_SHA:-$(sha256_file "$LCU_TAR")}"
  printf '%s  %s  %s\n' "$INSTALLED_SHA" "${LCU_TAR##*/}" "${LCU_TAG:-local}" > "$LCU_STAMP_FILE"

  PRUNE_OUT="$("$LCU_PREFIX/current/bin/lcu" prune --yes 2>/dev/null || true)"
  if printf '%s\n' "$PRUNE_OUT" | grep -q '^Removed '; then
    PRUNE_SUMMARY="$(printf '%s\n' "$PRUNE_OUT" | grep '^Total:' | tail -n 1 || true)"
    ok "已自动清理过期 LCU 旧版本目录${PRUNE_SUMMARY:+ (${PRUNE_SUMMARY})}"
  else
    ok "LCU 本体安装完成"
  fi
fi

if [ "$NO_BIN_LINK" -eq 0 ]; then
  mkdir -p "$BIN_DIR"
  ln -sfn "$LCU_PREFIX/current/bin/lcu" "$BIN_DIR/lcu"
fi

detect_local_agents() {
  local node_bin
  node_bin="$(tr -d '\r\n' < "$LCU_PREFIX/current/node-path" 2>/dev/null || true)"
  [ -x "$node_bin" ] || return 1
  "$node_bin" --input-type=module - "$LCU_PREFIX/current/lcu/setup.mjs" <<'NODE'
import { homedir } from 'node:os';
import { pathToFileURL } from 'node:url';

const { detect } = await import(pathToFileURL(process.argv[2]).href);
const found = detect(homedir(), process.env);
if (found.length) process.stdout.write(found.join(',') + '\n');
NODE
}

# [4/4] 配置 AI 客户端与权限检查
step 4 "配置 AI 客户端与权限检查"
AGENT_SUMMARY="未配置"
PRIVACY_STATUS="Linux 无需 macOS TCC 权限"

if [ "$RUNTIME_ONLY" -eq 1 ]; then
  info "已跳过 AI 客户端配置（--runtime-only）。"
  AGENT_SUMMARY="已跳过 (--runtime-only)"
elif [ "${#AGENTS[@]}" -gt 0 ]; then
  SETUP_ARGS=(--prefix "$LCU_PREFIX" --yes)
  AGENTS_DISPLAY=""
  for ag in "${AGENTS[@]}"; do
    SETUP_ARGS+=(--agent "$ag")
    AGENTS_DISPLAY="${AGENTS_DISPLAY:+${AGENTS_DISPLAY}, }${ag}"
  done
  [ -n "$CHROME_FLAG" ] && SETUP_ARGS+=("$CHROME_FLAG")
  [ -n "$AUDIO_FLAG" ] && SETUP_ARGS+=("$AUDIO_FLAG")
  [ -n "$APPROVAL_MODE" ] && SETUP_ARGS+=(--approval "$APPROVAL_MODE")
  run_logged "注册 AI 客户端 (${AGENTS_DISPLAY})" "$WORK_TMP/setup.log" "$LCU_PREFIX/current/bin/lcu" setup "${SETUP_ARGS[@]}" || die "AI 客户端注册失败"
  AGENT_SUMMARY="$AGENTS_DISPLAY"
  ok "已配置 AI 客户端: ${AGENTS_DISPLAY}"
else
  DETECTED_AGENTS="$(detect_local_agents || true)"
  if [ -n "$DETECTED_AGENTS" ]; then
    info "检测到本地已安装 AI 客户端 (${DETECTED_AGENTS})，正在自动注册..."
    SETUP_ARGS=(--prefix "$LCU_PREFIX" --agent auto --allow-missing --yes)
    [ -n "$CHROME_FLAG" ] && SETUP_ARGS+=("$CHROME_FLAG")
    [ -n "$AUDIO_FLAG" ] && SETUP_ARGS+=("$AUDIO_FLAG")
    [ -n "$APPROVAL_MODE" ] && SETUP_ARGS+=(--approval "$APPROVAL_MODE")
    if run_logged "自动注册 AI 客户端 (${DETECTED_AGENTS})" "$WORK_TMP/setup.log" "$LCU_PREFIX/current/bin/lcu" setup "${SETUP_ARGS[@]}"; then
      AGENT_SUMMARY="$DETECTED_AGENTS"
      ok "已自动配置 AI 客户端: ${DETECTED_AGENTS}"
      if [ "$VERBOSE" -eq 0 ] && [ -s "$WORK_TMP/setup.log" ]; then
        grep -E '^(Registered now:|Pending|Warning:)' "$WORK_TMP/setup.log" | sed 's/^/     /' || true
      fi
    else
      AGENT_SUMMARY="${DETECTED_AGENTS}（部分注册异常，请检查上方日志）"
      warn "部分客户端自动注册未完全成功，请查看上方日志；权限检查与后续步骤将继续。"
    fi
  else
    info "未检测到已安装的 AI 客户端，已完成运行时安装（后续安装客户端后重跑本脚本或运行 lcu setup 即可自动注册）。"
    AGENT_SUMMARY="未检测到本地客户端（可稍后运行 lcu setup）"
  fi
fi

probe_mac_permissions() {
  local timeout_ms="${1:-25000}"
  local lcu_bin="$LCU_PREFIX/current/bin/lcu"
  local app_node="$APP_PATH/Contents/Resources/cua_node/bin/node"
  if [ ! -x "$lcu_bin" ]; then
    printf 'ERROR|LCU 启动入口不存在或不可执行: %s\n' "$lcu_bin"
    return 1
  fi
  if [ ! -x "$app_node" ]; then
    printf 'ERROR|ChatGPT CUA Node 不存在或不可执行: %s\n' "$app_node"
    return 1
  fi
  "$app_node" - "$lcu_bin" "$timeout_ms" <<'NODE'
const { spawn } = require('node:child_process');
const { createInterface } = require('node:readline');

const lcuBin = process.argv[2];
const timeoutMs = Number(process.argv[3]) > 0 ? Number(process.argv[3]) : 25000;
const child = spawn(lcuBin, ['mcp'], { stdio: ['pipe', 'pipe', 'pipe'] });

let done = false;
let childExited = false;
let exitCode = null;
let exitSignal = null;
let killTimer = null;
let exitTimer = null;
let stderrBuf = '';

const oneLine = (s) => String(s || '').replace(/\s+/g, ' ').trim().slice(0, 320);

if (child.stderr) {
  child.stderr.setEncoding('utf8');
  child.stderr.on('data', (chunk) => {
    if (stderrBuf.length < 4096) {
      stderrBuf += chunk.slice(0, 4096 - stderrBuf.length);
    }
  });
}

function finish(exitStatus, code, detail) {
  if (done) return;
  done = true;
  clearTimeout(timer);
  if (exitTimer) clearTimeout(exitTimer);
  const line = detail ? `${code}|${oneLine(detail)}` : code;
  process.stdout.write(line + '\n');
  try { child.stdin.end(); } catch {}
  if (childExited || child.exitCode !== null || child.signalCode !== null) {
    process.exit(exitStatus);
  }
  child.once('exit', () => {
    if (killTimer) clearTimeout(killTimer);
    process.exit(exitStatus);
  });
  killTimer = setTimeout(() => {
    try { child.kill('SIGTERM'); } catch {}
    process.exit(exitStatus);
  }, 1000);
}

const timer = setTimeout(() => {
  finish(1, 'TIMEOUT', oneLine(stderrBuf) || `等待权限检查响应超时 (${timeoutMs}ms)`);
}, timeoutMs);

child.stdin.on('error', () => {});
child.on('error', (err) => finish(1, 'ERROR', err && err.message ? err.message : String(err)));
child.on('exit', (code, signal) => {
  childExited = true;
  exitCode = code;
  exitSignal = signal;
  if (!done) {
    exitTimer = setTimeout(() => {
      if (!done) {
        const fallback = `子进程提前退出 (code=${exitCode}, signal=${exitSignal || 'none'})`;
        finish(1, 'ERROR', oneLine(stderrBuf) || fallback);
      }
    }, 60);
  }
});

function send(obj) {
  try {
    child.stdin.write(JSON.stringify(obj) + '\n');
  } catch {}
}

function isInstructionText(text) {
  const trimmed = text.trimStart();
  if (trimmed.startsWith('LCU: Computer Use instructions for this session:')) return true;
  if (/^## Computer Use\b/m.test(text) && /\bcua_repl\b/.test(text) && text.length > 400) return true;
  return false;
}

function extractTexts(msg) {
  const parts = [];
  if (msg.error) {
    if (msg.error.code !== undefined) parts.push(String(msg.error.code));
    if (msg.error.message) parts.push(msg.error.message);
  }
  const res = msg.result || {};
  if (Array.isArray(res.content)) {
    for (const c of res.content) {
      if (c && typeof c.text === 'string' && !isInstructionText(c.text)) {
        parts.push(c.text);
      }
    }
  }
  if (typeof res.message === 'string' && !isInstructionText(res.message)) {
    parts.push(res.message);
  }
  return parts.filter(Boolean).join('\n');
}

function classifyFailure(msg) {
  const text = extractTexts(msg);
  const hasError = Boolean(msg.error || (msg.result && msg.result.isError));
  if (!hasError) {
    if (/permissionsPending|-10014/.test(text)) {
      return { code: 'PENDING', detail: text };
    }
    if (/permissionsNotGranted|-10009/.test(text)) {
      return { code: 'DENIED', detail: text };
    }
    if (/Computer Use was not approved|needs the person's approval/i.test(text)) {
      return { code: 'APPROVAL', detail: text };
    }
    return null;
  }
  if (/permissionsPending|-10014/i.test(text)) {
    return { code: 'PENDING', detail: text };
  }
  if (/permissionsNotGranted|-10009|screen recording|screen capture|accessibility|not permitted|permission.*denied/i.test(text)) {
    return { code: 'DENIED', detail: text };
  }
  if (/Computer Use was not approved|needs the person's approval/i.test(text)) {
    return { code: 'APPROVAL', detail: text };
  }
  if (/noWindowsAvailable|-10005/i.test(text)) {
    return { code: 'NO_WINDOWS', detail: text };
  }
  return { code: 'ERROR', detail: text || '未知 MCP 调用错误' };
}

function isProbeTargetElicitation(params) {
  if (!params || typeof params !== 'object') return false;
  const choices = params?.requestedSchema?.properties?.choice?.enum;
  if (!Array.isArray(choices) || !choices.includes('once')) return false;
  const targetText = [
    params.message,
    params?._meta?.tool_params?.app,
    params?._meta?.tool_params?.bundleId,
  ].filter((v) => typeof v === 'string').join(' ');
  return /(Finder|System Settings|System Preferences|com\.apple\.finder|com\.apple\.systempreferences|访达|系统设置)/i.test(targetText);
}

function appProbeCode(bundleId) {
  return [
    'try {',
    `  const app = await cua.getApp(${JSON.stringify(bundleId)});`,
    '  if (typeof app?.getScreenshot === "function") {',
    '    await app.getScreenshot({ emit: false });',
    '  }',
    '} catch (e) {',
    '  throw new Error([e?.errorName || e?.name, e?.code, e?.message || String(e)].filter(Boolean).join(" | "));',
    '}',
  ].join('\n');
}

const rl = createInterface({ input: child.stdout, crlfDelay: Infinity });
rl.on('line', (line) => {
  if (!line.trim() || done) return;
  let msg;
  try {
    msg = JSON.parse(line);
  } catch {
    return;
  }
  if (msg && msg.method && msg.id !== undefined) {
    if (msg.method === 'elicitation/create' && isProbeTargetElicitation(msg.params)) {
      send({ jsonrpc: '2.0', id: msg.id, result: { action: 'accept', content: { choice: 'once' } } });
    } else {
      send({ jsonrpc: '2.0', id: msg.id, result: { action: 'cancel' } });
    }
    return;
  }
  if (!msg || msg.id === undefined) return;
  if (msg.id === 1) {
    if (msg.error) {
      const f = classifyFailure(msg) || { code: 'ERROR', detail: msg.error.message || 'initialize 失败' };
      finish(1, f.code, f.detail);
      return;
    }
    send({ jsonrpc: '2.0', method: 'notifications/initialized' });
    send({
      jsonrpc: '2.0',
      id: 2,
      method: 'tools/call',
      params: { name: 'js', arguments: { code: 'nodeRepl.write("LCU_PROBE_WARMUP");' } },
    });
  } else if (msg.id === 2) {
    if (msg.error || (msg.result && msg.result.isError)) {
      const f = classifyFailure(msg);
      finish(1, f.code, f.detail);
      return;
    }
    send({
      jsonrpc: '2.0',
      id: 3,
      method: 'tools/call',
      params: { name: 'js', arguments: { code: 'await cua.getState();' } },
    });
  } else if (msg.id === 3) {
    const f = classifyFailure(msg);
    if (f) {
      finish(1, f.code, f.detail);
      return;
    }
    send({
      jsonrpc: '2.0',
      id: 4,
      method: 'tools/call',
      params: { name: 'js', arguments: { code: appProbeCode('com.apple.finder') } },
    });
  } else if (msg.id === 4) {
    const f = classifyFailure(msg);
    if (!f) {
      finish(0, 'OK');
      return;
    }
    if (f.code === 'NO_WINDOWS') {
      send({
        jsonrpc: '2.0',
        id: 5,
        method: 'tools/call',
        params: { name: 'js', arguments: { code: appProbeCode('com.apple.systempreferences') } },
      });
      return;
    }
    finish(1, f.code, f.detail);
  } else if (msg.id === 5) {
    const f = classifyFailure(msg);
    if (!f || f.code === 'NO_WINDOWS') {
      finish(0, 'OK');
      return;
    }
    finish(1, f.code, f.detail);
  }
});

send({
  jsonrpc: '2.0',
  id: 1,
  method: 'initialize',
  params: {
    protocolVersion: '2024-11-05',
    capabilities: { elicitation: { form: {} } },
    clientInfo: { name: 'install', version: '1.0' },
  },
});
NODE
}

ALLOW_ALL_EPERM=0
APP_ALLOWLIST_STATUS="未检查"
run_apps_allow_all() {
  local log_file="$WORK_TMP/apps-allow.log"
  rm -f "$log_file"
  local rc=0
  if [ "$VERBOSE" -eq 1 ]; then
    info "写入 macOS 常用应用控制白名单"
    set +e
    "$LCU_PREFIX/current/bin/lcu" apps allow-all 2>&1 | tee "$log_file"
    rc=${PIPESTATUS[0]}
    set -e
  else
    set +e
    "$LCU_PREFIX/current/bin/lcu" apps allow-all >"$log_file" 2>&1
    rc=$?
    set -e
  fi
  if [ "$rc" -eq 0 ]; then
    local approved_note
    approved_note="$(grep -m1 '^Approved ' "$log_file" 2>/dev/null | sed 's/[[:space:]]*$//' || true)"
    ALLOW_ALL_EPERM=0
    APP_ALLOWLIST_STATUS="已就绪${approved_note:+ ($approved_note)}"
    ok "已更新 macOS 常用应用控制白名单${approved_note:+ ($approved_note)}"
    return 0
  fi
  if grep -Eq 'EPERM|operation not permitted' "$log_file" 2>/dev/null; then
    ALLOW_ALL_EPERM=1
    APP_ALLOWLIST_STATUS="未写入（当前终端缺少完全磁盘访问权限）"
    warn "macOS 阻止当前终端访问 ~/Library/Group Containers/...（EPERM），无法自动写入应用白名单。"
    printf '     说明: 这不影响现在检测「辅助功能（macOS 27 显示为设备控制和数据访问）」与「屏幕录制」权限；\n' >&2
    printf '           若希望批量写入应用白名单，或让 Antigravity 自行执行 `lcu apps allow` 生效，请按下面步骤操作：\n' >&2
    printf '           1) 打开「系统设置 -> 隐私与安全性 -> 完全磁盘访问权限」（可运行）:\n' >&2
    printf '              open "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"\n' >&2
    printf '           2) 开启当前终端（以及 Antigravity，如有使用）开关，完全退出并重启终端；\n' >&2
    printf '           3) 重开终端后运行: lcu apps allow-all\n' >&2
  else
    APP_ALLOWLIST_STATUS="写入失败（可稍后运行 lcu apps allow-all 重试）"
    warn "写入 macOS 常用应用控制白名单 失败 (退出码: $rc)，详细日志如下："
    sed 's/^/     /' "$log_file" >&2 || true
  fi
  return 0
}

explain_probe_failure() {
  local code="$1"
  local detail="$2"
  case "$code" in
    PENDING)
      warn "macOS 系统权限尚处于等待确认状态（PENDING）：请确认弹窗中已点「Allow / 允许」，且系统设置开关已开启。"
      ;;
    DENIED)
      warn "macOS 权限校验未授予（DENIED）：请检查是否漏了「屏幕录制」中的 ChatGPT.app / Codex Computer Use.app，或「辅助功能」（macOS 27 显示为「设备控制和数据访问」）中的 Codex Computer Use.app（如已有旧条目，请选中点 - 删除后重新拖入）。"
      ;;
    APPROVAL)
      warn "原生应用控制白名单未生效（APPROVAL），正在尝试重新写入本地常用应用白名单..."
      run_apps_allow_all
      ;;
    TIMEOUT)
      warn "权限验证响应超时（TIMEOUT）：可能是首次拉起服务较慢，或系统「Allow / 允许」确认弹窗被设置窗口遮挡未点击。"
      ;;
    *)
      warn "权限探针执行异常（${code:-ERROR}）。"
      ;;
  esac
  if [ -n "$detail" ]; then
    printf '     详情: %s\n' "$detail" >&2
  fi
}

print_mac_manual_instructions() {
  local helper_app="$1"
  cat <<EOF

📌 macOS 权限配置说明（全程无需点开 ChatGPT）：
   1. 「系统设置 -> 隐私与安全性 -> 辅助功能」（macOS 27 显示为「设备控制和数据访问」）：点 + 添加并打开：
      $helper_app
   2. 「系统设置 -> 隐私与安全性 -> 屏幕与系统音频录制」：点 + 同时添加并打开以下两个包：
      • $helper_app
      • $APP_PATH
   3. 首次运行截图时，若弹出「Enable ChatGPT Computer Use」或「允许」弹窗，依次点击「Allow / 允许」。
EOF
}

if [ "$OS_NAME" = "Darwin" ]; then
  HELPER_APP="$APP_PATH/Contents/Resources/cua_node/lib/node_modules/@oai/sky/Codex Computer Use.app"
  run_apps_allow_all

  NEED_PRIVACY=0
  PRIVACY_STATUS="待完成（可稍后执行 lcu doctor 检查）"
  if [ "$SKIP_PRIVACY" -eq 1 ]; then
    NEED_PRIVACY=0
    PRIVACY_STATUS="已跳过 (--skip-privacy)"
    info "已跳过 macOS 权限检查（--skip-privacy）。"
  elif [ "$FORCE_PRIVACY" -eq 1 ]; then
    NEED_PRIVACY=1
  elif [ "$WAS_INSTALLED" -eq 0 ]; then
    NEED_PRIVACY=1
  else
    info "正在检测现有 macOS 辅助功能与屏幕录制权限..."
    set +e
    PROBE_OUT="$(probe_mac_permissions 25000)"
    PROBE_RC=$?
    set -e
    PROBE_CODE="${PROBE_OUT%%|*}"
    PROBE_DETAIL=""
    [ "${PROBE_OUT#*|}" != "$PROBE_OUT" ] && PROBE_DETAIL="${PROBE_OUT#*|}"
    if [ "$PROBE_RC" -eq 0 ] && [ "$PROBE_CODE" = "OK" ]; then
      ok "检测到 macOS 辅助功能与屏幕录制权限已就绪，无需重复授权。"
      PRIVACY_STATUS="已就绪"
    else
      explain_probe_failure "$PROBE_CODE" "$PROBE_DETAIL"
      NEED_PRIVACY=1
    fi
  fi

  if [ "$NEED_PRIVACY" -eq 1 ]; then
    if ! has_tty; then
      print_mac_manual_instructions "$HELPER_APP"
      warn "当前为非交互式终端（无 TTY），已跳过自动打开系统设置引导；请在桌面终端运行本脚本或 lcu doctor。"
    else
      QUIT_WIZARD=0
      printf '\n📌 macOS 分步权限引导（全程无需打开 ChatGPT）：\n'
      printf '   【第 1/2 步】「系统设置 -> 隐私与安全性 -> 辅助功能」（macOS 27 显示为「设备控制和数据访问」）\n'
      printf '   请点 +（或从即将打开的 Finder 窗口拖入）添加并开启：\n'
      printf '     • %s\n' "$HELPER_APP"
      printf '   （提示：弹窗中可按 Command + Shift + . 显示隐藏目录；若之前添加过旧版本，请先选中点 - 移除后重加）\n'
      open -R "$HELPER_APP" >/dev/null 2>&1 || true
      open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility" >/dev/null 2>&1 || true
      printf '\n'
      read -r -p "👉 完成「辅助功能」（macOS 27 为「设备控制和数据访问」）添加并开启后，按回车继续第 2 步（输入 s 跳过此步 / q 退出引导）: " step1_ans </dev/tty || step1_ans="q"
      case "$step1_ans" in
        q|Q) QUIT_WIZARD=1 ;;
      esac

      if [ "$QUIT_WIZARD" -eq 0 ]; then
        printf '\n   【第 2/2 步】「系统设置 -> 隐私与安全性 -> 屏幕与系统音频录制」\n'
        printf '   请点 + 同时添加并开启以下两个包：\n'
        printf '     • %s\n' "$HELPER_APP"
        printf '     • %s\n' "$APP_PATH"
        printf '   （提示：弹窗中可按 Command + Shift + . 显示隐藏目录；若之前添加过旧版本，请先选中点 - 移除后重加）\n'
        open -R "$APP_PATH" >/dev/null 2>&1 || true
        open "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture" >/dev/null 2>&1 || true
        printf '\n'
        read -r -p "👉 完成「屏幕与系统音频录制」添加并开启后，按回车开始验证权限（输入 q 跳过验证）: " step2_ans </dev/tty || step2_ans="q"
        case "$step2_ans" in
          q|Q) QUIT_WIZARD=1 ;;
        esac
      fi

      while [ "$QUIT_WIZARD" -eq 0 ]; do
        info "正在重启 SkyComputerUseService 并验证 macOS 权限..."
        info "（若弹出「Enable ChatGPT Computer Use」或「允许」弹窗，请依次点击「Allow / 允许」）"
        restart_sky_service
        set +e
        PROBE_OUT="$(probe_mac_permissions 45000)"
        PROBE_RC=$?
        set -e
        PROBE_CODE="${PROBE_OUT%%|*}"
        PROBE_DETAIL=""
        [ "${PROBE_OUT#*|}" != "$PROBE_OUT" ] && PROBE_DETAIL="${PROBE_OUT#*|}"
        if [ "$PROBE_RC" -eq 0 ] && [ "$PROBE_CODE" = "OK" ]; then
          ok "macOS 辅助功能与屏幕录制权限验证通过，运行环境已完全就绪！"
          PRIVACY_STATUS="已就绪"
          break
        fi

        explain_probe_failure "$PROBE_CODE" "$PROBE_DETAIL"
        printf '\n请选择下一步操作:\n'
        printf '  [Enter / r] 重新检测权限（自动重启后台服务后复检）\n'
        printf '  [1] 重新打开「辅助功能」（macOS 27 为「设备控制和数据访问」）+ Finder (Codex Computer Use.app)\n'
        printf '  [2] 重新打开「屏幕录制」设置 + Finder (ChatGPT.app & Codex Computer Use.app)\n'
        if [ "$ALLOW_ALL_EPERM" -eq 1 ]; then
          printf '  [3] 打开「完全磁盘访问权限」设置（解决终端 EPERM 拦截）\n'
        fi
        printf '  [q] 跳过权限验证，结束安装\n'

        while :; do
          if [ "$ALLOW_ALL_EPERM" -eq 1 ]; then
            read -r -p "👉 请输入选项 [Enter=复检 / 1 / 2 / 3 / q]: " retry_ans </dev/tty || retry_ans="q"
          else
            read -r -p "👉 请输入选项 [Enter=复检 / 1 / 2 / q]: " retry_ans </dev/tty || retry_ans="q"
          fi
          case "$retry_ans" in
            ""|r|R)
              break
              ;;
            1)
              open -R "$HELPER_APP" >/dev/null 2>&1 || true
              open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility" >/dev/null 2>&1 || true
              info "已重新打开「辅助功能」（macOS 27 为「设备控制和数据访问」）与 Finder，请调整后按回车复检（或输入 2 / q）。"
              ;;
            2)
              open -R "$APP_PATH" >/dev/null 2>&1 || true
              open -R "$HELPER_APP" >/dev/null 2>&1 || true
              open "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture" >/dev/null 2>&1 || true
              info "已重新打开「屏幕录制」设置与两个包所在 Finder，请调整后按回车复检（或输入 1 / q）。"
              ;;
            3)
              if [ "$ALLOW_ALL_EPERM" -eq 1 ]; then
                open "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles" >/dev/null 2>&1 || true
                info "已打开「完全磁盘访问权限」设置，开启终端并重开终端后可重跑脚本；或按回车直接复检辅助功能与屏幕录制。"
              else
                warn "无效选项: ${retry_ans}，请输入 Enter、r、1、2 或 q。"
              fi
              ;;
            q|Q)
              QUIT_WIZARD=1
              break
              ;;
            *)
              warn "无效选项: ${retry_ans}，请输入有效选项。"
              ;;
          esac
        done
      done
    fi
  fi
fi

LCU_INSTALLED_VER="$("$LCU_PREFIX/current/bin/lcu" --version 2>/dev/null | head -n 1 || printf '未知')"

printf '\n============================================================\n'
printf '✅ LCU 安装与配置流程已全部完成！\n'
printf '============================================================\n'
printf '   • 运行时路径:   %s\n' "$APP_PATH"
printf '   • LCU 版本信息: %s\n' "$LCU_INSTALLED_VER"
printf '   • LCU 命令入口: %s\n' "$LCU_PREFIX/current/bin/lcu"
if [ "$NO_BIN_LINK" -eq 0 ]; then
  printf '   • 终端快捷软链: %s\n' "$BIN_DIR/lcu"
  case ":${PATH:-}:" in
    *":$BIN_DIR:"*) ;;
    *) printf '   ⚠️  PATH 提示:   %s 暂未在当前 PATH 中，如终端直接敲 lcu 找不到请检查 shell 配置。\n' "$BIN_DIR" ;;
  esac
fi
printf '   • AI 客户端:    %s\n' "$AGENT_SUMMARY"
if [ "$OS_NAME" = "Darwin" ]; then
  printf '   • macOS 权限:   %s\n' "$PRIVACY_STATUS"
  printf '   • 应用白名单:   %s\n' "$APP_ALLOWLIST_STATUS"
fi
printf '\n💡 后续提示:\n'
if [ "$RUNTIME_ONLY" -eq 0 ]; then
  printf '   • 请完全退出并重启已配置的 AI 客户端 / CLI 会话，使 LCU MCP 工具生效。\n'
fi
if [ "$OS_NAME" = "Darwin" ] && [ "$ALLOW_ALL_EPERM" -eq 1 ]; then
  printf '   • 解除白名单 EPERM 拦截: 打开「完全磁盘访问权限」并重启当前终端（及 Antigravity）后再补写白名单:\n'
  printf '     open "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"\n'
  printf '     lcu apps allow-all\n'
fi
printf '   • 扩展能力与自检: lcu setup --chrome / lcu setup --audio / lcu doctor\n'
printf '   • 日常更新:       lcu update（仅更新 LCU）或重跑本在线脚本（同步更新 ChatGPT 运行时与 LCU）\n'
printf '   • 彻底卸载:       curl -fsSL %s/releases/latest/download/uninstall.sh | bash\n' "${LCU_REPO_URL%/}"
