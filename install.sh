#!/bin/bash
set -euo pipefail

echo ""
echo "======================================================"
echo "  🟢 Mac 微信双开 + 自动跟随更新 一键配置工具 (v1.1)"
echo "======================================================"
echo ""

if [ "$(uname -s)" != "Darwin" ]; then
    echo "❌ 本工具仅支持苹果 macOS 电脑。"
    exit 1
fi

SRC="/Applications/WeChat.app"
DST="/Applications/WeChat2.app"
SYNC_BIN="$HOME/.local/bin/wechat2-sync.sh"
PLIST_PATH="$HOME/Library/LaunchAgents/com.local.wechat2.autosync.plist"

if [ ! -d "$SRC" ]; then
    echo "❌ 未在「应用程序」中找到微信（/Applications/WeChat.app）。"
    echo "👉 请先从微信官网 https://mac.weixin.qq.com 下载并安装 Mac 版微信，再运行本命令！"
    exit 1
fi

if [ -d "$SRC/Contents/_MASReceipt" ]; then
    echo "⚠️  提示：检测到你的主微信可能来自 Mac App Store。"
    echo "   App Store 版受苹果商店加密限制可能无法双开；如果稍后「微信2」打不开，"
    echo "   请前往微信官网 https://mac.weixin.qq.com 下载安装包覆盖安装主微信即可。"
    echo ""
fi

FIRST_INSTALL=0
if [ ! -d "$DST" ]; then
    FIRST_INSTALL=1
fi

echo "⏳ [第 1 步 / 共 3 步] 正在写入免密自动同步与原生弹窗脚本..."
mkdir -p "$HOME/.local/bin" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"

# 若之前已安装过后台服务，先平滑卸载旧服务并释放等待锁
launchctl bootout "gui/$(id -u)/com.local.wechat2.autosync" 2>/dev/null || true
if [ -f "/tmp/com.local.wechat2.sync.lock/pid" ]; then
    OLD_WAIT_PID="$(cat /tmp/com.local.wechat2.sync.lock/pid 2>/dev/null || true)"
    if [ -n "$OLD_WAIT_PID" ] && kill -0 "$OLD_WAIT_PID" 2>/dev/null; then
        kill -TERM "$OLD_WAIT_PID" 2>/dev/null || true
        sleep 1
    fi
    rm -rf /tmp/com.local.wechat2.sync.lock
fi

cat <<'SYNC_EOF' > "$SYNC_BIN"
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

# 防止并发执行
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    OLD_LOCK_PID="$(cat "$LOCK_DIR/pid" 2>/dev/null || echo "")"
    if [ -n "$OLD_LOCK_PID" ] && kill -0 "$OLD_LOCK_PID" 2>/dev/null; then
        log "已有同步任务正在运行 (PID: $OLD_LOCK_PID)，跳过本次触发。"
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

# 自动触发时稍作等待，确保主微信自身更新落盘完成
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

get_wechat2_pid() {
    pgrep -f "^/Applications/WeChat2\.app/Contents/MacOS/WeChat( |$)" | head -n 1 || true
}

quit_wechat2_gracefully() {
    local pid
    pid="$(get_wechat2_pid)"
    [ -z "$pid" ] && return 0
    kill -TERM "$pid" 2>/dev/null || true
    for _ in $(seq 1 30); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.2
    done
    return 1
}

# 使用 macOS 内核 kqueue (EVFILT_PROC / NOTE_EXIT) 零轮询阻塞等待进程退出（0% CPU，<1ms 唤醒）
wait_pid_exit() {
    local target_pid="$1"
    if [ -x /usr/bin/python3 ]; then
        /usr/bin/python3 - "$target_pid" <<'PY' 2>/dev/null || true
import select, sys
pid = int(sys.argv[1])
kq = select.kqueue()
try:
    ev = select.kevent(
        pid,
        filter=select.KQ_FILTER_PROC,
        flags=select.KQ_EV_ADD | select.KQ_EV_ENABLE | select.KQ_EV_ONESHOT,
        fflags=select.KQ_NOTE_EXIT,
    )
    kq.control([ev], 1, None)
except ProcessLookupError:
    pass
PY
    fi
    while kill -0 "$target_pid" 2>/dev/null; do
        sleep 0.2
    done
}

