#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EXT_CONFIG="${REPO_ROOT}/config/external-releases.txt"
CACHE_EXT_DIR="${REPO_ROOT}/.cache/external"
WORK_EXT_DIR="${REPO_ROOT}/.work/external-packages"
SUMMARY_FILE="${REPO_ROOT}/.work/external-summary.txt"

: "${PKG_ARCH:?Missing PKG_ARCH}"
: "${PKG_EXT:?Missing PKG_EXT}"

mkdir -p "$CACHE_EXT_DIR" "$WORK_EXT_DIR"
rm -rf "$WORK_EXT_DIR"/* "$SUMMARY_FILE"
touch "$SUMMARY_FILE"

[[ -f "$EXT_CONFIG" ]] || exit 0

gh_api() {
  local url="$1"
  local args=( -fsSL --retry 3 --retry-delay 2 -H "Accept: application/vnd.github+json" )
  if [[ -n "${GH_TOKEN:-}" ]]; then
    args+=( -H "Authorization: Bearer ${GH_TOKEN}" )
  fi
  curl "${args[@]}" "$url"
}

while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
  line="$(printf '%s' "$raw_line" | tr -d '\r' | sed -E 's/#.*$//; s/^[[:space:]]+//; s/[[:space:]]+$//')"
  [[ -n "$line" ]] || continue

  repo="$(printf '%s' "$line" | awk '{print $1}')"
  ref="$(printf '%s' "$line" | awk '{print $2}')"
  ref="${ref:-latest}"

  if [[ "$ref" == "latest" ]]; then
    api_url="https://api.github.com/repos/${repo}/releases/latest"
  else
    api_url="https://api.github.com/repos/${repo}/releases/tags/${ref}"
  fi

  echo "Fetching release metadata: ${repo} (${ref})" >&2
  rel_json_file="${WORK_EXT_DIR}/.release.json"
  gh_api "$api_url" > "$rel_json_file"

  tag="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tag_name"])' "$rel_json_file")"
  repo_slug="${repo//\//__}"
  dest_dir="${CACHE_EXT_DIR}/${repo_slug}/${tag}/${PKG_ARCH}_${PKG_EXT}"
  mkdir -p "$dest_dir"

  mapfile -t matched_assets < <(
    python3 - "$rel_json_file" "$PKG_ARCH" "$PKG_EXT" <<'PY'
import json, sys

rel_path, arch, ext = sys.argv[1], sys.argv[2], sys.argv[3]
with open(rel_path, "r", encoding="utf-8") as f:
    data = json.load(f)

arch_suffix = f"_{arch}.{ext}"
selected = []
for asset in data.get("assets", []):
    name = asset["name"]
    url = asset["browser_download_url"]
    if not name.endswith(f".{ext}"):
        continue
    if name.endswith(arch_suffix):
        selected.append((name, url))
        continue
    if ext == "apk" and "_" not in name:
        selected.append((name, url))
    elif ext == "ipk" and name.endswith("_all.ipk"):
        selected.append((name, url))

for name, url in sorted(selected):
    print(f"{name}\t{url}")
PY
  )
  rm -f "$rel_json_file"

  if (( ${#matched_assets[@]} == 0 )); then
    echo "ERROR: No matching .${PKG_EXT} assets for arch '${PKG_ARCH}' in ${repo}@${tag}" >&2
    exit 1
  fi

  downloaded=0
  reused=0
  for entry in "${matched_assets[@]}"; do
    asset_name="${entry%%$'\t'*}"
    asset_url="${entry#*$'\t'}"
    target_file="${dest_dir}/${asset_name}"
    if [[ -s "$target_file" ]]; then
      reused=$(( reused + 1 ))
    else
      echo "Downloading ${repo}@${tag}: ${asset_name}" >&2
      curl -fL --retry 3 --retry-delay 2 "$asset_url" -o "${target_file}.tmp"
      mv "${target_file}.tmp" "$target_file"
      downloaded=$(( downloaded + 1 ))
    fi
    cp -f "$target_file" "${WORK_EXT_DIR}/${asset_name}"
  done

  echo "Prepared ${repo}@${tag}: ${#matched_assets[@]} package(s) (reused=${reused}, downloaded=${downloaded})" >&2
  echo "${repo}@${tag} (${#matched_assets[@]} 个 ${PKG_EXT} 包)" >> "$SUMMARY_FILE"
done < "$EXT_CONFIG"

echo "External packages staged in ${WORK_EXT_DIR}:" >&2
ls -lh "$WORK_EXT_DIR" >&2 || true
