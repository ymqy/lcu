#!/usr/bin/env bash
# 跨平台无痕安装脚本 (macOS arm64 / Linux arm64 / Linux x86_64)
# 自动识别系统与架构，将官方 ChatGPT 运行时藏入 ~/.local/share/lcu-vendor.noindex，零污染安装 LCU。
set -euo pipefail

VENDOR_ROOT="${LCU_VENDOR_DIR:-$HOME/.local/share/lcu-vendor.noindex}"
LCU_PREFIX="${LCU_PREFIX:-$HOME/.local/share/lcu}"
BIN_DIR="${LCU_BIN_DIR:-$HOME/.local/bin}"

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

OFFLINE=0
INSTALL_DEPS=0
FORCE_PRIVACY=0
SKIP_PRIVACY=0
RUNTIME_ONLY=0
SKIP_APP=0
NO_BIN_LINK=0
APP_ARCHIVE=""
LCU_ARCHIVE_PATH=""
CHROME_FLAG=""
AUDIO_FLAG=""
APPROVAL_MODE=""
AGENTS=()

usage() {
  cat <<'EOF'
用法: ./install.sh [选项]

自动识别当前系统与架构 (Darwin-arm64 / Linux-arm64 / Linux-x86_64)，
把官方 ChatGPT 运行包藏入 ~/.local/share/lcu-vendor.noindex（不污染应用列表/启动台），并完成 LCU 安装。

选项:
  --agent <名称>       指定要配置的 AI 客户端（可重复传，如 claude-code / codex / antigravity / devin / pi / junie / grok / omp / hermes / dsh；默认不传时自动检测本机已安装客户端并全部配置）
  --runtime-only       仅安装/更新 LCU 运行时，跳过自动检测和配置 AI 客户端
  --app-archive <路径> 指定本地已下载的 ChatGPT 安装包（macOS .zip/.dmg 或 Linux .deb）
  --lcu-archive <路径> 指定本地已下载的 lcu-<ver>-<target>.tar.gz 发行包
  --skip-app           本地已有隐藏 ChatGPT 运行时时跳过检测与下载（快速更新 LCU）
  --chrome             启用外部 Chrome 浏览器控制支持
  --audio              启用系统音频内录支持
  --approval <ask|auto> 工具调用审批策略（默认保持客户端原设置）
  --offline            纯离线安装（读取同目录 payload/<target>/ 下的预置安装包，不联网）
  --install-deps       [仅 Linux] 若检测到缺少 X11/AT-SPI/bubblewrap 依赖库，自动调用 sudo apt-get 补齐
  --skip-privacy       [仅 macOS] 跳过自动权限检测与系统设置引导（适用于无人值守场景）
  --no-bin-link        不在 ~/.local/bin/lcu 生成快捷启动命令
  -h, --help           查看帮助
EOF
}

die() {
  printf '❌ 错误: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '==> %s\n' "$*"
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

if [ "$(id -u)" -eq 0 ]; then
  die "请直接使用日常桌面普通用户运行此脚本，不要加 sudo（Linux 缺系统依赖时传 --install-deps 会按需提权）。"
fi

# 1. 自动识别操作系统与 CPU 架构
OS_NAME="$(uname -s)"
ARCH_NAME="$(uname -m)"
case "${OS_NAME}-${ARCH_NAME}" in
  Darwin-arm64)
    TARGET="darwin-arm64"
    DEB_ARCH=""
    APP_PATH="$VENDOR_ROOT/ChatGPT.app"
    ;;
  Linux-aarch64|Linux-arm64)
    TARGET="linux-arm64"
    DEB_ARCH="arm64"
    APP_PATH="$VENDOR_ROOT/chatgpt"
    ;;
  Linux-x86_64|Linux-amd64)
    TARGET="linux-x64"
    DEB_ARCH="amd64"
    APP_PATH="$VENDOR_ROOT/chatgpt"
    ;;
  Darwin-x86_64)
    die "不支持 Intel Mac (Darwin-x86_64)：官方 Computer Use 与 LCU 仅支持 Apple Silicon (arm64)。"
    ;;
  *)
    die "不支持的系统或架构: ${OS_NAME}-${ARCH_NAME}（仅支持 Darwin-arm64、Linux-arm64、Linux-x86_64）。"
    ;;
esac