# 通过 macOS 原生 CoreFoundation (CFUserNotification) 弹出带微信图标的升级确认框（无需脚本编辑器，支持后台服务直接弹窗）
prompt_upgrade_or_wait() {
    local target_pid="$1"
    local old_ver="${DST_VER:-旧版本}"
    local new_ver="${SRC_VER}"
    local icon_path="$SRC/Contents/Resources/AppIcon.icns"
    local user_choice="LATER"

    if [ -x /usr/bin/python3 ]; then
        user_choice="$(/usr/bin/python3 - "$target_pid" "$old_ver" "$new_ver" "$icon_path" <<'PY' 2>/dev/null || echo "LATER"
import ctypes, os, select, sys, threading

pid = int(sys.argv[1])
old_ver, new_ver, icon_path = sys.argv[2], sys.argv[3], sys.argv[4]

cf = ctypes.cdll.LoadLibrary("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
cf.CFStringCreateWithCString.restype = ctypes.c_void_p
cf.CFURLCreateWithFileSystemPath.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_long, ctypes.c_bool]
cf.CFURLCreateWithFileSystemPath.restype = ctypes.c_void_p
cf.CFDictionaryCreate.argtypes = [
    ctypes.c_void_p,
    ctypes.POINTER(ctypes.c_void_p),
    ctypes.POINTER(ctypes.c_void_p),
    ctypes.c_long,
    ctypes.c_void_p,
    ctypes.c_void_p,
]
cf.CFDictionaryCreate.restype = ctypes.c_void_p
cf.CFUserNotificationCreate.argtypes = [
    ctypes.c_void_p,
    ctypes.c_double,
    ctypes.c_ulong,
    ctypes.POINTER(ctypes.c_int32),
    ctypes.c_void_p,
]
cf.CFUserNotificationCreate.restype = ctypes.c_void_p
cf.CFUserNotificationReceiveResponse.argtypes = [
    ctypes.c_void_p,
    ctypes.c_double,
    ctypes.POINTER(ctypes.c_ulong),
]
cf.CFUserNotificationReceiveResponse.restype = ctypes.c_int32
cf.CFUserNotificationCancel.argtypes = [ctypes.c_void_p]
cf.CFUserNotificationCancel.restype = ctypes.c_int32

kUTF8 = 0x08000100
def cfstr(s: str):
    return cf.CFStringCreateWithCString(None, s.encode("utf-8"), kUTF8)

kHeader = ctypes.c_void_p.in_dll(cf, "kCFUserNotificationAlertHeaderKey")
kMsg = ctypes.c_void_p.in_dll(cf, "kCFUserNotificationAlertMessageKey")
kDef = ctypes.c_void_p.in_dll(cf, "kCFUserNotificationDefaultButtonTitleKey")
kAlt = ctypes.c_void_p.in_dll(cf, "kCFUserNotificationAlternateButtonTitleKey")
kIcon = ctypes.c_void_p.in_dll(cf, "kCFUserNotificationIconURLKey")
key_cb = ctypes.addressof(ctypes.c_int.in_dll(cf, "kCFTypeDictionaryKeyCallBacks"))
val_cb = ctypes.addressof(ctypes.c_int.in_dll(cf, "kCFTypeDictionaryValueCallBacks"))

msg = (
    f"检测到主微信已更新，新版「微信2」已在后台签名就绪：\n\n"
    f"• 当前运行版本：{old_ver}\n"
    f"• 最新可用版本：{new_ver}\n\n"
    f"是否现在自动重启「微信2」完成升级？"
)

key_list = [kHeader, kMsg, kDef, kAlt]
val_list = [cfstr("微信2 升级确认"), cfstr(msg), cfstr("立即重启升级"), cfstr("稍后（退出时自动更新）")]
if os.path.exists(icon_path):
    icon_url = cf.CFURLCreateWithFileSystemPath(None, cfstr(icon_path), 0, False)
    if icon_url:
        key_list.append(kIcon)
        val_list.append(icon_url)

n = len(key_list)
keys = (ctypes.c_void_p * n)(*key_list)
vals = (ctypes.c_void_p * n)(*val_list)
d = cf.CFDictionaryCreate(None, keys, vals, n, key_cb, val_cb)

err = ctypes.c_int32(0)
notif = cf.CFUserNotificationCreate(None, 300.0, 1, ctypes.byref(err), d)
if not notif:
    print("LATER")
    sys.exit(0)

state = {"exited_early": False}
def watch_exit():
    kq = select.kqueue()
    try:
        ev = select.kevent(
            pid,
            filter=select.KQ_FILTER_PROC,
            flags=select.KQ_EV_ADD | select.KQ_EV_ENABLE | select.KQ_EV_ONESHOT,
            fflags=select.KQ_NOTE_EXIT,
        )
        kq.control([ev], 1, None)
    except ProcessLookupError:
        pass
    state["exited_early"] = True
    cf.CFUserNotificationCancel(notif)

t = threading.Thread(target=watch_exit, daemon=True)
t.start()

resp_flags = ctypes.c_ulong(0)
cf.CFUserNotificationReceiveResponse(notif, 300.0, ctypes.byref(resp_flags))
btn = resp_flags.value & 0x3

if state["exited_early"]:
    print("EXITED")
elif btn == 0:
    print("NOW")
else:
    print("LATER")
PY
)"
    fi

    if [ "$user_choice" = "NOW" ]; then
        log "用户确认「立即重启升级」，正在平滑重启微信2..."
        RESTART_AFTER=1
        quit_wechat2_gracefully || true
    elif [ "$user_choice" = "EXITED" ]; then
        log "检测到微信2已手动退出，自动收起确认框并立即执行替换..."
    else
        log "用户选择「稍后」，已转入内核 kqueue (0% CPU) 等待微信2 (PID: $target_pid) 退出后毫秒级自动替换..."
        wait_pid_exit "$target_pid"
    fi
}

