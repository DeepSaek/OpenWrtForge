#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CACHE_IB_DIR="${REPO_ROOT}/.cache/ib"
CACHE_DL_DIR="${REPO_ROOT}/.cache/dl"
WORK_DIR="${REPO_ROOT}/.work"
DIST_DIR="${REPO_ROOT}/dist"
FILES_DIR="${REPO_ROOT}/files"
CUSTOM_PKG_DIR="${REPO_ROOT}/custom-packages"
PACKAGES_FILE="${REPO_ROOT}/config/packages.txt"
DISABLED_SERVICES_FILE="${REPO_ROOT}/config/disabled-services.txt"

: "${OPENWRT_VERSION:?Missing OPENWRT_VERSION}"
: "${TARGET:?Missing TARGET}"
: "${SUBTARGET:?Missing SUBTARGET}"
: "${PROFILE:?Missing PROFILE}"
: "${PKG_ARCH:?Missing PKG_ARCH}"
: "${PKG_EXT:?Missing PKG_EXT}"
: "${BASE_URL:?Missing BASE_URL}"
: "${IB_FILE:?Missing IB_FILE}"
: "${IB_DIR:?Missing IB_DIR}"
: "${IB_URL:?Missing IB_URL}"
ROOTFS_PARTSIZE="${ROOTFS_PARTSIZE:-}"

read_list_file() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  tr -d '\r' < "$file" \
    | sed -E 's/#.*$//; s/^[[:space:]]+//; s/[[:space:]]+$//' \
    | grep -v '^$' \
    | paste -sd' ' - || true
}