info "检测到当前平台: ${OS_NAME} (${ARCH_NAME}) -> 目标包规格: ${TARGET}"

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
        printf '⚠️  提示: 检测到部分系统库未安装 (%s 等)。若稍后校验报错，可重跑并加上 --install-deps。\n' "${MISSING_PKGS[0]}"
      fi
    fi
  fi
fi

WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/lcu-portable.XXXXXX")"
MOUNT_DIR=""
cleanup() {
  if [ -n "$MOUNT_DIR" ] && [ -d "$MOUNT_DIR" ]; then
    hdiutil detach "$MOUNT_DIR" -quiet 2>/dev/null || hdiutil detach -force "$MOUNT_DIR" -quiet 2>/dev/null || true
  fi
  rm -rf "$WORK_TMP"
}
trap cleanup EXIT

PAYLOAD_DIR="$SCRIPT_DIR/payload/$TARGET"
mkdir -p "$VENDOR_ROOT"

if [ "$OS_NAME" = "Linux" ]; then
  for dir in "$HOME" "$HOME/.local" "$HOME/.local/share" "$VENDOR_ROOT"; do
    if [ -d "$dir" ] && [ "$(stat -c '%u' "$dir")" = "$(id -u)" ]; then
      chmod go-w "$dir"
    fi
  done
fi

# 2. 获取并静默解包官方 ChatGPT 运行时到 .noindex 隐藏目录
install_mac_app() {
  local zip_src="" dmg_src=""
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
    local zip_url=""
    if [ -n "${CHATGPT_APPCAST_URL:-}" ]; then
      info "正在查询官方 macOS 最新版本源..."
      zip_url="$(curl -fsSL --retry 3 "$CHATGPT_APPCAST_URL" 2>/dev/null \
        | grep -Eo 'https://[^"]+ChatGPT-darwin-arm64-[0-9.]+\.zip' \
        | head -n 1 || true)"
    fi
    if [ -n "$zip_url" ] && [ -d "$VENDOR_ROOT/ChatGPT.app" ]; then
      local local_ver remote_ver
      local_ver="$(defaults read "$VENDOR_ROOT/ChatGPT.app/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || defaults read "$VENDOR_ROOT/ChatGPT.app/Contents/Info.plist" CFBundleVersion 2>/dev/null || true)"
      remote_ver="${zip_url##*ChatGPT-darwin-arm64-}"
      remote_ver="${remote_ver%.zip}"
      if [ -n "$local_ver" ] && [ "$local_ver" = "$remote_ver" ]; then
        info "本地 ChatGPT.app ($local_ver) 已是最新版，跳过下载。"
        return 0
      fi
    fi
    if [ -n "$zip_url" ]; then
      info "正在下载官方免挂载压缩包: ${zip_url##*/} ..."
      zip_src="$WORK_TMP/ChatGPT-darwin-arm64.zip"
      if ! curl -fL --retry 3 --progress-bar -o "$zip_src" "$zip_url"; then
        rm -f "$zip_src"
        zip_src=""
      fi
    fi
    if [ -z "$zip_src" ] && [ -n "${CHATGPT_DMG_URL:-}" ]; then
      info "正在下载官方最新镜像: ChatGPT.dmg ..."
      dmg_src="$WORK_TMP/ChatGPT.dmg"
      curl -fL --retry 3 --progress-bar -o "$dmg_src" "$CHATGPT_DMG_URL"
    fi
  fi

  rm -rf "$APP_PATH.staging"
  mkdir -p "$APP_PATH.staging"
  if [ -n "$zip_src" ]; then
    info "正在使用 ditto 解压官方签名包到隐藏目录（不经过 /Applications）..."
    ditto -x -k "$zip_src" "$APP_PATH.staging"
    [ -d "$APP_PATH.staging/ChatGPT.app" ] || die "压缩包中未找到 ChatGPT.app"
  else
    info "正在静默挂载 ChatGPT.dmg（无弹窗）并提取到隐藏目录..."
    MOUNT_DIR="$WORK_TMP/dmg_mnt"
    mkdir -p "$MOUNT_DIR"
    hdiutil attach -nobrowse -readonly -mountpoint "$MOUNT_DIR" "$dmg_src" >/dev/null
    ditto "$MOUNT_DIR/ChatGPT.app" "$APP_PATH.staging/ChatGPT.app"
    hdiutil detach "$MOUNT_DIR" -quiet || true
    MOUNT_DIR=""
  fi

  info "正在验证 OpenAI 官方签名完整性..."
  /usr/bin/codesign --verify --deep --strict "$APP_PATH.staging/ChatGPT.app"
  if [ -d "$APP_PATH" ]; then
    pkill -TERM -f "$VENDOR_ROOT" 2>/dev/null || true
    sleep 0.5
  fi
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

