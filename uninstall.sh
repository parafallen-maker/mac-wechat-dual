#!/bin/bash
set -euo pipefail

echo ""
echo "======================================================"
echo "  🧹 正在停用并移除「微信2」自动跟随更新服务"
echo "======================================================"

PLIST_PATH="$HOME/Library/LaunchAgents/com.local.wechat2.autosync.plist"
SYNC_BIN="$HOME/.local/bin/wechat2-sync.sh"

launchctl bootout "gui/$(id -u)/com.local.wechat2.autosync" 2>/dev/null || true
if [ -f "/tmp/com.local.wechat2.sync.lock/pid" ]; then
    OLD_WAIT_PID="$(cat /tmp/com.local.wechat2.sync.lock/pid 2>/dev/null || true)"
    if [ -n "$OLD_WAIT_PID" ] && kill -0 "$OLD_WAIT_PID" 2>/dev/null; then
        kill -TERM "$OLD_WAIT_PID" 2>/dev/null || true
    fi
    rm -rf /tmp/com.local.wechat2.sync.lock
fi
rm -f "$PLIST_PATH" "$SYNC_BIN"

echo ""
echo "✅ 自动跟随更新服务与脚本已彻底移除！"
echo "💡 说明：为了保护你的数据安全，已有的「微信2」应用与聊天记录均完整保留。"
echo "   如果你也不再需要第二个微信，直接去「访达 → 应用程序」把「微信2」拖进废纸篓即可。"
echo ""
