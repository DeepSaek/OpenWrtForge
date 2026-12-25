#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EXT_CONFIG="${REPO_ROOT}/config/external-releases.txt"
APK_FEEDS_CONFIG="${REPO_ROOT}/config/external-apk-feeds.txt"
CACHE_EXT_DIR="${REPO_ROOT}/.cache/external"
WORK_EXT_DIR="${REPO_ROOT}/.work/external-packages"
SUMMARY_FILE="${REPO_ROOT}/.work/external-summary.txt"
PINNED_FILE="${REPO_ROOT}/.work/external-pinned.txt"

: "${PKG_ARCH:?Missing PKG_ARCH}"
: "${PKG_EXT:?Missing PKG_EXT}"

mkdir -p "$CACHE_EXT_DIR" "$WORK_EXT_DIR"
rm -rf "$WORK_EXT_DIR"/* "$SUMMARY_FILE" "$PINNED_FILE"
touch "$SUMMARY_FILE" "$PINNED_FILE"

[[ -f "$EXT_CONFIG" ]] || true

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
  mode="$(printf '%s' "$line" | awk '{print $3}')"
  ref="${ref:-latest}"

  echo "Fetching release metadata: ${repo} (${ref})" >&2
  rel_json_file="${WORK_EXT_DIR}/.release.json"
  if [[ "$ref" == "latest" ]]; then
    gh_api "https://api.github.com/repos/${repo}/releases?per_page=15" > "${rel_json_file}.list"
    python3 - "${rel_json_file}.list" "$rel_json_file" "$PKG_ARCH" "$PKG_EXT" <<'PY'
import json, sys
list_path, out_path, arch, ext = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
arch_suffix = f"_{arch}.{ext}"
with open(list_path, "r", encoding="utf-8") as f:
    releases = json.load(f)
for rel in releases:
    if rel.get("draft") or rel.get("prerelease"):
        continue
    for asset in rel.get("assets", []):
        name = asset.get("name", "")
        if not name.endswith(f".{ext}"):
            continue
        if name.endswith(arch_suffix) or (ext == "apk" and "_" not in name) or (ext == "ipk" and name.endswith("_all.ipk")):
            with open(out_path, "w", encoding="utf-8") as out:
                json.dump(rel, out)
            sys.exit(0)
print(f"ERROR: No release with matching .{ext} assets for arch '{arch}' found.", file=sys.stderr)
sys.exit(1)
PY
    rm -f "${rel_json_file}.list"
  else
    gh_api "https://api.github.com/repos/${repo}/releases/tags/${ref}" > "$rel_json_file"
  fi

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
    if [[ "$mode" == "pin" ]]; then
      echo "$asset_name" >> "$PINNED_FILE"
    fi
  done

  echo "Prepared ${repo}@${tag}: ${#matched_assets[@]} package(s) (reused=${reused}, downloaded=${downloaded})" >&2
  echo "${repo}@${tag} (${#matched_assets[@]} 个 ${PKG_EXT} 包)" >> "$SUMMARY_FILE"
done < "$EXT_CONFIG"

if [[ "$PKG_EXT" == "apk" && -f "$APK_FEEDS_CONFIG" ]]; then
  feed_list="$(
    python3 - "$APK_FEEDS_CONFIG" "$PKG_ARCH" <<'PY'
import re, sys, urllib.parse, urllib.request

cfg_path, arch = sys.argv[1], sys.argv[2]
def ver_key(filename, pkg):
    ver = filename[len(pkg) + 1 : -4]
    parts = re.split(r"(\d+)", ver)
    return tuple((0, int(p)) if p.isdigit() else (1, p) for p in parts if p)

cache = {}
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
        fname = matches[-1]
        dl_url = f"{base_url}/{urllib.parse.quote(fname, safe='-_.~')}"
        print(f"{fname}\t{dl_url}")
PY
  )"
  feed_dest="${CACHE_EXT_DIR}/apk-feeds/${PKG_ARCH}"
  mkdir -p "$feed_dest"
  feed_total=0
  feed_reused=0
  feed_downloaded=0
  while IFS=$'\t' read -r asset_name asset_url; do
    [[ -n "$asset_name" ]] || continue
    target_file="${feed_dest}/${asset_name}"
    if [[ -s "$target_file" ]]; then
      feed_reused=$(( feed_reused + 1 ))
    else
      echo "Downloading apk feed package: ${asset_name}" >&2
      curl -fL --retry 3 --retry-delay 2 "$asset_url" -o "${target_file}.tmp"
      mv "${target_file}.tmp" "$target_file"
      feed_downloaded=$(( feed_downloaded + 1 ))
    fi
    cp -f "$target_file" "${WORK_EXT_DIR}/${asset_name}"
    feed_total=$(( feed_total + 1 ))
  done <<< "$feed_list"
  if (( feed_total > 0 )); then
    echo "Prepared apk-feeds: ${feed_total} package(s) (reused=${feed_reused}, downloaded=${feed_downloaded})" >&2
    echo "istore.istoreos.com/repo-apk (${feed_total} 个 apk 包)" >> "$SUMMARY_FILE"
  fi
fi

echo "External packages staged in ${WORK_EXT_DIR}:" >&2
ls -lh "$WORK_EXT_DIR" >&2 || true