mkdir -p "$CACHE_IB_DIR" "$CACHE_DL_DIR" "$DIST_DIR"
rm -rf "$WORK_DIR" "$DIST_DIR"/*
mkdir -p "$WORK_DIR"

ARCHIVE_PATH="${CACHE_IB_DIR}/${IB_FILE}"
SUMS_PATH="${CACHE_IB_DIR}/sha256sums"

verify_archive() {
  [[ -f "$ARCHIVE_PATH" && -f "$SUMS_PATH" ]] || return 1
  local line
  line="$(awk -v f="$IB_FILE" '$2 == f || $2 == "*" f { print; exit }' "$SUMS_PATH")"
  [[ -n "$line" ]] || return 1
  (
    cd "$CACHE_IB_DIR"
    printf '%s\n' "$line" | sha256sum -c -
  )
}

echo "Fetching sha256sums from ${BASE_URL}/sha256sums"
curl -fsSL --retry 3 --retry-delay 2 "${BASE_URL}/sha256sums" -o "$SUMS_PATH"

IB_CACHE_STATUS="hit"
if ! verify_archive; then
  IB_CACHE_STATUS="miss"
  echo "Downloading ImageBuilder: ${IB_URL}"
  curl -fL --retry 3 --retry-delay 2 "$IB_URL" -o "${ARCHIVE_PATH}.tmp"
  mv "${ARCHIVE_PATH}.tmp" "$ARCHIVE_PATH"
  verify_archive
else
  echo "Using cached ImageBuilder: ${ARCHIVE_PATH}"
fi

echo "Extracting ${IB_FILE}..."
case "$IB_FILE" in
  *.tar.zst)
    tar --zstd -xf "$ARCHIVE_PATH" -C "$WORK_DIR"
    ;;
  *.tar.xz)
    tar -xJf "$ARCHIVE_PATH" -C "$WORK_DIR"
    ;;
  *)
    echo "ERROR: Unsupported archive format: ${IB_FILE}" >&2
    exit 1
    ;;
esac

IB_PATH="${WORK_DIR}/${IB_DIR}"
if [[ ! -d "$IB_PATH" ]]; then
  echo "ERROR: Extracted directory not found: ${IB_PATH}" >&2
  exit 1
fi

# Enable extra x86/64 image formats natively when supported by ImageBuilder.
if [[ "${TARGET}/${SUBTARGET}" == "x86/64" && -f "${IB_PATH}/.config" ]]; then
  set_kconfig_y() {
    local sym="$1"
    local cfg="${IB_PATH}/.config"
    if grep -qE "^(# )?${sym}(=.*| is not set)$" "$cfg"; then
      sed -i -E "s/^(# )?${sym}(=.*| is not set)$/${sym}=y/" "$cfg"
    else
      echo "${sym}=y" >> "$cfg"
    fi
  }
  for sym in CONFIG_ISO_IMAGES CONFIG_VDI_IMAGES CONFIG_VMDK_IMAGES CONFIG_VHDX_IMAGES CONFIG_QCOW2_IMAGES CONFIG_TARGET_ROOTFS_CPIOGZ; do
    set_kconfig_y "$sym"
  done
  echo "Enabled extra x86/64 image options in ImageBuilder .config."
fi

# Preserve any pre-populated files inside ImageBuilder's dl/, then symlink dl/ to cached dir.
if [[ -d "${IB_PATH}/dl" && ! -L "${IB_PATH}/dl" ]]; then
  cp -an "${IB_PATH}/dl/." "${CACHE_DL_DIR}/" || true
  rm -rf "${IB_PATH}/dl"
fi
ln -s "$CACHE_DL_DIR" "${IB_PATH}/dl"

# Fetch prebuilt packages from external GitHub Releases (cached under .cache/external).
EXT_SUMMARY=""
EXT_PKG_DIR="${WORK_DIR}/external-packages"
EXT_SUMMARY_FILE="${WORK_DIR}/external-summary.txt"
PKG_ARCH="$PKG_ARCH" PKG_EXT="$PKG_EXT" bash "${REPO_ROOT}/scripts/fetch-external-packages.sh"
if [[ -f "$EXT_SUMMARY_FILE" ]]; then
  EXT_SUMMARY="$(paste -sd';' "$EXT_SUMMARY_FILE" | sed 's/;/、/g' || true)"
fi

# Copy external release packages and custom local packages (.apk / .ipk) if provided.
CUSTOM_PKG_COUNT=0
for pkg_src_dir in "$EXT_PKG_DIR" "$CUSTOM_PKG_DIR"; do
  if [[ -d "$pkg_src_dir" ]]; then
    mapfile -t found_pkgs < <(find "$pkg_src_dir" -maxdepth 1 -type f \( -name '*.apk' -o -name '*.ipk' \) | sort)
    if (( ${#found_pkgs[@]} > 0 )); then
      mkdir -p "${IB_PATH}/packages"
      cp -f "${found_pkgs[@]}" "${IB_PATH}/packages/"
      CUSTOM_PKG_COUNT=$(( CUSTOM_PKG_COUNT + ${#found_pkgs[@]} ))
      echo "Copied ${#found_pkgs[@]} package(s) from ${pkg_src_dir} into packages/."
    fi
  fi
done

# Normalize .apk filenames in packages/ to exact "<name>-<version>.apk" required by apk index lookup.
# Also collect exact "<name>=<version>" pins for packages marked with "pin" in external-releases.txt.
PINNED_LIST_FILE="${WORK_DIR}/external-pinned.txt"
PIN_MAP_FILE="${WORK_DIR}/pinned-versions.txt"
: > "$PIN_MAP_FILE"
APK_BIN="${IB_PATH}/staging_dir/host/bin/apk"
if [[ -x "$APK_BIN" && -d "${IB_PATH}/packages" ]]; then
  while IFS= read -r -d '' apk_file; do
    base_name="$(basename "$apk_file")"
    meta="$(
      "$APK_BIN" adbdump "$apk_file" 2>/dev/null | python3 -c '
import sys
name = version = None
in_info = False
for line in sys.stdin:
    if line.startswith("info:"):
        in_info = True
        continue
    if in_info and line.strip() and not line.startswith(" "):
        in_info = False
    s = line.strip()
    if in_info or not line.startswith(" "):
        if s.startswith("name:") and name is None:
            name = s.split(":", 1)[1].strip().strip("\"\x27")
        elif s.startswith("version:") and version is None:
            version = s.split(":", 1)[1].strip().strip("\"\x27")
    if name and version:
        break
if name and version:
    print(f"{name}\t{version}")
' || true
    )"
    if [[ -n "$meta" ]]; then
      pkg_name="${meta%%$'\t'*}"
      pkg_ver="${meta#*$'\t'}"
      canonical_name="${pkg_name}-${pkg_ver}.apk"
      if [[ -f "$PINNED_LIST_FILE" ]] && grep -Fxq "$base_name" "$PINNED_LIST_FILE"; then
        echo "${pkg_name}=${pkg_ver}" >> "$PIN_MAP_FILE"
      fi
      target_path="$(dirname "$apk_file")/${canonical_name}"
      if [[ "$apk_file" != "$target_path" ]]; then
        mv -f "$apk_file" "$target_path"
        echo "Normalized APK filename: ${base_name} -> ${canonical_name}"
      fi
    fi
  done < <(find "${IB_PATH}/packages" -maxdepth 1 -type f -name '*.apk' -print0)
fi

# Stage custom rootfs overlay files (exclude .gitkeep).
STAGE_FILES="${WORK_DIR}/files-staging"
mkdir -p "$STAGE_FILES"
FILES_ARG=()
if [[ -d "$FILES_DIR" ]]; then
  rsync -a --exclude='.gitkeep' "${FILES_DIR}/" "${STAGE_FILES}/"
fi

# Read optional default root password from env (e.g. GitHub Secret) or config/target.env.
ROOT_PW_VALUE="${ROOT_PASSWORD:-}"
if [[ -z "$ROOT_PW_VALUE" && -f "${REPO_ROOT}/config/target.env" ]]; then
  ROOT_PW_VALUE="$(
    tr -d '\r' < "${REPO_ROOT}/config/target.env" \
      | grep -E '^[[:space:]]*ROOT_PASSWORD=' \
      | tail -n 1 \
      | sed -E 's/^[[:space:]]*ROOT_PASSWORD=[[:space:]]*//' \
      | sed -E 's/^"(.*)"$/\1/; s/^'\''(.*)'\''$/\1/' || true
  )"
  ROOT_PW_SOURCE="config/target.env"
