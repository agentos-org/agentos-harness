#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s <linux-arm64|linux-x64>\n' "$0"
}

if [[ "$#" -eq 1 && "$1" == "--help" ]]; then
  usage
  exit 0
fi
if [[ "$#" -ne 1 ]]; then
  usage >&2
  exit 2
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="$1"
case "$TARGET" in
  linux-arm64) PLATFORM=linux/arm64 ;;
  linux-x64) PLATFORM=linux/amd64 ;;
  *) usage >&2; exit 2 ;;
esac

APT_MIRROR="${HARNESS_APT_MIRROR:-https://mirrors.ustc.edu.cn/debian}"
NPM_REGISTRY="${HARNESS_NPM_REGISTRY:-${npm_config_registry:-https://registry.npmmirror.com}}"
DART_ARCHIVE_BASE="${HARNESS_DART_ARCHIVE_BASE:-https://storage.flutter-io.cn/dart-archive}"
DOCKERFILE="$ROOT_DIR/tool/Dockerfile.cloud-builder"
PNPM_VERSION="$(sed -nE 's/^[[:space:]]*"packageManager"[[:space:]]*:[[:space:]]*"pnpm@([^"]+)".*/\1/p' "$ROOT_DIR/web/package.json")"
if [[ -z "$PNPM_VERSION" ]]; then
  printf 'Error: web/package.json must declare a pnpm version.\n' >&2
  exit 1
fi
if command -v sha256sum >/dev/null 2>&1; then
  HASH_COMMAND=(sha256sum)
else
  HASH_COMMAND=(shasum -a 256)
fi
IMAGE_KEY="$({ cat "$DOCKERFILE"; printf '\n%s\n%s\n%s\n%s\n%s\n' "$PLATFORM" "$PNPM_VERSION" "$APT_MIRROR" "$NPM_REGISTRY" "$DART_ARCHIVE_BASE"; } | "${HASH_COMMAND[@]}" | awk '{print $1}')"
IMAGE="agentos-harness-cloud-builder:$IMAGE_KEY"
if docker image inspect "$IMAGE" >/dev/null 2>&1; then
  printf '==> Reuse build image: %s\n' "$IMAGE"
else
  docker build --platform "$PLATFORM" --build-arg "PNPM_VERSION=$PNPM_VERSION" \
    --build-arg "APT_MIRROR=$APT_MIRROR" --build-arg "NPM_REGISTRY=$NPM_REGISTRY" \
    --build-arg "DART_ARCHIVE_BASE=$DART_ARCHIVE_BASE" --tag "$IMAGE" - <"$DOCKERFILE"
fi

mkdir -p "$ROOT_DIR/build"
ARCHIVE="$ROOT_DIR/build/agentos-harness-$TARGET.tar.gz"
TEMP_ARCHIVE="$(mktemp "$ARCHIVE.XXXXXX")"
trap 'rm -f "$TEMP_ARCHIVE"' EXIT

docker run --rm --platform "$PLATFORM" \
  --volume "$ROOT_DIR:/workspace" \
  --volume /workspace/web/node_modules \
  --volume "agentos-harness-pnpm-$TARGET:/pnpm/store" \
  --env pnpm_config_store_dir=/pnpm/store \
  --workdir /workspace \
  --env VITE_BASE_PATH=/agentos-server/apps/harness/ \
  --env HARNESS_VENDOR_ARTIFACTS_DIR=/workspace/build/engine-cache \
  --env HARNESS_BUILD_ENGINE_ARTIFACTS=1 \
  --env HARNESS_REQUIRE_ENGINE_ARTIFACTS=1 \
  --env HARNESS_ALLOW_DIRTY_LOCAL_BUILD \
  --env "PUB_HOSTED_URL=${HARNESS_PUB_HOSTED_URL:-https://pub.flutter-io.cn}" \
  --env "npm_config_registry=$NPM_REGISTRY" \
  --entrypoint bash "$IMAGE" -euc '
    git config --global --add safe.directory /workspace
    for engine in codex codex-relay deepseek-harness; do
      git config --global --add safe.directory "/workspace/vendor/$engine"
    done
    git lfs install --skip-smudge --skip-repo >&2

    stage="$(mktemp -d)"
    export HARNESS_ENGINE_BUILD_DIR="$stage/vendor"
    bash tool/build_agentos_bundle.sh "$1" "$stage/agentos-bundle" >&2
    (cd "$stage/agentos-bundle" && sha256sum -c --quiet SHA256SUMS) >&2
    tar -C "$stage" -czf - agentos-bundle
  ' bash "$TARGET" >"$TEMP_ARCHIVE"

mv -f "$TEMP_ARCHIVE" "$ARCHIVE"
printf '==> Cloud Harness package: %s\n' "$ARCHIVE"