atomic_swap_bundle() {
    if [ -e "$DST" ] && [ ! -w "$DST" ]; then
        log "检测到旧版 WeChat2.app 为 root 属主，正在请求一次系统管理员授权清理历史遗留目录..."
        /usr/bin/osascript -e 'do shell script "rm -rf /Applications/WeChat2.app" with administrator privileges'
        mv "$STAGE" "$DST"
    else
        local old_tmp="/Applications/.WeChat2.old.$$.app"
        rm -rf "$old_tmp"
        if [ -e "$DST" ]; then
            mv "$DST" "$old_tmp"
        fi
        mv "$STAGE" "$DST"
        rm -rf "$old_tmp"
    fi

    local lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    if [ -x "$lsregister" ]; then
        "$lsregister" -f "$DST" >/dev/null 2>&1 || true
    fi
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

INITIAL_PID="$(get_wechat2_pid)"
RESTART_AFTER=0

if [ -n "$INITIAL_PID" ]; then
    if [ "$MODE" = "--restart" ]; then
        RESTART_AFTER=1
        log "正在平滑退出运行中的微信2 (PID: $INITIAL_PID)..."
        if ! quit_wechat2_gracefully; then
            log "微信2未能自动退出，请先手动退出微信2后再试。"
            exit 1
        fi
    elif [ "$MODE" != "--auto" ]; then
        log "检测到微信2正在运行，请先退出微信2（或附加 --restart 参数自动重启升级）。"
        exit 1
    fi
fi

# 1. 预先在临时目录完成 APFS 写时复制克隆与重签名（不影响当前正在运行的微信2）
rm -rf "$STAGE"
log "1/4 正在通过 APFS 克隆主微信 (${SRC_VER})..."
if ! cp -cR "$SRC" "$STAGE" 2>/dev/null; then
    cp -R "$SRC" "$STAGE"
fi
chmod -R u+w "$STAGE"

# 2. 修改 Bundle ID 与应用显示名称（保留固定 ID，100% 继承原有聊天记录）
log "2/4 正在写入独立 Bundle ID ($BUNDLE_ID) 与本地化名称「微信2」..."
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
log "3/4 正在清除隔离属性并执行本地重签名..."
/usr/bin/xattr -cr "$STAGE"
/usr/bin/codesign --force --deep --sign - "$STAGE"
/usr/bin/codesign --verify --verbose=1 "$STAGE"

# 4. 若微信2正在运行，弹出带微信图标的原生确认框让用户选择「立即重启升级」或「稍后退出时自动更新」
CURRENT_PID="$(get_wechat2_pid)"
if [ "$MODE" = "--auto" ] && [ -n "$CURRENT_PID" ]; then
    log "新版微信2 (${SRC_VER}) 已预签名就绪，正在弹窗请求用户确认升级..."
    prompt_upgrade_or_wait "$CURRENT_PID"
fi

log "4/4 正在执行毫秒级原子替换..."
atomic_swap_bundle
log "同步完成！微信2 已更新至 ${SRC_SHORT_VER} (${SRC_VER})。"

if [ "$RESTART_AFTER" -eq 1 ]; then
    log "正在重新启动微信2..."
    open "$DST"
fi
SYNC_EOF

chmod +x "$SYNC_BIN"

echo "⏳ [第 2 步 / 共 3 步] 正在生成或更新「微信2」应用..."
"$SYNC_BIN" --restart

echo "⏳ [第 3 步 / 共 3 步] 正在开启后台自动跟随更新服务..."
cat <<PLIST_EOF > "$PLIST_PATH"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.local.wechat2.autosync</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$SYNC_BIN</string>
        <string>--auto</string>
    </array>
    <key>WatchPaths</key>
    <array>
        <string>/Applications/WeChat.app</string>
        <string>/Applications/WeChat.app/Contents/Info.plist</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>StandardOutPath</key>
    <string>$HOME/Library/Logs/wechat2-sync-launchd.log</string>
    <key>StandardErrorPath</key>
    <string>$HOME/Library/Logs/wechat2-sync-launchd.log</string>
</dict>
</plist>
PLIST_EOF

launchctl bootout "gui/$(id -u)/com.local.wechat2.autosync" 2>/dev/null || true
for _ in 1 2 3 4 5; do
    if ! launchctl print "gui/$(id -u)/com.local.wechat2.autosync" >/dev/null 2>&1; then
        break
    fi
    sleep 0.5
done

for attempt in 1 2 3; do
    if launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH" 2>/dev/null; then
        break
    fi
    sleep 1
done

if [ "$FIRST_INSTALL" -eq 1 ] || ! pgrep -f "^/Applications/WeChat2\.app/Contents/MacOS/WeChat( |$)" >/dev/null 2>&1; then
    open "$DST" || true
fi

CUR_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$DST/Contents/Info.plist" 2>/dev/null || echo "最新版")"

echo ""
echo "🎉 大功告成！「微信2」(v${CUR_VER}) 已为你打开并配置好自动更新！"
echo "------------------------------------------------------"
echo "📌 接下来你只需要："
echo "  1. 在弹出的「微信2」窗口扫码登录第 2 个微信号；"
echo "  2. 右键底部程序坞里的「微信2」图标 → 选项 → 在程序坞中保留；"
echo "  3. 以后微信有新版本时，只在主「微信」里点更新，新版会在后台预签名后弹窗供你一键重启升级（或退出时毫秒级自动更新）！"
echo "======================================================"
echo ""
