#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET_ENV="${REPO_ROOT}/config/target.env"
PACKAGES_FILE="${REPO_ROOT}/config/packages.txt"
CUSTOM_PKG_DIR="${REPO_ROOT}/custom-packages"
EXT_CONFIG="${REPO_ROOT}/config/external-releases.txt"
APK_FEEDS_CONFIG="${REPO_ROOT}/config/external-apk-feeds.txt"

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
cfg_pkg_arch="$(read_env_value PKG_ARCH "$TARGET_ENV")"
cfg_rootfs_partsize="$(read_env_value ROOTFS_PARTSIZE "$TARGET_ENV")"

VERSION="${INPUT_VERSION:-${cfg_version:-latest}}"
TARGET="${INPUT_TARGET:-${cfg_target:-x86}}"
SUBTARGET="${INPUT_SUBTARGET:-${cfg_subtarget:-64}}"
PROFILE="${INPUT_PROFILE:-${cfg_profile:-generic}}"
PKG_ARCH="${INPUT_PKG_ARCH:-${cfg_pkg_arch:-}}"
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

# Detect package format (OpenWrt 25.xx+ uses apk, 24.xx and earlier use ipk).
MAJOR_VER="${VERSION%%.*}"
if [[ "$MAJOR_VER" =~ ^[0-9]+$ ]] && (( MAJOR_VER >= 25 )); then
  PKG_EXT="apk"
else
  PKG_EXT="ipk"
fi

# Infer OpenWrt package architecture when PKG_ARCH is not explicitly set.
if [[ -z "$PKG_ARCH" ]]; then
  case "${TARGET}/${SUBTARGET}" in
    x86/64) PKG_ARCH="x86_64" ;;
    x86/generic) PKG_ARCH="i386_pentium4" ;;
    armsr/armv8|rockchip/armv8) PKG_ARCH="aarch64_generic" ;;
    bcm27xx/bcm2711) PKG_ARCH="aarch64_cortex-a72" ;;
    bcm27xx/bcm2712) PKG_ARCH="aarch64_cortex-a76" ;;
    mediatek/filogic|mediatek/mt7622) PKG_ARCH="aarch64_cortex-a53" ;;
    *)
      echo "ERROR: Cannot infer PKG_ARCH for ${TARGET}/${SUBTARGET}. Please set PKG_ARCH in config/target.env." >&2
      exit 1
      ;;
  esac
fi

gh_api() {
  local url="$1"
  local args=( -fsSL --retry 3 --retry-delay 2 -H "Accept: application/vnd.github+json" )
  if [[ -n "${GH_TOKEN:-}" ]]; then
    args+=( -H "Authorization: Bearer ${GH_TOKEN}" )
  fi
  curl "${args[@]}" "$url"
}

EXTERNAL_RESOLVED=""
if [[ -f "$EXT_CONFIG" ]]; then
  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line="$(printf '%s' "$raw_line" | tr -d '\r' | sed -E 's/#.*$//; s/^[[:space:]]+//; s/[[:space:]]+$//')"
    [[ -n "$line" ]] || continue
    repo="$(printf '%s' "$line" | awk '{print $1}')"
    ref="$(printf '%s' "$line" | awk '{print $2}')"
    ref="${ref:-latest}"
    if [[ "$ref" == "latest" ]]; then
      api_url="https://api.github.com/repos/${repo}/releases?per_page=15"
      tag="$(gh_api "$api_url" | python3 -c '
import json, sys
arch, ext = sys.argv[1], sys.argv[2]
arch_suffix = f"_{arch}.{ext}"
for rel in json.load(sys.stdin):
    if rel.get("draft") or rel.get("prerelease"):
        continue
    for a in rel.get("assets", []):
        name = a.get("name", "")
        if not name.endswith(f".{ext}"):
            continue
        if name.endswith(arch_suffix) or (ext == "apk" and "_" not in name) or (ext == "ipk" and name.endswith("_all.ipk")):
            print(rel["tag_name"])
            sys.exit(0)
sys.exit(1)
' "$PKG_ARCH" "$PKG_EXT")"
    else
      api_url="https://api.github.com/repos/${repo}/releases/tags/${ref}"
      tag="$(gh_api "$api_url" | python3 -c 'import json,sys; print(json.load(sys.stdin)["tag_name"])')"
    fi
    EXTERNAL_RESOLVED+="${repo}@${tag}"$'\n'
  done < "$EXT_CONFIG"
fi

if [[ "$PKG_EXT" == "apk" && -f "$APK_FEEDS_CONFIG" ]]; then
  apk_feed_resolved="$(
    python3 - "$APK_FEEDS_CONFIG" "$PKG_ARCH" <<'PY'
import re, sys, urllib.parse, urllib.request

cfg_path, arch = sys.argv[1], sys.argv[2]
def ver_key(filename, pkg):
    ver = filename[len(pkg) + 1 : -4]
    parts = re.split(r"(\d+)", ver)
    return tuple((0, int(p)) if p.isdigit() else (1, p) for p in parts if p)

cache = {}
out = []
with open(cfg_path, "r", encoding="utf-8") as f:
    for raw in f:
        line = re.sub(r"#.*$", "", raw).strip()
        if not line:
            continue
        parts = line.split()
        if len(parts) < 2:
            continue
        base_url = parts[0].replace("{arch}", arch).rstrip("/")
        pkg = parts[1]
        if base_url not in cache:
            req = urllib.request.Request(base_url + "/", headers={"User-Agent": "OpenWrtForge"})
            with urllib.request.urlopen(req, timeout=30) as resp:
                html = resp.read().decode("utf-8", errors="replace")
            hrefs = re.findall(r'href="([^"]+)"', html)
            cache[base_url] = [urllib.parse.unquote(h) for h in hrefs]
        pat = re.compile(rf"^{re.escape(pkg)}-[0-9][^/]*\.apk$")
        matches = sorted({h for h in cache[base_url] if pat.match(h)}, key=lambda fn: ver_key(fn, pkg))
        if not matches:
            print(f"ERROR: Package '{pkg}' not found at {base_url}/", file=sys.stderr)
            sys.exit(1)
        out.append(f"{base_url}/{matches[-1]}")
for item in out:
    print(item)
PY
  )"
  EXTERNAL_RESOLVED+="${apk_feed_resolved}"$'\n'
fi

EXTERNAL_HASH="$(printf '%s' "$EXTERNAL_RESOLVED" | sort | sha256sum | cut -c1-12)"

PACKAGES_HASH="$(
  {
    if [[ -f "$PACKAGES_FILE" ]]; then
      tr -d '\r' < "$PACKAGES_FILE" | sed -E 's/#.*$//; s/^[[:space:]]+//; s/[[:space:]]+$//' | grep -v '^$' | sort || true
    fi
    if [[ -d "$CUSTOM_PKG_DIR" ]]; then
      find "$CUSTOM_PKG_DIR" -maxdepth 1 -type f \( -name '*.apk' -o -name '*.ipk' \) -printf '%f\n' | sort || true
    fi
    printf '%s' "$EXTERNAL_RESOLVED" | grep -v '^$' | sort || true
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
emit "pkg_arch" "$PKG_ARCH"
emit "pkg_ext" "$PKG_EXT"
emit "rootfs_partsize" "$ROOTFS_PARTSIZE"
emit "base_url" "$BASE_URL"
emit "ib_file" "$IB_FILE"
emit "ib_dir" "$IB_DIR"
emit "ib_url" "$IB_URL"
emit "packages_hash" "$PACKAGES_HASH"
emit "external_hash" "$EXTERNAL_HASH"