install_linux_app() {
  local deb_src="$APP_ARCHIVE"
  local downloaded_stamp=""
  local stamp_file="$VENDOR_ROOT/.linux-deb-stamp-${DEB_ARCH}"
  if [ -z "$deb_src" ] && [ -d "$PAYLOAD_DIR" ]; then
    deb_src="$(find "$PAYLOAD_DIR" -maxdepth 1 -name "chatgpt*_${DEB_ARCH}.deb" | head -n 1 || true)"
  fi

  if [ -z "$deb_src" ]; then
    [ "$OFFLINE" -eq 0 ] || die "离线模式下未找到 $PAYLOAD_DIR/chatgpt*_${DEB_ARCH}.deb"
    [ -n "${CHATGPT_LINUX_DEB_BASE:-}" ] || die "请先配置 env.conf 中的 CHATGPT_LINUX_DEB_BASE 或通过 --app-archive 传入 .deb 包"
    local deb_url="${CHATGPT_LINUX_DEB_BASE%/}/chatgpt_${DEB_ARCH}.deb"
    if [ -d "$APP_PATH" ] && [ -f "$stamp_file" ]; then
      local local_stamp remote_stamp
      remote_stamp="$(curl -fsSI -L --retry 3 "$deb_url" 2>/dev/null | http_stamp || true)"
      local_stamp="$(cat "$stamp_file" 2>/dev/null || true)"
      if [ -n "$remote_stamp" ] && [ "$remote_stamp" = "$local_stamp" ]; then
        info "本地 Linux ChatGPT 运行时已是最新版，跳过下载。"
        return 0
      fi
    fi
    info "正在下载官方 Linux (${DEB_ARCH}) 安装包: ${deb_url##*/} ..."
    deb_src="$WORK_TMP/chatgpt_${DEB_ARCH}.deb"
    curl -fL --retry 3 --progress-bar -D "$WORK_TMP/deb.headers" -o "$deb_src" "$deb_url"
    downloaded_stamp="$(http_stamp < "$WORK_TMP/deb.headers" || true)"
  fi

  info "正在纯静态解包 .deb 到隐藏目录（不写系统菜单图标、不加 apt 源、不跑 postinst）..."
  local extract_dir="$WORK_TMP/deb_extract"
  mkdir -p "$extract_dir"
  if command -v dpkg-deb >/dev/null 2>&1; then
    dpkg-deb -x "$deb_src" "$extract_dir"
  elif command -v ar >/dev/null 2>&1; then
    (
      cd "$extract_dir"
      ar x "$deb_src"
      tar -xf data.tar.*
    )
  else
    die "系统缺少 dpkg-deb 或 ar（binutils），无法解包 .deb 文件"
  fi

  [ -d "$extract_dir/usr/lib/chatgpt" ] || die ".deb 包结构异常：未找到 usr/lib/chatgpt"
  chmod -R go-w "$extract_dir/usr/lib/chatgpt"
  if [ -d "$APP_PATH" ]; then
    pkill -TERM -f "$VENDOR_ROOT" 2>/dev/null || true
    sleep 0.5
  fi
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
}

WAS_INSTALLED=0
if [ -d "$APP_PATH" ]; then
  WAS_INSTALLED=1
fi

if [ "$SKIP_APP" -eq 1 ]; then
  if [ -d "$APP_PATH" ]; then
    info "已跳过 ChatGPT 运行时更新（--skip-app），复用本地路径: $APP_PATH"
  else
    die "指定了 --skip-app，但未找到本地运行时目录: $APP_PATH"
  fi
elif [ "$OS_NAME" = "Darwin" ]; then
  install_mac_app
else
  install_linux_app
fi

# 3. 获取并校验对应架构的 LCU 发行包
LCU_TAR="$LCU_ARCHIVE_PATH"
LCU_SHA=""
if [ -z "$LCU_TAR" ] && [ -d "$PAYLOAD_DIR" ]; then
  LCU_TAR="$(find "$PAYLOAD_DIR" -maxdepth 1 -name "lcu-*-${TARGET}.tar.gz" | head -n 1 || true)"
