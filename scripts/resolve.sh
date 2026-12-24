#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET_ENV="${REPO_ROOT}/config/target.env"
PACKAGES_FILE="${REPO_ROOT}/config/packages.txt"
CUSTOM_PKG_DIR="${REPO_ROOT}/custom-packages"

read_env_value() {
  local key="$1"
  local file="$2"
  [[ -f "$file" ]] || return 0
  tr -d '\r' < "$file" \
    | grep -E "^[[:space:]]*${key}=" \
    | tail -n 1 \
    | sed -E "s/^[[:space:]]*${key}=[[:space:]]*//" \
    | sed -E 's/^"(.*)"$/\1/; s/^'\''(.*)'\''$/\1/'
}

cfg_version="$(read_env_value OPENWRT_VERSION "$TARGET_ENV")"
cfg_target="$(read_env_value TARGET "$TARGET_ENV")"
cfg_subtarget="$(read_env_value SUBTARGET "$TARGET_ENV")"
cfg_profile="$(read_env_value PROFILE "$TARGET_ENV")"
cfg_rootfs_partsize="$(read_env_value ROOTFS_PARTSIZE "$TARGET_ENV")"

VERSION="${INPUT_VERSION:-${cfg_version:-latest}}"
TARGET="${INPUT_TARGET:-${cfg_target:-x86}}"
SUBTARGET="${INPUT_SUBTARGET:-${cfg_subtarget:-64}}"
PROFILE="${INPUT_PROFILE:-${cfg_profile:-generic}}"
ROOTFS_PARTSIZE="${INPUT_ROOTFS_PARTSIZE:-${cfg_rootfs_partsize:-}}"

if [[ -z "$VERSION" || "$VERSION" == "latest" ]]; then
  echo "Resolving latest official OpenWrt stable release..." >&2
  VERSION="$(
    curl -fsSL --retry 3 --retry-delay 2 "https://downloads.openwrt.org/releases/" \
      | grep -oE 'href="[0-9]+\.[0-9]+\.[0-9]+/"' \
      | sed -E 's/href="([0-9]+\.[0-9]+\.[0-9]+)\/"/\1/' \
      | sort -uV \
      | tail -n 1
  )"
fi

if [[ -z "$VERSION" ]]; then
  echo "ERROR: Failed to resolve OpenWrt version." >&2
  exit 1
fi

BASE_URL="https://downloads.openwrt.org/releases/${VERSION}/targets/${TARGET}/${SUBTARGET}"
echo "Inspecting target directory: ${BASE_URL}/" >&2
INDEX_HTML="$(curl -fsSL --retry 3 --retry-delay 2 "${BASE_URL}/")"

IB_FILE="$(
  printf '%s' "$INDEX_HTML" \
    | grep -oE 'openwrt-imagebuilder-[^"'\''<>[:space:]]+\.tar\.zst' \
    | sort -u \
    | head -n 1 || true
)"

if [[ -z "$IB_FILE" ]]; then
  IB_FILE="$(
    printf '%s' "$INDEX_HTML" \
      | grep -oE 'openwrt-imagebuilder-[^"'\''<>[:space:]]+\.tar\.xz' \
      | sort -u \
      | head -n 1 || true
  )"
fi

if [[ -z "$IB_FILE" ]]; then
  echo "ERROR: No ImageBuilder archive found at ${BASE_URL}/" >&2
  exit 1
fi

IB_DIR="${IB_FILE%.tar.zst}"
IB_DIR="${IB_DIR%.tar.xz}"
IB_URL="${BASE_URL}/${IB_FILE}"

PACKAGES_HASH="$(
  {
    if [[ -f "$PACKAGES_FILE" ]]; then
      tr -d '\r' < "$PACKAGES_FILE" | sed -E 's/#.*$//; s/^[[:space:]]+//; s/[[:space:]]+$//' | grep -v '^$' | sort || true
    fi
    if [[ -d "$CUSTOM_PKG_DIR" ]]; then
      find "$CUSTOM_PKG_DIR" -maxdepth 1 -type f \( -name '*.apk' -o -name '*.ipk' \) -printf '%f\n' | sort || true
    fi
  } | sha256sum | cut -c1-12
)"

emit() {
  local key="$1"
  local value="$2"
  echo "${key}=${value}" >&2
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "${key}=${value}" >> "$GITHUB_OUTPUT"
  fi
}

emit "version" "$VERSION"
emit "target" "$TARGET"
emit "subtarget" "$SUBTARGET"
emit "profile" "$PROFILE"
emit "rootfs_partsize" "$ROOTFS_PARTSIZE"
emit "base_url" "$BASE_URL"
emit "ib_file" "$IB_FILE"
emit "ib_dir" "$IB_DIR"
emit "ib_url" "$IB_URL"
emit "packages_hash" "$PACKAGES_HASH"