else
  ROOT_PW_SOURCE="env/Secret"
fi

ROOT_PW_STATUS="空"
if [[ -n "$ROOT_PW_VALUE" ]]; then
  pw_hash="$(openssl passwd -5 "$ROOT_PW_VALUE")"
  mkdir -p "${STAGE_FILES}/etc/uci-defaults"
  cat > "${STAGE_FILES}/etc/uci-defaults/98-set-root-password" <<EOF
#!/bin/sh
HASH='${pw_hash}'
sed -i "s|^root:[^:]*:|root:\${HASH}:|" /etc/shadow
exit 0
EOF
  chmod 0755 "${STAGE_FILES}/etc/uci-defaults/98-set-root-password"
  if [[ "$ROOT_PW_SOURCE" == "config/target.env" ]]; then
    ROOT_PW_STATUS="${ROOT_PW_VALUE}"
  else
    ROOT_PW_STATUS="已通过 Secret 注入"
  fi
fi

if [[ -d "${STAGE_FILES}/etc/uci-defaults" ]]; then
  find "${STAGE_FILES}/etc/uci-defaults" -type f -exec chmod 0755 {} +
fi

if [[ -n "$(find "$STAGE_FILES" -mindepth 1 | head -n 1)" ]]; then
  FILES_ARG=( "FILES=${STAGE_FILES}" )
  echo "Staging custom files from files/."
fi

PACKAGES="$(read_list_file "$PACKAGES_FILE")"
DISABLED_SERVICES="$(read_list_file "$DISABLED_SERVICES_FILE")"

# Fix OpenWrt 25.12 ImageBuilder FormatPackages bug where pkg_ver leaks across loop iterations
# when any package uses "pkg=version" pinning before subsequent packages.
if [[ -f "${IB_PATH}/Makefile" ]]; then
  python3 - "${IB_PATH}/Makefile" <<'PY'
import sys
path = sys.argv[1]
old = "$(if $(findstring =,$(pkg)),$(eval pkg_ver:==$(lastword $(subst =, ,$(pkg)))))"
new = "$(eval pkg_ver:=)" + old
with open(path, "r", encoding="utf-8") as f:
    text = f.read()
if old in text and new not in text:
    with open(path, "w", encoding="utf-8") as f:
        f.write(text.replace(old, new, 1))
    print("Patched ImageBuilder FormatPackages loop (reset pkg_ver per package).")
PY
fi

# Apply exact "pkg=version" pins for packages marked with "pin" in external-releases.txt.
if [[ -n "$PACKAGES" && -s "$PIN_MAP_FILE" ]]; then
  declare -A PIN_MAP=()
  while IFS='=' read -r p_name p_ver; do
    [[ -n "$p_name" && -n "$p_ver" ]] && PIN_MAP["$p_name"]="$p_ver"
  done < "$PIN_MAP_FILE"
  PINNED_PACKAGES=""
  for tok in $PACKAGES; do
    if [[ -n "${PIN_MAP[$tok]:-}" ]]; then
      echo "Pinning package from external source: ${tok}=${PIN_MAP[$tok]}"
      PINNED_PACKAGES+="${tok}=${PIN_MAP[$tok]} "
    else
      PINNED_PACKAGES+="${tok} "
    fi
  done
  PACKAGES="${PINNED_PACKAGES% }"
