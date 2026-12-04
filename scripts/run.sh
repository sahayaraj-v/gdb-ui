#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG="${CONFIG:-debug}"

if [[ "${NO_BUILD:-0}" != "1" ]]; then
  swift build --package-path "${REPO_ROOT}" -c "${CONFIG}" --product GDBUI
fi

BIN_PATH="${REPO_ROOT}/.build/${CONFIG}/GDBUI"
if [[ ! -x "${BIN_PATH}" ]]; then
  BIN_DIR="$(swift build --package-path "${REPO_ROOT}" -c "${CONFIG}" --show-bin-path)"
  BIN_PATH="${BIN_DIR}/GDBUI"
fi

if [[ ! -x "${BIN_PATH}" ]]; then
  echo "Error: GDBUI binary not found at ${BIN_PATH}" >&2
  exit 1
fi

exec "${BIN_PATH}" "$@"
