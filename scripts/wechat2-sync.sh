#!/bin/bash
set -euo pipefail

SRC="/Applications/WeChat.app"
DST="/Applications/WeChat2.app"
STAGE="/Applications/.WeChat2.staging.app"
BUNDLE_ID="com.tencent.xinWeChat2"
LOCK_DIR="/tmp/com.local.wechat2.sync.lock"
LOG_FILE="$HOME/Library/Logs/wechat2-sync.log"

MODE="${1:-manual}" # --auto | --force | --restart | manual

mkdir -p "$HOME/Library/Logs"

log() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    echo "$msg" >> "$LOG_FILE"
    if [ "$MODE" != "--auto" ]; then
        echo "$msg"
    fi
}

notify() {
    local title="$1"
    local body="$2"
    /usr/bin/osascript -e "display notification \"$body\" with title \"$title\"" >/dev/null 2>&1 || true
}

# 防止并发执行
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    OLD_PID="$(cat "$LOCK_DIR/pid" 2>/dev/null || echo "")"
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
        log "已有同步任务正在运行 (PID: $OLD_PID)，跳过本次触发。"
        exit 0
    fi
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR"
fi
echo "$$" > "$LOCK_DIR/pid"

cleanup() {
    rm -rf "$STAGE" "$LOCK_DIR"
}
trap cleanup EXIT
trap 'cleanup; exit 0' INT TERM

# 自动触发时稍作等待，确保主微信自身更新写入已完成
if [ "$MODE" = "--auto" ]; then
    sleep 3
fi

if [ ! -d "$SRC" ] || [ ! -f "$SRC/Contents/Info.plist" ] || [ ! -x "$SRC/Contents/MacOS/WeChat" ]; then
    log "未检测到完整的主微信 ($SRC)，退出。"
    exit 0
fi

get_ver() {
    local plist="$1/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Print :WeChatBundleVersion" "$plist" 2>/dev/null \
        || /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$plist" 2>/dev/null \
        || echo ""
}

get_short_ver() {
    local plist="$1/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$plist" 2>/dev/null || echo "未知版本"
}

SRC_VER="$(get_ver "$SRC")"
SRC_SHORT_VER="$(get_short_ver "$SRC")"
DST_VER=""
DST_BID=""

if [ -f "$DST/Contents/Info.plist" ]; then
    DST_VER="$(get_ver "$DST")"
    DST_BID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$DST/Contents/Info.plist" 2>/dev/null || echo "")"
fi

if [ "$MODE" != "--force" ] && [ "$SRC_VER" = "$DST_VER" ] && [ "$DST_BID" = "$BUNDLE_ID" ]; then
    log "版本已一致 (${SRC_SHORT_VER} / ${SRC_VER})，无需重新生成。"
    exit 0
fi

log "检测到版本差异：主微信=${SRC_SHORT_VER} (${SRC_VER})，微信2=${DST_VER:-首次安装}。准备同步..."

is_wechat2_running() {
    pgrep -f "^/Applications/WeChat2\.app/Contents/MacOS/WeChat( |$)" >/dev/null 2>&1
}

RESTART_AFTER=0
if is_wechat2_running; then
    if [ "$MODE" = "--restart" ]; then
        RESTART_AFTER=1
        log "正在平滑退出运行中的微信2..."
        /usr/bin/osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
        for _ in $(seq 1 20); do
            is_wechat2_running || break
            sleep 0.5
        done
        if is_wechat2_running; then
            WECHAT2_PID="$(pgrep -f "^/Applications/WeChat2\.app/Contents/MacOS/WeChat( |$)" || true)"
            if [ -n "$WECHAT2_PID" ]; then
                kill -TERM $WECHAT2_PID 2>/dev/null || true
                sleep 2
            fi
        fi
        if is_wechat2_running; then
            log "微信2未能自动退出，请先手动退出微信2后再试。"
            exit 1
        fi
    elif [ "$MODE" = "--auto" ]; then
        log "微信2正在运行中，等待退出后自动完成升级..."
        notify "微信2 自动更新就绪" "主微信已升级至 ${SRC_SHORT_VER}，退出「微信2」后将自动同步新版本"
        while is_wechat2_running; do
            for _ in 1 2 3 4 5; do
                is_wechat2_running || break 2
                sleep 1
            done
        done
        sleep 1
    else
        log "检测到微信2正在运行，请先退出微信2（或附加 --restart 参数自动重启升级）。"
        exit 1
    fi
fi

# 1. 在临时目录使用 APFS 写时复制 (cp -cR) 秒级克隆
rm -rf "$STAGE"
log "1/4 正在极速克隆主微信 (${SRC_SHORT_VER})..."
if ! cp -cR "$SRC" "$STAGE" 2>/dev/null; then
    cp -R "$SRC" "$STAGE"
fi
chmod -R u+w "$STAGE"

# 2. 修改 Bundle ID 与应用显示名称（保留固定 ID，100% 继承原有聊天记录）
log "2/4 正在配置独立账号标识与名称「微信2」..."
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$STAGE/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName WeChat2" "$STAGE/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName WeChat2" "$STAGE/Contents/Info.plist"

for lang in zh-Hans zh-Hant; do
    STRINGS_FILE="$STAGE/Contents/Resources/${lang}.lproj/InfoPlist.strings"
    if [ -f "$STRINGS_FILE" ]; then
        /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName 微信2" -c "Set :CFBundleName 微信2" "$STRINGS_FILE" >/dev/null 2>&1 || true
    fi
done
EN_STRINGS="$STAGE/Contents/Resources/en.lproj/InfoPlist.strings"
if [ -f "$EN_STRINGS" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName WeChat2" -c "Set :CFBundleName WeChat2" "$EN_STRINGS" >/dev/null 2>&1 || true
fi

# 3. 清除隔离属性并执行本地 Ad-hoc 重签名
log "3/4 正在完成 macOS 本地安全签名（约需 5 秒）..."
/usr/bin/xattr -cr "$STAGE"
/usr/bin/codesign --force --deep --sign - "$STAGE"
/usr/bin/codesign --verify --verbose=1 "$STAGE"

# 4. 原子替换旧副本（若旧副本为历史遗留的 root 属主，仅首次弹窗请求清理权限）
log "4/4 正在启用新版「微信2」..."
if [ -e "$DST" ] && [ ! -w "$DST" ]; then
    log "检测到旧版 WeChat2.app 为管理员(root)权限创建，请在弹出的窗口中验证指纹或密码清理一次（以后再也不用输密码）..."
    /usr/bin/osascript -e 'do shell script "rm -rf /Applications/WeChat2.app" with administrator privileges'
else
    rm -rf "$DST"
fi

mv "$STAGE" "$DST"

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [ -x "$LSREGISTER" ]; then
    "$LSREGISTER" -f "$DST" >/dev/null 2>&1 || true
fi

log "同步完成！「微信2」已就绪，当前版本 ${SRC_SHORT_VER}。"
notify "微信2 已就绪" "已同步至最新版本 ${SRC_SHORT_VER}，可随时打开使用"

if [ "$RESTART_AFTER" -eq 1 ]; then
    log "正在重新打开「微信2」..."
    open "$DST"
fi
