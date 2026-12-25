#!/bin/bash
DIR="$(cd "$(dirname "$0")" && pwd)"
bash "$DIR/uninstall.sh"
echo ""
read -n 1 -s -r -p "按任意键关闭此窗口..."
echo ""