fi
[ -n "$LCU_TAR" ] && [ -f "${LCU_TAR}.sha256" ] && LCU_SHA="${LCU_TAR}.sha256"

if [ -z "$LCU_TAR" ]; then
  [ "$OFFLINE" -eq 0 ] || die "离线模式下未找到 $PAYLOAD_DIR/lcu-*-${TARGET}.tar.gz"
  [ -n "${LCU_REPO_URL:-}" ] || die "请配置 env.conf 中的 LCU_REPO_URL 或通过 --lcu-archive 传入发行包"
  info "正在查询 LCU 最新发行版本..."
  LCU_REDIRECT="$(curl -fsSI --retry 3 -o /dev/null -w '%{redirect_url}' "${LCU_REPO_URL%/}/releases/latest")"
  LCU_TAG="${LCU_REDIRECT##*/}"
  case "$LCU_TAG" in
    v[0-9]*) ;;
    *) die "无法解析 LCU 最新版本号（重定向结果: ${LCU_REDIRECT:-空}）" ;;
  esac
  LCU_ARCHIVE="lcu-${LCU_TAG#v}-${TARGET}.tar.gz"
  LCU_BASE_URL="${LCU_REPO_URL%/}/releases/download/${LCU_TAG}"
  info "正在下载 ${LCU_ARCHIVE} 并校验 SHA-256..."
  mkdir -p "$WORK_TMP/lcu-dl"
  (
    cd "$WORK_TMP/lcu-dl"
    curl -fsSLO --retry 3 "$LCU_BASE_URL/$LCU_ARCHIVE"
    curl -fsSLO --retry 3 "$LCU_BASE_URL/$LCU_ARCHIVE.sha256"
    if [ "$OS_NAME" = "Darwin" ]; then
      shasum -a 256 -c "$LCU_ARCHIVE.sha256"
    else
      sha256sum -c "$LCU_ARCHIVE.sha256"
    fi
  )
  LCU_TAR="$WORK_TMP/lcu-dl/$LCU_ARCHIVE"
elif [ -n "$LCU_SHA" ]; then
  info "正在校验离线包 ${LCU_TAR##*/} 的 SHA-256..."
  (
    cd "$(dirname "$LCU_TAR")"
    if [ "$OS_NAME" = "Darwin" ]; then
      shasum -a 256 -c "$(basename "$LCU_SHA")"
    else
      sha256sum -c "$(basename "$LCU_SHA")"
    fi
  )
fi

mkdir -p "$WORK_TMP/lcu-src"
tar -xzf "$LCU_TAR" -C "$WORK_TMP/lcu-src"
LCU_EXTRACTED="$(find "$WORK_TMP/lcu-src" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
[ -x "$LCU_EXTRACTED/scripts/install.sh" ] || die "LCU 发行包解压异常"

# 4. 安装 LCU 运行时本体（指向 .noindex 隐藏目录）
INSTALL_ARGS=(--prefix "$LCU_PREFIX" --existing-app "$APP_PATH" --yes --runtime-only)
if [ "$OS_NAME" = "Linux" ]; then
  INSTALL_ARGS+=(--skip-system)
fi
if [ "$OFFLINE" -eq 1 ]; then
  INSTALL_ARGS+=(--offline)
fi

info "正在安装 LCU 到 ${LCU_PREFIX}..."
"$LCU_EXTRACTED/scripts/install.sh" "${INSTALL_ARGS[@]}"

if [ "$NO_BIN_LINK" -eq 0 ]; then
  mkdir -p "$BIN_DIR"
  ln -sfn "$LCU_PREFIX/current/bin/lcu" "$BIN_DIR/lcu"
fi

PRUNE_OUT="$("$LCU_PREFIX/current/bin/lcu" prune --yes 2>/dev/null || true)"
if printf '%s\n' "$PRUNE_OUT" | grep -q '^Removed '; then
  info "已自动清理过期 LCU 旧版本目录："
  printf '%s\n' "$PRUNE_OUT" | grep -E '^(Removed|Total:)' || true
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

# 5. 配置 AI 客户端（默认自动检测本机已安装客户端并全部配置）
if [ "$RUNTIME_ONLY" -eq 1 ]; then
  info "已跳过 AI 客户端配置（--runtime-only）。"
