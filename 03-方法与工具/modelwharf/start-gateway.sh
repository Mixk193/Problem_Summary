#!/usr/bin/env bash
# 启动本地 modelwharf 网关（仅监听 127.0.0.1:8317），已运行则直接跳过。
set -euo pipefail

NODE_BIN="$HOME/.local/opt/node-v22.23.5-linux-x64/bin"
GW_DIR="$HOME/modelwharf"
PORT="${WH_PORT:-8317}"
HOST="127.0.0.1"
LOG="$GW_DIR/logs/gateway.log"
PID_FILE="$GW_DIR/gateway.pid"

export PATH="$NODE_BIN:$PATH"

health_url="http://$HOST:$PORT/health"
if curl -sS --noproxy '*' -m 2 "$health_url" 2>/dev/null | grep -q '"ok":true'; then
    echo "modelwharf 已在运行: $health_url"
    exit 0
fi

# 端口被其他进程占用时不要盲目启动
if command -v ss >/dev/null 2>&1 && ss -ltn 2>/dev/null | grep -q ":$PORT "; then
    echo "错误: 端口 $PORT 已被占用，但网关健康检查未通过" >&2
    exit 1
fi

mkdir -p "$(dirname "$LOG")"
cd "$GW_DIR"
setsid nohup env WH_HOST="$HOST" WH_PORT="$PORT" "$NODE_BIN/node" src/server.js >> "$LOG" 2>&1 &
echo $! > "$PID_FILE"
disown 2>/dev/null || true

for i in $(seq 1 30); do
    if curl -sS --noproxy '*' -m 2 "$health_url" 2>/dev/null | grep -q '"ok":true'; then
        echo "modelwharf 已启动: $health_url (pid $(cat "$PID_FILE"))"
        exit 0
    fi
    sleep 1
done

echo "错误: 网关启动超时，请查看 $LOG" >&2
exit 1
