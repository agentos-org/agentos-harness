#!/usr/bin/env bash
# Build the Harness artifacts consumed by AgentOS.
#
# Output layout:
#   <output>/ui/                 Shared local/remote WebUI
#   <output>/server/bundle/      Dart server bundle and optional engines
#
# The AgentOS repository has a small adapter that stages these outputs into
# webshell/apps/harness and assets/bin/harness_server/<platform>. This script is
# also useful when producing a target bundle outside the AgentOS checkout.
#
# Usage:
#   ./tool/build_agentos_bundle.sh host [output-dir]
#   ./tool/build_agentos_bundle.sh linux-arm64 [output-dir]
#   VITE_BASE_PATH=/agentos-server/apps/harness/ ./tool/build_agentos_bundle.sh linux-arm64 [output-dir]

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="${1:-host}"
OUTPUT_DIR="${2:-${ROOT_DIR}/build/agentos-bundle}"
PNPM_BIN="${HARNESS_PNPM_BIN:-pnpm}"
NODE_BIN="${HARNESS_NODE_BIN:-node}"
DART_BIN="${HARNESS_DART_BIN:-dart}"
SERVER_BUNDLE="${HARNESS_SERVER_BUNDLE:-}"
BUILD_ENGINE_ARTIFACTS="${HARNESS_BUILD_ENGINE_ARTIFACTS:-0}"
REQUIRE_ENGINE_ARTIFACTS="${HARNESS_REQUIRE_ENGINE_ARTIFACTS:-0}"
VENDOR_ARTIFACTS_DIR="${HARNESS_VENDOR_ARTIFACTS_DIR:-${ROOT_DIR}/artifacts}"
VENDOR_ARTIFACTS_UPDATE="${HARNESS_VENDOR_ARTIFACTS_UPDATE:-1}"
VENDOR_ARTIFACT_MANIFEST_SCHEMA="1"
ALLOW_DIRTY_LOCAL_BUILD="${HARNESS_ALLOW_DIRTY_LOCAL_BUILD:-0}"
INITIAL_SOURCE_STATUS=""

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

host_platform() {
  case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) echo "darwin-arm64" ;;
    Darwin-x86_64) echo "darwin-x64" ;;
    Linux-aarch64) echo "linux-arm64" ;;
    Linux-x86_64) echo "linux-x64" ;;
    *) echo "unknown" ;;
  esac
}

case "${TARGET}" in
  --checksum-selftest) PLATFORM="selftest" ;;
  host) PLATFORM="$(host_platform)" ;;
  darwin-arm64|darwin-x64|linux-arm64|linux-x64) PLATFORM="${TARGET}" ;;
  *) fail "unsupported Harness target: ${TARGET}" ;;
esac
[ "${PLATFORM}" != "unknown" ] || fail "unsupported host platform"