elif [ "${#AGENTS[@]}" -gt 0 ]; then
  SETUP_ARGS=(--prefix "$LCU_PREFIX" --yes)
  for ag in "${AGENTS[@]}"; do
    SETUP_ARGS+=(--agent "$ag")
  done
  [ -n "$CHROME_FLAG" ] && SETUP_ARGS+=("$CHROME_FLAG")
  [ -n "$AUDIO_FLAG" ] && SETUP_ARGS+=("$AUDIO_FLAG")
  [ -n "$APPROVAL_MODE" ] && SETUP_ARGS+=(--approval "$APPROVAL_MODE")
  "$LCU_PREFIX/current/bin/lcu" setup "${SETUP_ARGS[@]}"
else
  DETECTED_AGENTS="$(detect_local_agents || true)"
  if [ -n "$DETECTED_AGENTS" ]; then
    info "检测到本地已安装的 AI 客户端 (${DETECTED_AGENTS})，正在自动配置..."
    SETUP_ARGS=(--prefix "$LCU_PREFIX" --agent auto --allow-missing --yes)
    [ -n "$CHROME_FLAG" ] && SETUP_ARGS+=("$CHROME_FLAG")
    [ -n "$AUDIO_FLAG" ] && SETUP_ARGS+=("$AUDIO_FLAG")
    [ -n "$APPROVAL_MODE" ] && SETUP_ARGS+=(--approval "$APPROVAL_MODE")
    if ! "$LCU_PREFIX/current/bin/lcu" setup "${SETUP_ARGS[@]}"; then
      printf '⚠️  部分客户端自动注册未完全成功，请查看上方提示；运行时安装与后续检查将继续。\n'
    fi
  else
    info "未检测到已安装的 AI 客户端，已完成运行时安装（后续安装客户端后重跑本脚本或运行 lcu setup 即可自动注册）。"
  fi
fi

printf '\n✅ 安装完成！\n'
printf '   • 隐藏运行时路径: %s\n' "$APP_PATH"
printf '   • LCU 命令入口:   %s\n' "$LCU_PREFIX/current/bin/lcu"
if [ "$NO_BIN_LINK" -eq 0 ]; then
  printf '   • 终端快捷软链:   %s\n' "$BIN_DIR/lcu"
  case ":${PATH:-}:" in
    *":$BIN_DIR:"*) ;;
    *) printf '   ⚠️  提示: %s 暂未加入 PATH，可在 ~/.zshrc 或 ~/.bashrc 中添加: export PATH="%s:$PATH"\n' "$BIN_DIR" "$BIN_DIR" ;;
  esac
fi

probe_mac_permissions() {
  local lcu_bin="$LCU_PREFIX/current/bin/lcu"
  local app_node="$APP_PATH/Contents/Resources/cua_node/bin/node"
  [ -x "$lcu_bin" ] && [ -x "$app_node" ] || return 1
  "$app_node" - "$lcu_bin" <<'NODE'
const { spawn } = require('node:child_process');
const { createInterface } = require('node:readline');

const lcuBin = process.argv[2];
const child = spawn(lcuBin, ['mcp'], { stdio: ['pipe', 'pipe', 'ignore'] });
let done = false;
let childExited = false;
let killTimer = null;

function finish(code) {
  if (done) return;
  done = true;
  clearTimeout(timer);
  try { child.stdin.end(); } catch {}
  if (childExited || child.exitCode !== null || child.signalCode !== null) {
    process.exit(code);
  }
  child.once('exit', () => {
    if (killTimer) clearTimeout(killTimer);
    process.exit(code);
  });
  killTimer = setTimeout(() => {
    try { child.kill('SIGTERM'); } catch {}
    process.exit(code);
  }, 1000);
}

const timer = setTimeout(() => finish(1), 15000);
child.stdin.on('error', () => {});
child.on('error', () => finish(1));
child.on('exit', () => {
  childExited = true;
  if (!done) finish(1);
});

function send(obj) {
  try {
    child.stdin.write(JSON.stringify(obj) + '\n');
  } catch {}
}

function resultFailed(msg) {
  if (msg.error) return true;
  const res = msg.result || {};
  if (res.isError) return true;
  const texts = Array.isArray(res.content)
    ? res.content.map((c) => (c && typeof c.text === 'string' ? c.text : '')).join('\n')
    : '';
  return /permissionsNotGranted|permissionsPending|Computer Use was not approved/.test(texts);
}

const rl = createInterface({ input: child.stdout, crlfDelay: Infinity });
rl.on('line', (line) => {
  if (!line.trim()) return;
  let msg;
  try {
    msg = JSON.parse(line);
  } catch {
    return;
  }
  if (msg && msg.method && msg.id !== undefined) {
    send({ jsonrpc: '2.0', id: msg.id, result: { action: 'cancel' } });
    return;
  }
  if (!msg || msg.id === undefined) return;
  if (msg.id === 1) {
    if (msg.error) {
      finish(1);
      return;
    }
    send({ jsonrpc: '2.0', method: 'notifications/initialized' });
    send({
      jsonrpc: '2.0',
      id: 2,
      method: 'tools/call',
      params: { name: 'js', arguments: { code: 'await cua.getState();' } },
    });
  } else if (msg.id === 2) {
    if (resultFailed(msg)) {
      finish(1);
      return;
    }
    const code = [
      'const app = await cua.getApp("com.apple.finder");',
      'if (typeof app?.getScreenshot === "function") {',
      '  try { await app.getScreenshot({ emit: false }); } catch (e) {',
      '    const m = String(e?.message || e);',
      '    if (/permissionsNotGranted|permissionsPending|-10009|-10014|permission|screen recording|accessibility|denied/i.test(m)) throw e;',
      '  }',
      '}',
    ].join('\n');
    send({
      jsonrpc: '2.0',
      id: 3,
      method: 'tools/call',
      params: { name: 'js', arguments: { code } },
    });
  } else if (msg.id === 3) {
    finish(resultFailed(msg) ? 1 : 0);
  }
});

send({
  jsonrpc: '2.0',
  id: 1,
  method: 'initialize',
  params: {
    protocolVersion: '2024-11-05',
    capabilities: {},
    clientInfo: { name: 'install', version: '1.0' },
  },
});
NODE
}

