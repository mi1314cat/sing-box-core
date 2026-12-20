#!/usr/bin/env bash
# conf/batch.sh — repo-root compatibility shim (thin wrapper).
#
# Why this exists:
# - Real batch implementation lives at src/conf/batch.sh.
# - install.sh installs src/conf/* into $SRV_ROOT/conf/*, so installed layout
#   already has conf/batch.sh. But the source repo root historically lacked
#   conf/batch.sh while PCC/manifest referenced `conf/batch.sh batch`.
# - This shim restores that entrypoint without copying protocol logic.
#
# Non-destructive: delegates to src/conf/batch.sh for actual work.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REAL_BATCH="$REPO_ROOT/src/conf/batch.sh"

usage() {
  cat <<'EOF'
Usage: conf/batch.sh [command] [options]

Compatibility batch entrypoint for sing-box-core (thin shim).
Real implementation: src/conf/batch.sh

Commands:
  batch            Run non-interactive quick batch generation (PCC compat)
  wipe             Wipe all protocol nodes (delegates)
  main             Open interactive menu (delegates)
  help             Show this help

Options:
  -h, --help       Show this help
  --json           Print machine-readable shim/capability info and exit

Notes:
  - "batch" is accepted for PCC/manifest compatibility (historical entry).
  - In non-TTY mode this shim does not block waiting for menu input.
  - SINGBOX_ANSWERS env var is tolerated for compatibility (if provided).
  - Actual protocol generation logic is in src/conf/batch.sh.
EOF
}

json_out() {
  local real_exists=false
  local real_path="$REAL_BATCH"
  [[ -f "$real_path" ]] && real_exists=true
  # Minimal JSON, no sensitive runtime info.
  printf '{"ok":true,"entry":"conf/batch.sh","compat_shim":true,"real_entry":"src/conf/batch.sh","real_exists":%s,"commands":["batch","wipe","main"],"options":["--help","--json"],"accepts":{"batch_subcommand":true,"singbox_answers_env":true},"noninteractive":true}\n' \
    "$real_exists"
}

# Tolerate legacy env name (PCC-side constant name; may be passed as env).
: "${SINGBOX_ANSWERS:=}"

want_json=0
want_help=0
args=()
for a in "$@"; do
  case "$a" in
    --json) want_json=1 ;;
    -h|--help|help) want_help=1 ;;
    *) args+=("$a") ;;
  esac
done

if (( want_help )); then
  usage
  exit 0
fi
if (( want_json )); then
  json_out
  exit 0
fi

if [[ ! -f "$REAL_BATCH" ]]; then
  echo "conf/batch.sh: real implementation not found: src/conf/batch.sh" >&2
  exit 127
fi

cmd="${args[0]:-}"

# For non-interactive batch, ensure the real script does not block on prompts.
# The real script already honors these env vars; we only set defaults.
prepare_noninteractive_env() {
  export SB_BATCH_QUICK="${SB_BATCH_QUICK:-1}"
  export SB_NONINTERACTIVE="${SB_NONINTERACTIVE:-1}"
  # Prevent server-name prompt in batch_main (it reads SB_SERVER_NAME if set).
  if [[ -z "${SB_SERVER_NAME:-}" && -z "${SB_ARG_SERVER_NAME:-}" ]]; then
    export SB_SERVER_NAME="SB"
  fi
}

case "$cmd" in
  "" )
    # No command: keep menu behavior on TTY; avoid blocking on non-TTY.
    if [[ -t 0 && -t 1 ]]; then
      exec bash "$REAL_BATCH" main
    fi
    usage >&2
    exit 2
    ;;
  batch)
    prepare_noninteractive_env
    # PCC historically piped menu answers ("2\n0\n") to stdin. Preserve that:
    # if stdin is a pipe/file with caller-provided data, pass through.
    # if stdin is /dev/null or no usable TTY input, feed menu answers ourselves.
    # Menu answers for quick-batch: "2" = quick generate, "0" = exit menu.
    # Honor SINGBOX_ANSWERS env if provided (compat), else default.
    _sb_answers="${SINGBOX_ANSWERS:-2\n0\n}"
    if [[ ! -t 0 ]]; then
      stdin_target="$(readlink -f /dev/stdin 2>/dev/null || true)"
      if [[ "$stdin_target" == "/dev/null" ]]; then
        printf '%b' "$_sb_answers" | bash "$REAL_BATCH" main
        exit $?
      fi
      # Pipe/file stdin: pass through (PCC compat). Real batch.sh ignores
      # argv and consumes menu answers from stdin; do not pass "batch" arg.
      exec bash "$REAL_BATCH" main
    fi
    # Explicit batch command on TTY: run quick batch without menu interaction.
    printf '%b' "$_sb_answers" | bash "$REAL_BATCH" main
    exit $?
    ;;
  wipe)
    exec bash "$REAL_BATCH" "${args[@]}"
    ;;
  main)
    exec bash "$REAL_BATCH" "${args[@]}"
    ;;
  *)
    # Forward-compat: pass unknown commands/options through.
    exec bash "$REAL_BATCH" "${args[@]}"
    ;;
esac