fi

MAKE_ARGS=( "image" "PROFILE=${PROFILE}" )
if [[ -n "$PACKAGES" ]]; then
  MAKE_ARGS+=( "PACKAGES=${PACKAGES}" )
fi
if [[ -n "$DISABLED_SERVICES" ]]; then
  MAKE_ARGS+=( "DISABLED_SERVICES=${DISABLED_SERVICES}" )
fi
if [[ -n "$ROOTFS_PARTSIZE" ]]; then
  MAKE_ARGS+=( "ROOTFS_PARTSIZE=${ROOTFS_PARTSIZE}" )
fi
if (( ${#FILES_ARG[@]} > 0 )); then
  MAKE_ARGS+=( "${FILES_ARG[@]}" )
fi

echo "Building OpenWrt ${OPENWRT_VERSION} (${TARGET}/${SUBTARGET}, profile=${PROFILE})"
echo "Make args: ${MAKE_ARGS[*]}"

BUILD_START="$(date +%s)"
make -C "$IB_PATH" "${MAKE_ARGS[@]}"
BUILD_END="$(date +%s)"
BUILD_SECONDS="$(( BUILD_END - BUILD_START ))"

OUTPUT_DIR="${IB_PATH}/bin/targets/${TARGET}/${SUBTARGET}"
if [[ ! -d "$OUTPUT_DIR" ]]; then
  echo "ERROR: Build output directory not found: ${OUTPUT_DIR}" >&2
  exit 1
fi

rsync -a --exclude='packages/' "${OUTPUT_DIR}/" "${DIST_DIR}/"

# Ensure all x86/64 virtual disk formats and rootfs.cpio.gz exist (fallback when ImageBuilder omits them).
if [[ "${TARGET}/${SUBTARGET}" == "x86/64" ]]; then
  ensure_vm_formats() {
    local base_prefix="$1"
    local compress="$2" # "gz" or "none"
    local img_gz="${DIST_DIR}/${base_prefix}.img.gz"
    [[ -f "$img_gz" ]] || return 0

    local raw_tmp="${WORK_DIR}/${base_prefix}.img"
    local need_raw=0
    local fmt out_file
    for fmt in qcow2 vdi vhdx vmdk; do
      if [[ "$compress" == "gz" ]]; then
        out_file="${DIST_DIR}/${base_prefix}.${fmt}.gz"
      else
        out_file="${DIST_DIR}/${base_prefix}.${fmt}"
      fi
      [[ -f "$out_file" ]] || need_raw=1
    done
    (( need_raw == 1 )) || return 0

    echo "Decompressing ${base_prefix}.img.gz for virtual disk conversion..."
    gzip -dc "$img_gz" > "$raw_tmp"

    for fmt in qcow2 vdi vhdx vmdk; do
      if [[ "$compress" == "gz" ]]; then
        out_file="${DIST_DIR}/${base_prefix}.${fmt}.gz"
        raw_out="${WORK_DIR}/${base_prefix}.${fmt}"
      else
        out_file="${DIST_DIR}/${base_prefix}.${fmt}"
        raw_out="$out_file"
      fi
      # If ImageBuilder produced the opposite compression state, normalize it.
      if [[ "$compress" == "gz" && ! -f "$out_file" && -f "${DIST_DIR}/${base_prefix}.${fmt}" ]]; then
        gzip -f "${DIST_DIR}/${base_prefix}.${fmt}"
        continue
      fi
      if [[ -f "$out_file" ]]; then
        continue
      fi
      echo "Converting ${base_prefix}.img -> ${fmt}"
      case "$fmt" in
        vhdx)
          qemu-img convert -f raw -O vhdx -o subformat=dynamic "$raw_tmp" "$raw_out"
          ;;
        *)
          qemu-img convert -f raw -O "$fmt" "$raw_tmp" "$raw_out"
          ;;
      esac
      if [[ "$compress" == "gz" ]]; then
        gzip -f -c "$raw_out" > "$out_file"
        rm -f "$raw_out"
      fi
    done
    rm -f "$raw_tmp"
  }

  BASE_IMG_PREFIX="openwrt-${OPENWRT_VERSION}-${TARGET}-${SUBTARGET}-${PROFILE}"
  ensure_vm_formats "${BASE_IMG_PREFIX}-ext4-combined" "gz"
  ensure_vm_formats "${BASE_IMG_PREFIX}-ext4-combined-efi" "gz"
  ensure_vm_formats "${BASE_IMG_PREFIX}-squashfs-combined" "none"
  ensure_vm_formats "${BASE_IMG_PREFIX}-squashfs-combined-efi" "none"

  CPIO_OUT="${DIST_DIR}/openwrt-${OPENWRT_VERSION}-${TARGET}-${SUBTARGET}-rootfs.cpio.gz"
  TAR_SRC="${DIST_DIR}/${BASE_IMG_PREFIX}-rootfs.tar.gz"
  if [[ ! -f "$CPIO_OUT" && -f "$TAR_SRC" ]]; then
    echo "Generating $(basename "$CPIO_OUT") from $(basename "$TAR_SRC")..."
    cpio_stage="${WORK_DIR}/cpio-staging"
    rm -rf "$cpio_stage"
    mkdir -p "$cpio_stage"
    tar -xzf "$TAR_SRC" -C "$cpio_stage"
    ( cd "$cpio_stage" && find . -print0 | cpio --null -o -H newc --quiet | gzip -n > "$CPIO_OUT" )
    rm -rf "$cpio_stage"
  fi

  # Refresh sha256sums across all final artifacts in dist/.
  (
    cd "$DIST_DIR"
    find . -maxdepth 1 -type f ! -name 'sha256sums' -printf '%P\n' | sort | xargs sha256sum > sha256sums
  )
fi

echo "Cache usage:"
du -sh "$CACHE_IB_DIR" "$CACHE_DL_DIR" || true
echo "Sample cached dl files:"
find "$CACHE_DL_DIR" -maxdepth 3 -type f | head -n 20 || true

echo "Built artifacts:"
ls -lh "$DIST_DIR"

LAN_IP="10.10.10.100"
UCI_DEFAULTS_FILE="${FILES_DIR}/etc/uci-defaults/99-custom-defaults"
if [[ -f "$UCI_DEFAULTS_FILE" ]]; then
  parsed_ip="$(grep -oE "network\.lan\.ipaddr='[^']+'" "$UCI_DEFAULTS_FILE" | sed -E "s/.*'([^']+)'/\1/" | tail -n 1 || true)"
  if [[ -n "$parsed_ip" ]]; then
    LAN_IP="$parsed_ip"
  fi
fi
BUILD_TIME_CN="$(TZ=Asia/Shanghai date +"%Y年%m月%d日%H时%M分")"

NOTES_FILE="${WORK_DIR}/release-notes.md"
cat > "$NOTES_FILE" <<EOF
💻 架构: ${PKG_ARCH}

📂 源码: https://github.com/openwrt/openwrt

🔗 标签: v${OPENWRT_VERSION}

⏱️ 编译时间: ${BUILD_TIME_CN}

🌐 管理地址: ${LAN_IP}

👤 用户名: root

🔒 密码: ${ROOT_PW_STATUS}
EOF

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "## OpenWrt ${OPENWRT_VERSION} 构建完成"
    echo ""
    echo "| 项目 | 值 |"
    echo "| --- | --- |"
    echo "| 版本 | \`${OPENWRT_VERSION}\` |"
    echo "| 目标 | \`${TARGET}/${SUBTARGET}\` |"
    echo "| Profile | \`${PROFILE}\` |"
    echo "| 根分区大小 | \`${ROOTFS_PARTSIZE:-官方默认}\` |"
    echo "| ImageBuilder 缓存 | \`${IB_CACHE_STATUS}\` |"
    echo "| 打包耗时 | \`${BUILD_SECONDS}s\` |"
    echo "| 追加/移除包 | \`${PACKAGES:-无（官方默认）}\` |"
    echo "| 禁用服务 | \`${DISABLED_SERVICES:-无}\` |"
    echo "| 默认 root 密码 | \`${ROOT_PW_STATUS}\` |"
    echo "| 外部 Release 包 | \`${EXT_SUMMARY:-无}\` |"
    echo "| 本地/外部包总数 | \`${CUSTOM_PKG_COUNT}\` |"
    echo ""
    echo "### 产物文件"
    echo ""
    echo "| 文件名 | 大小 |"
    echo "| --- | --- |"
    while IFS= read -r f; do
      fname="$(basename "$f")"
      fsize="$(du -h "$f" | cut -f1)"
      echo "| \`${fname}\` | \`${fsize}\` |"
    done < <(find "$DIST_DIR" -maxdepth 1 -type f | sort)
  } >> "$GITHUB_STEP_SUMMARY"
fi