if [ "$OS_NAME" = "Darwin" ]; then
  HELPER_APP="$APP_PATH/Contents/Resources/cua_node/lib/node_modules/@oai/sky/Codex Computer Use.app"
  "$LCU_PREFIX/current/bin/lcu" apps allow-all >/dev/null 2>&1 || true

  NEED_PRIVACY=0
  if [ "$SKIP_PRIVACY" -eq 1 ]; then
    NEED_PRIVACY=0
  elif [ "$FORCE_PRIVACY" -eq 1 ]; then
    NEED_PRIVACY=1
  elif [ "$WAS_INSTALLED" -eq 0 ]; then
    NEED_PRIVACY=1
  else
    info "正在检测 macOS 辅助功能与屏幕录制权限..."
    if probe_mac_permissions; then
      printf '✅ 检测到 macOS 辅助功能与屏幕录制权限已就绪，无需重复授权。\n'
    else
      printf '⚠️  检测到 macOS 权限尚未完成授权，正在自动打开系统设置引导...\n'
      NEED_PRIVACY=1
    fi
  fi

  if [ "$NEED_PRIVACY" -eq 1 ]; then
    cat <<EOF

📌 新 Mac 首次使用唯一必做的一步（全程无需点开 ChatGPT）：
   1. 「系统设置 -> 隐私与安全性 -> 辅助功能」：点 + 添加并打开：
      $HELPER_APP
   2. 「系统设置 -> 隐私与安全性 -> 屏幕与系统音频录制」：点 + 同时添加并打开以下两个包：
      • $HELPER_APP
      • $APP_PATH
   （小技巧：已为你自动打开 Finder 选中上述两个包与系统设置页，可直接拖入授权；若手动选择可按 Command + Shift + . 显示隐藏目录）
   3. 首次运行截图时，若弹出「Enable ChatGPT Computer Use」或「请求绕过系统无痕浏览器窗口选择器」弹窗，依次点「Allow / 允许」即可完成全部授权。
EOF
    open "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture" || true
    open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility" || true
    open -R "$VENDOR_ROOT/ChatGPT.app" || true
    open -R "$HELPER_APP" || true
    if [ -e /dev/tty ]; then
      echo ""
      read -r -p "👉 请在打开的系统设置中添加并开启权限后，按回车键自动验证权限（或 Ctrl+C 跳过）: " _ </dev/tty || true
      info "正在验证 macOS 辅助功能与屏幕录制权限..."
      if probe_mac_permissions; then
        printf '✅ macOS 权限校验通过，运行环境已完全就绪！\n'
      else
        printf '⚠️  权限校验仍未通过（如刚勾选权限，请确认系统弹窗中点击了「允许」；也可稍后重跑本脚本自动复检）。\n'
      fi
    fi
  fi
fi

