#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

VENV_DIR="${SCRIPT_DIR}/.venv"
PORT="${PORT:-8686}"
HOST="${HOST:-0.0.0.0}"
PYPI_MIRROR="${PIP_INDEX_URL:-https://pypi.tuna.tsinghua.edu.cn/simple}"

if [ ! -d "$VENV_DIR" ]; then
  echo "正在初始化本地 Python 虚拟环境 (.venv)..."
  if command -v uv >/dev/null 2>&1 || [ -x "$HOME/.local/bin/uv" ]; then
    UV_BIN="$(command -v uv || echo "$HOME/.local/bin/uv")"
    "$UV_BIN" venv "$VENV_DIR" --python python3
    "$UV_BIN" pip install --python "$VENV_DIR/bin/python" -i "$PYPI_MIRROR" -r requirements.txt
  else
    python3 -m venv "$VENV_DIR"
    "$VENV_DIR/bin/pip" install -i "$PYPI_MIRROR" -r requirements.txt
  fi
fi

mkdir -p "${SCRIPT_DIR}/data"
export PLANNER_DB="${PLANNER_DB:-${SCRIPT_DIR}/data/planner.db}"
export TZ="${TZ:-Asia/Shanghai}"

echo "启动 Study Panel 本地服务: http://127.0.0.1:${PORT}"
exec "$VENV_DIR/bin/python" -m uvicorn app.main:app --host "$HOST" --port "$PORT" "$@"