case "${VENDOR_ARTIFACTS_DIR}" in
  /*) ;;
  *) VENDOR_ARTIFACTS_DIR="${ROOT_DIR}/${VENDOR_ARTIFACTS_DIR}" ;;
esac
case "${OUTPUT_DIR}" in
  /*) ;;
  *) OUTPUT_DIR="$(pwd)/${OUTPUT_DIR}" ;;
esac
output_parent="$(dirname "${OUTPUT_DIR}")"
if [ -d "${output_parent}" ]; then
  OUTPUT_DIR="$(cd "${output_parent}" && pwd)/$(basename "${OUTPUT_DIR}")"
fi
case "${OUTPUT_DIR}" in
  "${VENDOR_ARTIFACTS_DIR}"|"${VENDOR_ARTIFACTS_DIR}"/*)
    fail "output-dir must not be inside the vendor artifact cache: ${OUTPUT_DIR}"
    ;;
esac

vendor_source_metadata() {
  local relative_path="$1"
  local source_commit=""
  local source_tree=""

  command -v git >/dev/null 2>&1 || return 1
  [ "$(git -C "${ROOT_DIR}" rev-parse --is-inside-work-tree 2>/dev/null)" = "true" ] ||
    return 1

  # A cache must never hide a tracked or untracked source change. Generated
  # build output under vendor is ignored and therefore does not invalidate it.
  git -C "${ROOT_DIR}" diff --quiet -- "${relative_path}" || return 1
  git -C "${ROOT_DIR}" diff --cached --quiet -- "${relative_path}" || return 1
  [ -z "$(git -C "${ROOT_DIR}" status --porcelain=v1 --untracked-files=all -- "${relative_path}")" ] ||
    return 1

  local source_mode source_type source_path
  read -r source_mode source_type source_commit source_path < <(
    git -C "${ROOT_DIR}" ls-tree HEAD -- "${relative_path}"
  )
  [ "${source_mode}" = "160000" ] && [ "${source_type}" = "commit" ] || return 1
  # Gitlinks pin vendor sources independently of unrelated Harness commits.
  # Preserve the existing manifest's source_tree field using that immutable pin.
  source_tree="${source_commit}"
  printf '%s\t%s\n' "${source_commit}" "${source_tree}"
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

write_bundle_checksums() {
  local root="$1"
  local sums="${root}/SHA256SUMS"
  local file relative hash
  : >"${sums}"
  while IFS= read -r file; do
    relative="${file#"${root}/"}"
    hash="$(sha256_file "${file}")"
    printf '%s  %s\n' "${hash}" "${relative}" >>"${sums}"
  done < <(find "${root}/server" "${root}/ui" "${root}/source-revision" "${root}/contract-version" -type f | sort)
}

assert_clean_release_tree() {
  command -v git >/dev/null 2>&1 || fail "formal release refused: git is required for source-revision"
  [ "$(git -C "${ROOT_DIR}" rev-parse --is-inside-work-tree 2>/dev/null)" = "true" ] ||
    fail "formal release refused: source revision is unavailable"
  INITIAL_SOURCE_STATUS="$(git -C "${ROOT_DIR}" status --porcelain=v1 --untracked-files=all -- . ':(exclude)artifacts')"
  if [ "${ALLOW_DIRTY_LOCAL_BUILD}" = "1" ]; then
    if [ -n "${INITIAL_SOURCE_STATUS}" ]; then
      echo "WARNING: building a dirty local Harness tree; bundle revision will be tagged dirty-local" >&2
    fi
    return 0
  fi
  git -C "${ROOT_DIR}" diff --quiet ||
    fail "formal release refused: worktree is dirty; source revision will not be forged"
  git -C "${ROOT_DIR}" diff --cached --quiet ||
    fail "formal release refused: worktree is dirty; source revision will not be forged"
  [ -z "$(git -C "${ROOT_DIR}" status --porcelain=v1 --untracked-files=all)" ] ||
    fail "formal release refused: worktree is dirty; source revision will not be forged"
}

write_release_metadata() {
  local root="$1"
  local revision
  # A build may refresh the vendored binary cache. Source and build inputs
  # outside that cache must still match the revision checked at startup.
  local current_source_status
  current_source_status="$(git -C "${ROOT_DIR}" status --porcelain=v1 --untracked-files=all -- . ':(exclude)artifacts')"
  if [ "${ALLOW_DIRTY_LOCAL_BUILD}" = "1" ]; then
    [ "${current_source_status}" = "${INITIAL_SOURCE_STATUS}" ] ||
      fail "local build refused: source status changed during build"
  else
    [ -z "${current_source_status}" ] ||
      fail "formal release refused: source changed during build"
  fi
  revision="$(git -C "${ROOT_DIR}" rev-parse HEAD)"
  if [ "${ALLOW_DIRTY_LOCAL_BUILD}" = "1" ] && [ -n "${current_source_status}" ]; then
    revision="${revision}-dirty-local"
  fi
  printf '%s\n' "${revision}" >"${root}/source-revision"
  printf '%s\n' remote-harness-v3 >"${root}/contract-version"
  write_bundle_checksums "${root}"
}

if [ "${1:-}" = "--checksum-selftest" ]; then
  selftest_root="$(mktemp -d "${TMPDIR:-/tmp}/harness-checksum.XXXXXX")"
  mkdir -p "${selftest_root}/server/bundle" "${selftest_root}/ui"
  printf 'server-bytes\n' >"${selftest_root}/server/bundle/marker"
  printf 'ui-bytes\n' >"${selftest_root}/ui/index.html"
  printf '%040d\n' 0 >"${selftest_root}/source-revision"
  printf '%s\n' remote-harness-v3 >"${selftest_root}/contract-version"
  printf 'outside\n' >"${selftest_root}/extra.txt"
  write_bundle_checksums "${selftest_root}"
  [ "$(wc -l <"${selftest_root}/SHA256SUMS" | tr -d ' ')" = "4" ] ||
    fail "checksum coverage is not exactly server, ui, revision and contract"
  grep -q '  source-revision$' "${selftest_root}/SHA256SUMS" ||
    fail "checksum omitted source-revision"
  grep -q '  contract-version$' "${selftest_root}/SHA256SUMS" ||
    fail "checksum omitted contract-version"
  grep -q 'extra.txt' "${selftest_root}/SHA256SUMS" &&
    fail "checksum covered a file outside server/ui/metadata"
  while read -r hash relative; do
    [ "$(sha256_file "${selftest_root}/${relative}")" = "${hash}" ] ||
      fail "checksum mismatch for ${relative}"
  done <"${selftest_root}/SHA256SUMS"
  rm -rf "${selftest_root}"
  echo "checksum selftest ok"
  exit 0
fi

assert_clean_release_tree

manifest_value() {
  local key="$1"
  local manifest="$2"
  [ -f "${manifest}" ] || return 1
  awk -F= -v key="${key}" '$1 == key {print substr($0, index($0, "=") + 1); exit}' "${manifest}"
}

cached_component_matches() {
  local component="$1"
  local source_commit="$2"
  local source_tree="$3"
  local artifact_name="$4"
  local executable="$5"
  local artifact_path="${VENDOR_ARTIFACT_PLATFORM_DIR}/${artifact_name}"
  local expected_sha256=""

  [ -n "${source_commit}" ] && [ -n "${source_tree}" ] || return 1
  [ "$(manifest_value schema "${VENDOR_ARTIFACT_MANIFEST}")" = "${VENDOR_ARTIFACT_MANIFEST_SCHEMA}" ] || return 1
  [ "$(manifest_value platform "${VENDOR_ARTIFACT_MANIFEST}")" = "${PLATFORM}" ] || return 1
  [ "$(manifest_value "${component}_source_commit" "${VENDOR_ARTIFACT_MANIFEST}")" = "${source_commit}" ] || return 1
  [ "$(manifest_value "${component}_source_tree" "${VENDOR_ARTIFACT_MANIFEST}")" = "${source_tree}" ] || return 1
  [ -f "${artifact_path}" ] || return 1
  if [ "${executable}" = "1" ]; then
    [ -x "${artifact_path}" ] || return 1
  fi
  expected_sha256="$(manifest_value "${component}_sha256" "${VENDOR_ARTIFACT_MANIFEST}")"
  [ -n "${expected_sha256}" ] || return 1
  [ "$(sha256_file "${artifact_path}")" = "${expected_sha256}" ] || return 1
}

command -v "${PNPM_BIN}" >/dev/null 2>&1 || fail "${PNPM_BIN} is required"
command -v "${NODE_BIN}" >/dev/null 2>&1 || fail "${NODE_BIN} is required"
command -v "${DART_BIN}" >/dev/null 2>&1 || fail "${DART_BIN} is required"
command -v rsync >/dev/null 2>&1 || fail "rsync is required"
if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
  fail "sha256sum or shasum is required for vendor artifact verification"
fi

WEB_ROOT="${ROOT_DIR}/web"
SERVER_ROOT="${ROOT_DIR}/web/server"
[ -f "${WEB_ROOT}/package.json" ] || fail "missing ${WEB_ROOT}/package.json"
[ -f "${SERVER_ROOT}/pubspec.yaml" ] || fail "missing ${SERVER_ROOT}/pubspec.yaml"

prepare_web_dependencies() {
  if [ ! -x "${WEB_ROOT}/node_modules/.bin/vite" ]; then
    (
      cd "${WEB_ROOT}"
      CI="${CI:-true}" "${PNPM_BIN}" install \
        --frozen-lockfile --package-import-method copy
    )
  fi
}

if [ "${TARGET}" != "host" ] && [ "${PLATFORM}" != "$(host_platform)" ] &&
  [ -z "${SERVER_BUNDLE}" ]; then
  fail "cross-target builds require HARNESS_SERVER_BUNDLE=${PLATFORM} bundle"
fi

echo "==> Build Harness WebUI (${TARGET})"
prepare_web_dependencies
(
  cd "${WEB_ROOT}"
  VITE_BASE_PATH="${VITE_BASE_PATH:-/apps/harness/}" VITE_HARNESS_API_URL='' "${PNPM_BIN}" build
)
[ -f "${WEB_ROOT}/dist/index.html" ] || fail "WebUI build did not produce dist/index.html"

server_build_root=""
if [ -n "${SERVER_BUNDLE}" ]; then
  [ -d "${SERVER_BUNDLE}" ] || fail "server bundle is unavailable: ${SERVER_BUNDLE}"
else
  server_build_root="$(mktemp -d "${TMPDIR:-/tmp}/harness-server.XXXXXX")"
  # Pub records its host in the lockfile. Keep the release checkout intact
  # and enforce the same package versions and checksums on the mirror.
  if [ -n "${PUB_HOSTED_URL:-}" ] && [ "${PUB_HOSTED_URL}" != "https://pub.dev" ]; then
    pub_root="${server_build_root}/source"
    server_build_root="${server_build_root}/output"
    mkdir -p "${pub_root}/web/server"
    ln -s "${ROOT_DIR}/lib" "${ROOT_DIR}/pubspec.yaml" "${pub_root}/"
    cp -R "${SERVER_ROOT}/bin" "${SERVER_ROOT}/lib" "${SERVER_ROOT}/pubspec.yaml" "${pub_root}/web/server/"
    sed "s|https://pub.dev|${PUB_HOSTED_URL%/}|g" "${SERVER_ROOT}/pubspec.lock" > "${pub_root}/web/server/pubspec.lock"
    SERVER_ROOT="${pub_root}/web/server"
    DART_PUB_GET_ARGS="--enforce-lockfile ${DART_PUB_GET_ARGS:-}"
  fi
  (
    cd "${SERVER_ROOT}"
    "${DART_BIN}" pub get ${DART_PUB_GET_ARGS:-}
    "${DART_BIN}" build cli --target bin/server.dart --output "${server_build_root}"
  )
  SERVER_BUNDLE="${server_build_root}/bundle"
fi
[ -x "${SERVER_BUNDLE}/bin/server" ] || fail "missing ${SERVER_BUNDLE}/bin/server"

echo "==> Stage Harness bundle: ${OUTPUT_DIR}"
rm -rf "${OUTPUT_DIR}"
mkdir -p "${OUTPUT_DIR}/ui" "${OUTPUT_DIR}/server/bundle"
rsync -a "${WEB_ROOT}/dist/" "${OUTPUT_DIR}/ui/"
rsync -a "${SERVER_BUNDLE}/" "${OUTPUT_DIR}/server/bundle/"

engine_profile="release"
rust_target=""
case "${PLATFORM}" in
  linux-arm64) rust_target="aarch64-unknown-linux-gnu" ;;
  linux-x64) rust_target="x86_64-unknown-linux-gnu" ;;
esac

codex_app_server_override="${HARNESS_CODEX_APP_SERVER_BIN:-}"
codex_relay_override="${HARNESS_CODEX_RELAY_BIN:-}"
deepseek_runtime_override="${HARNESS_DEEPSEEK_RUNTIME_DIR:-}"

codex_source_commit=""
codex_source_tree=""
if codex_metadata="$(vendor_source_metadata vendor/codex 2>/dev/null)"; then
  IFS=$'\t' read -r codex_source_commit codex_source_tree <<<"${codex_metadata}"
fi
relay_source_commit=""
relay_source_tree=""
if relay_metadata="$(vendor_source_metadata vendor/codex-relay 2>/dev/null)"; then
  IFS=$'\t' read -r relay_source_commit relay_source_tree <<<"${relay_metadata}"
fi
deepseek_source_commit=""
deepseek_source_tree=""
if deepseek_metadata="$(vendor_source_metadata vendor/deepseek-harness 2>/dev/null)"; then
  IFS=$'\t' read -r deepseek_source_commit deepseek_source_tree <<<"${deepseek_metadata}"
fi

VENDOR_ARTIFACT_PLATFORM_DIR="${VENDOR_ARTIFACTS_DIR}/${PLATFORM}"
VENDOR_ARTIFACT_MANIFEST="${VENDOR_ARTIFACT_PLATFORM_DIR}/manifest.env"
cached_codex_app_server=0
cached_codex_relay=0
cached_deepseek=0
if [ -z "${codex_app_server_override}" ] &&
  cached_component_matches \
    codex_app_server "${codex_source_commit}" "${codex_source_tree}" \
    codex-app-server 1; then
  cached_codex_app_server=1
  echo "==> Reuse cached Codex app-server (${PLATFORM})"
fi
if [ -z "${codex_relay_override}" ] &&
  cached_component_matches \
    codex_relay "${relay_source_commit}" "${relay_source_tree}" \
    codex-relay 1; then
  cached_codex_relay=1
  echo "==> Reuse cached Codex relay (${PLATFORM})"
fi
if [ -z "${deepseek_runtime_override}" ] &&
  cached_component_matches \
    deepseek "${deepseek_source_commit}" "${deepseek_source_tree}" \
    deepseek-harness.tar.gz 0; then
  cached_deepseek=1
  echo "==> Reuse cached DeepSeek Harness runtime (${PLATFORM})"
fi

# Cloud builds use fresh Linux sources so Cargo.lock rewrites and host-native
# node_modules or target outputs cannot affect the checkout or the new cache.
engine_dir="${HARNESS_ENGINE_BUILD_DIR:-${ROOT_DIR}/vendor}"
if [ -n "${HARNESS_ENGINE_BUILD_DIR:-}" ]; then
  for engine in codex codex-relay deepseek-harness; do
    case "${engine}" in
      codex) [ "${cached_codex_app_server}" = 0 ] || continue ;;
      codex-relay) [ "${cached_codex_relay}" = 0 ] || continue ;;
      deepseek-harness) [ "${cached_deepseek}" = 0 ] || continue ;;
    esac
    source_dir="${ROOT_DIR}/vendor/${engine}"
    [ -e "${source_dir}/.git" ] || fail "Initialize vendor/${engine} with git submodule update --init --recursive"
    mkdir -p "${engine_dir}/${engine}"
    git -C "${source_dir}" ls-files -z --cached --others --exclude-standard |
      rsync -a --from0 --files-from=- "${source_dir}/" "${engine_dir}/${engine}/"
  done
fi
codex_manifest="${engine_dir}/codex/codex-rs/Cargo.toml"
relay_manifest="${engine_dir}/codex-relay/Cargo.toml"

vendor_codex_app_server_built=0
vendor_codex_relay_built=0
vendor_deepseek_built=0
if [ "${BUILD_ENGINE_ARTIFACTS}" = "1" ]; then
  need_cargo=0
  if [ -f "${codex_manifest}" ] &&
    [ "${cached_codex_app_server}" = "0" ] &&
    [ -z "${codex_app_server_override}" ]; then
    need_cargo=1
  fi
  if [ -f "${relay_manifest}" ] &&
    [ "${cached_codex_relay}" = "0" ] &&
    [ -z "${codex_relay_override}" ]; then
    need_cargo=1
  fi
  if [ "${need_cargo}" = "1" ]; then
    if [ -n "${HARNESS_RUST_VERSION:-}" ]; then
      export RUSTUP_TOOLCHAIN="${HARNESS_RUST_VERSION}"
      rustup toolchain install "${RUSTUP_TOOLCHAIN}" --profile minimal --no-self-update
    fi
    command -v cargo >/dev/null 2>&1 || fail "cargo is required when vendor artifacts need rebuilding"
  fi

  if [ -f "${codex_manifest}" ] &&
    [ "${cached_codex_app_server}" = "0" ] &&
    [ -z "${codex_app_server_override}" ]; then
    echo "==> Build Codex app-server (${PLATFORM})"
    if [ -n "${rust_target}" ]; then
      cargo build --manifest-path "${codex_manifest}" -p codex-app-server --release --target "${rust_target}"
    else
      cargo build --manifest-path "${codex_manifest}" -p codex-app-server --release
    fi
    vendor_codex_app_server_built=1
  fi
  if [ -f "${relay_manifest}" ] &&
    [ "${cached_codex_relay}" = "0" ] &&
    [ -z "${codex_relay_override}" ]; then
    echo "==> Build Codex relay (${PLATFORM})"
    if [ -n "${rust_target}" ]; then
      cargo build --manifest-path "${relay_manifest}" --release --target "${rust_target}"
    else
      cargo build --manifest-path "${relay_manifest}" --release
    fi
    vendor_codex_relay_built=1
  fi

  # DeepSeek's Node runtime is not cross-compiled here. A cache is the path
  # for a foreign platform; source builds are only valid on the host platform.
  if [ -z "${deepseek_runtime_override}" ] &&
    [ "${cached_deepseek}" = "0" ] &&
    [ "${PLATFORM}" = "$(host_platform)" ] &&
    [ -f "${engine_dir}/deepseek-harness/package.json" ]; then
    deepseek_root="${engine_dir}/deepseek-harness"
    (
      # The isolated cloud source copy has no .git for DeepSeek's build metadata.
      if [ -n "${HARNESS_ENGINE_BUILD_DIR:-}" ]; then
        DSH_CLIENT_COMMIT_HASH="$(git -C "${ROOT_DIR}/vendor/deepseek-harness" rev-parse HEAD)"
        export DSH_CLIENT_COMMIT_HASH
      fi
      cd "${deepseek_root}"
      if [ ! -d node_modules ]; then
        "${PNPM_BIN}" install --frozen-lockfile --package-import-method copy
      fi
      if [ -n "${HARNESS_ENGINE_BUILD_DIR:-}" ]; then
        # Avoid overlapping the memory-heavy host check and client compiler in Docker.
        "${PNPM_BIN}" run build --serial
      else
        "${PNPM_BIN}" run build
      fi
    )
    vendor_deepseek_built=1
  fi
fi

deepseek_root="${deepseek_runtime_override}"
if [ -z "${deepseek_root}" ] && [ "${PLATFORM}" = "$(host_platform)" ]; then
  deepseek_root="${engine_dir}/deepseek-harness"
fi

deepseek_cache_extract_parent=""
if [ "${cached_deepseek}" = "1" ]; then
  command -v tar >/dev/null 2>&1 || fail "tar is required to unpack cached DeepSeek Harness artifacts"
  deepseek_cache_extract_parent="$(mktemp -d "${TMPDIR:-/tmp}/agentos-dsh-cache.XXXXXX")"
  mkdir -p "${deepseek_cache_extract_parent}/runtime"
  tar -xzf "${VENDOR_ARTIFACT_PLATFORM_DIR}/deepseek-harness.tar.gz" \
    -C "${deepseek_cache_extract_parent}/runtime"
  [ -f "${deepseek_cache_extract_parent}/runtime/lib/bin.js" ] ||
    fail "cached DeepSeek Harness runtime is incomplete: missing lib/bin.js"
  [ -d "${deepseek_cache_extract_parent}/runtime/node_modules" ] ||
    fail "cached DeepSeek Harness runtime is incomplete: missing node_modules"
  deepseek_root="${deepseek_cache_extract_parent}/runtime"
fi

stage_binary() {
  local source="$1"
  local destination="$2"
  if [ -x "${source}" ]; then
    mkdir -p "$(dirname "${destination}")"
    # `install` on macOS may copy extended attributes with copyfile(3). For
    # large Linux engine artifacts this can dominate staging time, and those
    # attributes are not needed in the release bundle.
    if [ "$(uname -s)" = "Darwin" ] &&
      ! cp -c -f "${source}" "${destination}" 2>/dev/null; then
      cp -f "${source}" "${destination}"
    elif [ "$(uname -s)" != "Darwin" ]; then
      cp -f "${source}" "${destination}"
    fi
    chmod 0755 "${destination}"
    return 0
  fi
  return 1
}

prune_non_target_node_pty_prebuilds() {
  local runtime_root="$1"
  local expected_prebuild=""
  local prebuild_root="${runtime_root}/node_modules/node-pty/prebuilds"

  case "${PLATFORM}" in
    linux-arm64) expected_prebuild="linux-arm64" ;;
    linux-x64) expected_prebuild="linux-x64" ;;
    *) return 0 ;;
  esac

  [ -d "${prebuild_root}" ] || return 0

  # pnpm deploy may retain node-pty prebuilds for every OS and CPU. Keep only
  # the target Linux prebuild so a Linux release never ships another Linux ELF
  # architecture by accident.
  find "${prebuild_root}" -mindepth 1 -maxdepth 1 -type d \
    ! -name "${expected_prebuild}" -exec rm -rf {} +
}

codex_app_server="${codex_app_server_override:-${engine_dir}/codex/codex-rs/target/${engine_profile}/codex-app-server}"
codex_relay="${codex_relay_override:-${engine_dir}/codex-relay/target/${engine_profile}/codex-relay}"
if [ "${cached_codex_app_server}" = "1" ]; then
  codex_app_server="${VENDOR_ARTIFACT_PLATFORM_DIR}/codex-app-server"
fi
if [ "${cached_codex_relay}" = "1" ]; then
  codex_relay="${VENDOR_ARTIFACT_PLATFORM_DIR}/codex-relay"
fi
if [ -n "${rust_target}" ] && [ "${cached_codex_app_server}" = "0" ]; then
  [ -x "${codex_app_server}" ] || codex_app_server="${engine_dir}/codex/codex-rs/target/${rust_target}/${engine_profile}/codex-app-server"
fi
if [ -n "${rust_target}" ] && [ "${cached_codex_relay}" = "0" ]; then
  [ -x "${codex_relay}" ] || codex_relay="${engine_dir}/codex-relay/target/${rust_target}/${engine_profile}/codex-relay"
fi

codex_app_server_staged=0
if stage_binary "${codex_app_server}" \
  "${OUTPUT_DIR}/server/bundle/vendor/codex/codex-rs/target/release/codex-app-server"; then
  codex_app_server_staged=1
fi
codex_relay_staged=0
if stage_binary "${codex_relay}" \
  "${OUTPUT_DIR}/server/bundle/vendor/codex-relay/target/release/codex-relay"; then
  codex_relay_staged=1
fi

stage_deepseek_runtime() {
  local source_root="$1"
  local destination_root="$2"
  local deploy_parent=""
  local deploy_root=""

  if [ -f "${source_root}/apps/cli/lib/bin.js" ] &&
    [ -f "${source_root}/apps/cli/package.json" ] &&
    [ -d "${source_root}/node_modules" ]; then
    deploy_parent="$(mktemp -d "${TMPDIR:-/tmp}/agentos-dsh-deploy.XXXXXX")"
    deploy_root="${deploy_parent}/runtime"
    echo "==> Deploy DeepSeek Harness production runtime"
    "${PNPM_BIN}" --dir "${source_root}" \
      --filter @deepseek-ai/dsh deploy --prod --legacy \
      --config.allow-unused-patches=true \
      --config.node-linker=hoisted \
      --config.auto-install-peers=false \
      --config.link-workspace-packages=true \
      "${deploy_root}"
    if [ -d "${source_root}/vendor/group" ]; then
      mkdir -p "${deploy_root}/node_modules/@deepseek-ai/cordis-plugin-group"
      rsync -a --delete --exclude 'node_modules/' \
        "${source_root}/vendor/group/" \
        "${deploy_root}/node_modules/@deepseek-ai/cordis-plugin-group/"
    fi
    for workspace_package in cosmokit schemastery; do
      if [ -d "${source_root}/vendor/${workspace_package}" ]; then
        rm -rf "${deploy_root}/node_modules/@deepseek-ai/${workspace_package}"
        mkdir -p "${deploy_root}/node_modules/@deepseek-ai/${workspace_package}"
        rsync -a --delete --exclude 'node_modules/' \
          "${source_root}/vendor/${workspace_package}/" \
          "${deploy_root}/node_modules/@deepseek-ai/${workspace_package}/"
      fi
    done
    if [ -d "${source_root}/apps/cli" ]; then
      rm -rf "${deploy_root}/node_modules/@deepseek-ai/dsh"
      mkdir -p "${deploy_root}/node_modules/@deepseek-ai/dsh"
      rsync -a --delete "${source_root}/apps/cli/lib/" \
        "${deploy_root}/node_modules/@deepseek-ai/dsh/lib/"
      rsync -a "${source_root}/apps/cli/package.json" \
        "${deploy_root}/node_modules/@deepseek-ai/dsh/package.json"
    fi
  elif [ -f "${source_root}/lib/bin.js" ] &&
    [ -d "${source_root}/node_modules" ]; then
    deploy_parent="$(mktemp -d "${TMPDIR:-/tmp}/agentos-dsh-prebuilt.XXXXXX")"
    deploy_root="${deploy_parent}/runtime"
    mkdir -p "${deploy_root}"
    rsync -a --delete "${source_root}/" "${deploy_root}/"
  else
    return 1
  fi

  "${NODE_BIN}" "${ROOT_DIR}/tool/materialize_node_runtime.mjs" "${deploy_root}"
  prune_non_target_node_pty_prebuilds "${deploy_root}"
  local dsh_home
  dsh_home="$(mktemp -d "${TMPDIR:-/tmp}/agentos-dsh-home.XXXXXX")"
  if ! DSH_HOME="${dsh_home}" "${NODE_BIN}" "${deploy_root}/lib/bin.js" --help >/dev/null; then
    rm -rf "${dsh_home}" "${deploy_parent}"
    return 1
  fi
  mkdir -p "${destination_root}"
  rsync -a --delete "${deploy_root}/" "${destination_root}/"
  rm -rf "${dsh_home}" "${deploy_parent}"
  return 0
}

deepseek_cache_runtime_root=""
write_vendor_artifact_cache() {
  local cache_parent=""
  local cache_dir=""
  local cache_manifest=""

  [ "${VENDOR_ARTIFACTS_UPDATE}" != "0" ] || return 0
  if [ "${vendor_codex_app_server_built}" = "0" ] &&
    [ "${vendor_codex_relay_built}" = "0" ] &&
    [ "${vendor_deepseek_built}" = "0" ]; then
    return 0
  fi

  if { [ "${vendor_codex_app_server_built}" = "1" ] &&
    { [ -z "${codex_source_commit}" ] || [ -z "${codex_source_tree}" ]; }; } ||
    { [ "${vendor_codex_relay_built}" = "1" ] &&
      { [ -z "${relay_source_commit}" ] || [ -z "${relay_source_tree}" ]; }; } ||
    { [ "${vendor_deepseek_built}" = "1" ] &&
      { [ -z "${deepseek_source_commit}" ] || [ -z "${deepseek_source_tree}" ]; }; }; then
    echo "==> [警告] vendor source is dirty or has no Git revision; skip artifact cache update" >&2
    return 0
  fi

  command -v tar >/dev/null 2>&1 || fail "tar is required to update cached DeepSeek Harness artifacts"
  cache_parent="$(mktemp -d "${TMPDIR:-/tmp}/harness-vendor-cache.XXXXXX")"
  cache_dir="${cache_parent}/${PLATFORM}"
  mkdir -p "${cache_dir}"

  if [ "${vendor_codex_app_server_built}" = "1" ]; then
    [ -x "${codex_app_server}" ] || fail "Codex app-server build did not produce an executable"
    install -m 0755 "${codex_app_server}" "${cache_dir}/codex-app-server"
  elif [ "${cached_codex_app_server}" = "1" ]; then
    install -m 0755 "${VENDOR_ARTIFACT_PLATFORM_DIR}/codex-app-server" \
      "${cache_dir}/codex-app-server"
  fi

  if [ "${vendor_codex_relay_built}" = "1" ]; then
    [ -x "${codex_relay}" ] || fail "Codex relay build did not produce an executable"
    install -m 0755 "${codex_relay}" "${cache_dir}/codex-relay"
  elif [ "${cached_codex_relay}" = "1" ]; then
    install -m 0755 "${VENDOR_ARTIFACT_PLATFORM_DIR}/codex-relay" \
      "${cache_dir}/codex-relay"
  fi

  if [ "${vendor_deepseek_built}" = "1" ]; then
    [ -n "${deepseek_cache_runtime_root}" ] ||
      fail "DeepSeek Harness build did not produce a deployable runtime"
    tar -czf "${cache_dir}/deepseek-harness.tar.gz" \
      -C "${deepseek_cache_runtime_root}" .
  elif [ "${cached_deepseek}" = "1" ]; then
    install -m 0644 "${VENDOR_ARTIFACT_PLATFORM_DIR}/deepseek-harness.tar.gz" \
      "${cache_dir}/deepseek-harness.tar.gz"
  fi

  cache_manifest="${cache_dir}/manifest.env"
  {
    printf '# Generated by tool/build_agentos_bundle.sh; do not edit.\n'
    printf 'schema=%s\n' "${VENDOR_ARTIFACT_MANIFEST_SCHEMA}"
    printf 'platform=%s\n' "${PLATFORM}"
    if [ -f "${cache_dir}/codex-app-server" ]; then
      printf 'codex_app_server_source_commit=%s\n' "${codex_source_commit}"
      printf 'codex_app_server_source_tree=%s\n' "${codex_source_tree}"
      printf 'codex_app_server_sha256=%s\n' "$(sha256_file "${cache_dir}/codex-app-server")"
    fi
    if [ -f "${cache_dir}/codex-relay" ]; then
      printf 'codex_relay_source_commit=%s\n' "${relay_source_commit}"
      printf 'codex_relay_source_tree=%s\n' "${relay_source_tree}"
      printf 'codex_relay_sha256=%s\n' "$(sha256_file "${cache_dir}/codex-relay")"
    fi
    if [ -f "${cache_dir}/deepseek-harness.tar.gz" ]; then
      printf 'deepseek_source_commit=%s\n' "${deepseek_source_commit}"
      printf 'deepseek_source_tree=%s\n' "${deepseek_source_tree}"
      printf 'deepseek_sha256=%s\n' "$(sha256_file "${cache_dir}/deepseek-harness.tar.gz")"
    fi
  } >"${cache_manifest}"

  mkdir -p "${VENDOR_ARTIFACTS_DIR}"
  rm -rf "${VENDOR_ARTIFACT_PLATFORM_DIR}"
  mv "${cache_dir}" "${VENDOR_ARTIFACT_PLATFORM_DIR}"
  rm -rf "${cache_parent}"
  echo "==> Updated vendor artifact cache: ${VENDOR_ARTIFACT_PLATFORM_DIR}"
}

deepseek_staged=0
if [ -n "${deepseek_root}" ] &&
  { [ -f "${deepseek_root}/apps/cli/lib/bin.js" ] ||
    [ -f "${deepseek_root}/lib/bin.js" ]; } &&
  [ -d "${deepseek_root}/node_modules" ]; then
  if [ "${vendor_deepseek_built}" = "1" ] &&
    [ "${VENDOR_ARTIFACTS_UPDATE}" != "0" ]; then
    deepseek_cache_runtime_parent="$(mktemp -d "${TMPDIR:-/tmp}/agentos-dsh-cache-build.XXXXXX")"
    deepseek_cache_runtime_root="${deepseek_cache_runtime_parent}/runtime"
    if ! stage_deepseek_runtime "${deepseek_root}" "${deepseek_cache_runtime_root}"; then
      rm -rf "${deepseek_cache_runtime_parent}"
      fail "DeepSeek Harness runtime staging failed"
    fi
    mkdir -p "${OUTPUT_DIR}/server/bundle/vendor/deepseek-harness"
    rsync -a --delete "${deepseek_cache_runtime_root}/" \
      "${OUTPUT_DIR}/server/bundle/vendor/deepseek-harness/"
  else
    if ! stage_deepseek_runtime \
      "${deepseek_root}" "${OUTPUT_DIR}/server/bundle/vendor/deepseek-harness"; then
      fail "DeepSeek Harness runtime staging failed"
    fi
  fi
  deepseek_staged=1
fi

write_vendor_artifact_cache
if [ -n "${deepseek_cache_extract_parent}" ]; then
  rm -rf "${deepseek_cache_extract_parent}"
fi
if [ -n "${deepseek_cache_runtime_parent:-}" ]; then
  rm -rf "${deepseek_cache_runtime_parent}"
fi

if [ "${codex_app_server_staged}" = "0" ]; then
  echo "==> [警告] Harness package has no Codex app-server artifact"
fi
if [ "${codex_relay_staged}" = "0" ]; then
  echo "==> [警告] Harness package has no Codex relay artifact"
fi
if [ "${deepseek_staged}" = "0" ]; then
  echo "==> [警告] Harness package has no DeepSeek Harness runtime"
fi
if [ "${REQUIRE_ENGINE_ARTIFACTS}" = "1" ] &&
  { [ "${codex_app_server_staged}" = "0" ] ||
    [ "${codex_relay_staged}" = "0" ] ||
    [ "${deepseek_staged}" = "0" ]; }; then
  fail "HARNESS_REQUIRE_ENGINE_ARTIFACTS=1 but one or more engine artifacts are missing"
fi

write_release_metadata "${OUTPUT_DIR}"
echo "==> Harness bundle ready"
echo "    Revision: ${OUTPUT_DIR}/source-revision"
echo "    Contract: ${OUTPUT_DIR}/contract-version"
echo "    Checksums: ${OUTPUT_DIR}/SHA256SUMS"
echo "    UI: ${OUTPUT_DIR}/ui/index.html"
echo "    Server: ${OUTPUT_DIR}/server/bundle/bin/server"
echo "    Engines: codex-app-server=${codex_app_server_staged}, codex-relay=${codex_relay_staged}, deepseek=${deepseek_staged}"
