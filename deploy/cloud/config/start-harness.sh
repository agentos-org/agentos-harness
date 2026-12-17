#!/usr/bin/env bash
set -euo pipefail

env_file="$(dirname "${BASH_SOURCE[0]}")/harness.env"
while IFS= read -r setting || [[ -n "$setting" ]]; do
  setting="${setting%$'\r'}"
  case "$setting" in
    ""|\#*) continue ;;
  esac
  if [[ ! "$setting" =~ ^[a-zA-Z_][a-zA-Z0-9_]*= ]]; then
    printf 'Invalid KEY=value entry in %s\n' "$env_file" >&2
    exit 1
  fi
  export "$setting"
done < "$env_file"

if [ ! -f /usr/local/share/harness-runtime-ready ]; then
  apt-get update
  apt-get install -y --no-install-recommends \
    ca-certificates libatomic1 libssl3t64 libstdc++6 util-linux zlib1g
  rm -rf /var/lib/apt/lists/*
  touch /usr/local/share/harness-runtime-ready
fi

pids=()
stop_workers() {
  kill "${pids[@]}" 2>/dev/null || true
  wait || true
}
trap "exit 143" TERM
trap "exit 130" INT
trap stop_workers EXIT

install -d -o "$HARNESS_UID" -g "$HARNESS_GID" /var/lib/harness/shared

start_worker() {
  local engine="$1" port="$2"
  shift 2
  env "HOME=/var/lib/harness/$engine" \
    "HARNESS_DATA_DIR=/var/lib/harness/shared" \
    "HARNESS_BACKEND=$engine" "HARNESS_CLOUD_PORT=$port" "$@" \
    setpriv --reuid="$HARNESS_UID" --regid="$HARNESS_GID" --clear-groups ./bin/server &
  pids+=("$!")
}

start_worker codex 9541
start_worker deepseek 9542
start_worker agentos 9540 \
  HARNESS_CLOUD_HOST=0.0.0.0 \
  HARNESS_CLOUD_CODEX_URL=http://127.0.0.1:9541 \
  HARNESS_CLOUD_DEEPSEEK_URL=http://127.0.0.1:9542

wait -n
exit 1
