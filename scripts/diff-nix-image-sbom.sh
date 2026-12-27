#!/usr/bin/env bash
# Diff GHCR-attested CycloneDX SBOMs for ghcr.io/zunin/* image updates.
#
# Reads a unified diff (from stdin, --diff-file, or a GitHub PR via --pr),
# compares the attested runtime dependency closures and OCI config metadata of
# each changed image digest, and renders a collapsible Markdown block wrapped in
# HTML markers suitable for patching into a Renovate PR body.
set -euo pipefail

MARKER_START='<!-- nix-image-changelog:start -->'
MARKER_END='<!-- nix-image-changelog:end -->'
SBOM_PREDICATE='https://cyclonedx.org/bom'
MANIFEST_ACCEPT='application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
INDEX_ACCEPT='application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'

TMPDIR_WORK="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_WORK"' EXIT

declare -A TOKENS=()

usage() {
  cat <<'EOF'
Usage: diff-nix-image-sbom.sh [--diff-file PATH | --pr OWNER/REPO#NUM] [--patch-pr] [--dry-run]

  --diff-file PATH      Read unified diff from PATH (default: stdin)
  --pr OWNER/REPO#NUM   Fetch diff (and body with --patch-pr/--dry-run) from GitHub API
  --patch-pr            Patch the PR body in place (requires --pr and GITHUB_TOKEN)
  --dry-run             With --pr, print the resulting PR body without patching GitHub
EOF
}

parse_diff() {
  awk '
    function record(img, old_ref, new_ref,    o, n, key) {
      split(old_ref, o, "\t")
      split(new_ref, n, "\t")
      if (o[2] == n[2]) return
      key = img "\t" o[1] "\t" o[2] "\t" n[1] "\t" n[2]
      if (!seen[key]++) print key
    }
    /^diff --git / || /^@@ / {
      current_image = ""
      delete pending_single
      delete pending_split
      next
    }
    /^---/ || /^\+\+\+/ { next }
    {
      prefix = substr($0, 1, 1)
      content = (prefix == " " || prefix == "-" || prefix == "+") ? substr($0, 2) : $0

      if (prefix == " " || prefix == "+") {
        if (match(content, /^[[:space:]]*image:[[:space:]]*["'\'']?(ghcr\.io\/zunin\/[a-z0-9-]+)["'\'']?[[:space:]]*$/)) {
          img = content
          sub(/^[[:space:]]*image:[[:space:]]*["'\'']?/, "", img)
          sub(/["'\'']?[[:space:]]*$/, "", img)
          current_image = img
          next
        }
        if (match(content, /^[[:space:]]*#.*renovate:.*[[:space:]]depName=(ghcr\.io\/zunin\/[a-z0-9-]+)([[:space:]]|$)/)) {
          img = content
          sub(/.*depName=/, "", img)
          sub(/[[:space:]].*$/, "", img)
          current_image = img
          next
        }
      }

      if (prefix == "-" || prefix == "+") {
        if (match(content, /^[[:space:]]*image:[[:space:]]*["'\'']?ghcr\.io\/zunin\/[a-z0-9-]+:[^@[:space:]"'\'']+@(sha256:[0-9a-f]{64})["'\'']?[[:space:]]*$/)) {
          val = content
          sub(/^[[:space:]]*image:[[:space:]]*["'\'']?/, "", val)
          sub(/["'\'']?[[:space:]]*$/, "", val)
          cpos = index(val, ":")
          img = substr(val, 1, cpos - 1)
          rest = substr(val, cpos + 1)
          apos = index(rest, "@")
          tag = substr(rest, 1, apos - 1)
          dig = substr(rest, apos + 1)
          if (prefix == "-") {
            pending_single[img] = tag "\t" dig
          } else if (img in pending_single) {
            record(img, pending_single[img], tag "\t" dig)
            delete pending_single[img]
          }
          next
        }
        if (match(content, /^[[:space:]]*tag:[[:space:]]*["'\'']?[^@[:space:]"'\'']+@(sha256:[0-9a-f]{64})["'\'']?[[:space:]]*$/)) {
          if (current_image != "") {
            val = content
            sub(/^[[:space:]]*tag:[[:space:]]*["'\'']?/, "", val)
            sub(/["'\'']?[[:space:]]*$/, "", val)
            apos = index(val, "@")
            tag = substr(val, 1, apos - 1)
            dig = substr(val, apos + 1)
            if (prefix == "-") {
              pending_split[current_image] = tag "\t" dig
            } else if (current_image in pending_split) {
              record(current_image, pending_split[current_image], tag "\t" dig)
              delete pending_split[current_image]
            }
          }
          next
        }
      }
    }
  ' "$1"
}

get_token() {
  local repo="$1"
  if [[ -z "${TOKENS[$repo]:-}" ]]; then
    TOKENS[$repo]="$(curl -fsSL --max-time 30 "https://ghcr.io/token?scope=repository:${repo}:pull" | jq -er '.token')"
  fi
  printf '%s' "${TOKENS[$repo]}"
}

fetch_config() {
  local repo="$1" digest="$2" out="$3" token config_digest
  token="$(get_token "$repo")"
  config_digest="$(curl -fsSL --max-time 30 \
    -H "Authorization: Bearer $token" \
    -H "Accept: $MANIFEST_ACCEPT" \
    "https://ghcr.io/v2/${repo}/manifests/${digest}" | jq -er '.config.digest')"
  curl -fsSL --max-time 30 \
    -H "Authorization: Bearer $token" \
    "https://ghcr.io/v2/${repo}/blobs/${config_digest}" > "$out"
}

# Writes normalized {name: [sorted unique versions]} JSON to $out.
# Returns 1 when no SBOM attestation is present (404 / missing predicate).
fetch_sbom() {
  local repo="$1" digest="$2" out="$3"
  local token hex index_file code att_digest layer_digest bundle_file
  token="$(get_token "$repo")"
  hex="${digest#sha256:}"
  index_file="$TMPDIR_WORK/index-${hex}.json"

  code="$(curl -sSL --max-time 30 -o "$index_file" -w '%{http_code}' \
    -H "Authorization: Bearer $token" \
    -H "Accept: $INDEX_ACCEPT" \
    "https://ghcr.io/v2/${repo}/manifests/sha256-${hex}")"
  if [[ "$code" == "404" ]]; then
    return 1
  fi
  if [[ ! "$code" =~ ^2 ]]; then
    echo "GHCR returned HTTP $code for ${repo}:sha256-${hex}" >&2
    return 1
  fi

  att_digest="$(jq -r --arg pred "$SBOM_PREDICATE" '
    (.manifests // [])
    | map(select((.annotations // {})["dev.sigstore.bundle.predicateType"] == $pred))
    | .[0].digest // empty
  ' "$index_file")"
  [[ -n "$att_digest" ]] || return 1

  layer_digest="$(curl -fsSL --max-time 30 \
    -H "Authorization: Bearer $token" \
    -H "Accept: application/vnd.oci.image.manifest.v1+json" \
    "https://ghcr.io/v2/${repo}/manifests/${att_digest}" \
    | jq -r '.layers[0].digest // empty')"
  [[ -n "$layer_digest" ]] || return 1

  bundle_file="$TMPDIR_WORK/bundle-${hex}.json"
  curl -fsSL --max-time 30 \
    -H "Authorization: Bearer $token" \
    "https://ghcr.io/v2/${repo}/blobs/${layer_digest}" > "$bundle_file"

  jq -er '.dsseEnvelope.payload // .payload // empty' "$bundle_file" \
    | base64 -d \
    | jq '
        ((.predicate.components // [])
         | reduce .[] as $c ({};
             if ($c.name // "") != "" then
               .[$c.name] += [($c.version // "")]
             else . end)
         | with_entries(.value |= (unique | sort)))
      ' > "$out"
}

extract_env_map() {
  local cfg="$1" out="$2"
  jq '
    ((.config.Env // [])
     | map(select(startswith("PATH=") or startswith("SSL_CERT_FILE=")))
     | map(scan("/nix/store/[a-z0-9]{32}-([^/\\s:]+)")[0])
     | reduce .[] as $full ({};
         ($full | capture("^(?<pkg>.+?)-(?<ver>[0-9].*)$")? // {pkg: $full, ver: ""}) as $p
         | .[$p.pkg] += [$p.ver])
     | with_entries(.value |= (unique | sort)))
  ' "$cfg" > "$out"
}

# Outputs JSON: {changed_n, added_n, removed_n, total, rows: ["| ... |", ...]}
diff_maps() {
  local old_file="$1" new_file="$2"
  jq -n --slurpfile old "$old_file" --slurpfile new "$new_file" '
    def esc: gsub("\\|"; "\\|") | gsub("`"; "\\`");
    ($old[0]) as $o | ($new[0]) as $n
    | (($o | keys) | map(. as $k | select(($n | has($k)) and $o[$k] != $n[$k])) | sort) as $chg
    | (($n | keys) - ($o | keys) | sort) as $add
    | (($o | keys) - ($n | keys) | sort) as $rem
    | {
        changed_n: ($chg | length),
        added_n: ($add | length),
        removed_n: ($rem | length),
        total: (($chg | length) + ($add | length) + ($rem | length)),
        rows: (
          ($chg | map("| Updated | `\(esc)` | `\($o[.] | join(", ") | esc)` → `\($n[.] | join(", ") | esc)` |"))
          + ($add | map("| Added | `\(esc)` | `\($n[.] | join(", ") | esc)` |"))
          + ($rem | map("| Removed | `\(esc)` | `\($o[.] | join(", ") | esc)` |"))
        )
      }
  '
}

render_update() {
  local image="$1" old_tag="$2" old_digest="$3" new_tag="$4" new_digest="$5"
  local repo old_cfg new_cfg old_sbom new_sbom old_env new_env
  local old_rev new_rev old_ver new_ver label summary body=""
  local has_sbom=false sbom_diff env_diff env_total c_n a_n r_n

  repo="${image#ghcr.io/}"
  old_cfg="$TMPDIR_WORK/old-cfg.json"
  new_cfg="$TMPDIR_WORK/new-cfg.json"
  old_sbom="$TMPDIR_WORK/old-sbom.json"
  new_sbom="$TMPDIR_WORK/new-sbom.json"
  old_env="$TMPDIR_WORK/old-env.json"
  new_env="$TMPDIR_WORK/new-env.json"

  fetch_config "$repo" "$old_digest" "$old_cfg"
  fetch_config "$repo" "$new_digest" "$new_cfg"

  old_rev="$(jq -r '.config.Labels["dev.zunin.nixpkgs-revision"] // ""' "$old_cfg")"
  new_rev="$(jq -r '.config.Labels["dev.zunin.nixpkgs-revision"] // ""' "$new_cfg")"
  old_ver="$(jq -r --arg d "$old_tag" '.config.Labels["org.opencontainers.image.version"] // $d' "$old_cfg")"
  new_ver="$(jq -r --arg d "$new_tag" '.config.Labels["org.opencontainers.image.version"] // $d' "$new_cfg")"

  if fetch_sbom "$repo" "$old_digest" "$old_sbom" && fetch_sbom "$repo" "$new_digest" "$new_sbom"; then
    has_sbom=true
  fi

  extract_env_map "$old_cfg" "$old_env"
  extract_env_map "$new_cfg" "$new_env"
  env_diff="$(diff_maps "$old_env" "$new_env")"
  env_total="$(jq -r '.total' <<< "$env_diff")"

  if [[ "$old_ver" == "$new_ver" ]]; then
    label="<code>${image}:${new_ver}</code>"
  else
    label="<code>${image}</code> <code>${old_ver}</code> → <code>${new_ver}</code>"
  fi

  if [[ -n "$old_rev" && -n "$new_rev" && "$old_rev" != "$new_rev" ]]; then
    body="nixpkgs: [\`${old_rev:0:7}\` → \`${new_rev:0:7}\`](https://github.com/NixOS/nixpkgs/compare/${old_rev}...${new_rev})"
  elif [[ -n "$old_rev" && -n "$new_rev" ]]; then
    body="nixpkgs: \`${new_rev:0:7}\` (unchanged)"
  fi

  if [[ "$has_sbom" == true ]]; then
    sbom_diff="$(diff_maps "$old_sbom" "$new_sbom")"
    c_n="$(jq -r '.changed_n' <<< "$sbom_diff")"
    a_n="$(jq -r '.added_n' <<< "$sbom_diff")"
    r_n="$(jq -r '.removed_n' <<< "$sbom_diff")"
    local parts=()
    (( c_n > 0 )) && parts+=("${c_n} updated")
    (( a_n > 0 )) && parts+=("${a_n} added")
    (( r_n > 0 )) && parts+=("${r_n} removed")

    if (( ${#parts[@]} > 0 )); then
      local joined
      joined="$(printf '%s, ' "${parts[@]}")"
      joined="${joined%, }"
      summary="${label} — runtime dependency changes (${joined})"
      body+=$'\n\n| Change | Package | Version |\n| --- | --- | --- |\n'
      body+="$(jq -r '.rows[]' <<< "$sbom_diff")"
    elif (( env_total > 0 )); then
      summary="${label} — base tool changes (${env_total} changed); app SBOM unchanged"
    else
      summary="${label} — no SBOM dependency changes detected"
      body+=$'\n\nApp runtime SBOM components and base tool store paths are identical (rebuild/packaging change only).'
    fi
  else
    summary="${label} — SBOM attestation unavailable"
    body+=$'\n\nCould not find CycloneDX SBOM attestations for both digests in GHCR.'
  fi

  if (( env_total > 0 )); then
    body+=$'\n\n**Base image tools** (from image `Env`):\n\n| Change | Package | Version |\n| --- | --- | --- |\n'
    body+="$(jq -r '.rows[]' <<< "$env_diff")"
  fi

  printf '<details>\n<summary>%s</summary>\n\n%s\n\n</details>' "$summary" "$body"
}

render_block() {
  local updates_file="$1" out="$2" first=true
  local image old_tag old_digest new_tag new_digest
  {
    printf '%s\n\n' "$MARKER_START"
    while IFS=$'\t' read -r image old_tag old_digest new_tag new_digest; do
      [[ -n "$image" ]] || continue
      if [[ "$first" == true ]]; then
        first=false
      else
        printf '\n\n'
      fi
      render_update "$image" "$old_tag" "$old_digest" "$new_tag" "$new_digest"
    done < "$updates_file"
    printf '\n\n%s' "$MARKER_END"
  } > "$out"
}

apply_block_to_body() {
  local current_file="$1" block_file="$2" out="$3"
  jq -njr \
    --rawfile current "$current_file" \
    --rawfile block "$block_file" \
    --arg ms "$MARKER_START" \
    --arg me "$MARKER_END" '
    ($current | gsub("\r"; "")) as $norm
    | ($block | gsub("\\n+$"; "")) as $blk
    | if $blk == "" then
        if ($norm | contains($ms)) and ($norm | contains($me)) then
          $norm
          | sub("(\\n+)?<!-- nix-image-changelog:start -->.*?<!-- nix-image-changelog:end -->(\\n+)?"; "\n\n"; "m")
          | sub("^\\n+"; "")
          | sub("\\n+$"; "")
        else
          $norm
        end
      elif ($norm | contains($ms)) and ($norm | contains($me)) then
        $norm
        | sub("(\\n+)?<!-- nix-image-changelog:start -->.*?<!-- nix-image-changelog:end -->(\\n+)?"; "\n\n" + $blk + "\n\n"; "m")
        | sub("^\\n+"; "")
        | sub("\\n+$"; "")
      elif ($norm | test("\\n---\\n+### Configuration\\b")) then
        ($norm | match("\\n---\\n+### Configuration\\b")) as $m
        | ($norm[0:$m.offset] | sub("\\n+$"; "")) + "\n\n" + $blk + "\n" + $norm[$m.offset:]
      elif ($norm | gsub("[[:space:]]"; "") | length) > 0 then
        ($norm | sub("\\s+$"; "")) + "\n\n" + $blk
      else
        $blk
      end
  ' > "$out"
}

gh_curl() {
  local accept="$1" url="$2" method="${3:-GET}" data_file="${4:-}"
  local token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
  local args=(-fsSL --max-time 30 -X "$method" -H "Accept: $accept" -H "X-GitHub-Api-Version: 2022-11-28" -H "User-Agent: fleet-image-changelog")
  [[ -n "$token" ]] && args+=(-H "Authorization: Bearer $token")
  if [[ -n "$data_file" ]]; then
    args+=(-H "Content-Type: application/json" --data-binary "@$data_file")
  fi
  curl "${args[@]}" "$url"
}

main() {
  local diff_file="" pr_ref="" patch_pr=false dry_run=false
  while (( $# > 0 )); do
    case "$1" in
      --diff-file)
        [[ $# -ge 2 ]] || { echo "--diff-file requires a path" >&2; exit 2; }
        diff_file="$2"; shift 2 ;;
      --pr)
        [[ $# -ge 2 ]] || { echo "--pr requires OWNER/REPO#NUM" >&2; exit 2; }
        pr_ref="$2"; shift 2 ;;
      --patch-pr)
        patch_pr=true; shift ;;
      --dry-run)
        dry_run=true; shift ;;
      -h|--help)
        usage; exit 0 ;;
      *)
        echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
  done

  if [[ -n "$diff_file" && -n "$pr_ref" ]]; then
    echo "Specify only one of --diff-file or --pr" >&2; exit 2
  fi
  if [[ "$patch_pr" == true && -z "$pr_ref" ]]; then
    echo "--patch-pr requires --pr" >&2; exit 2
  fi

  local work_diff="$TMPDIR_WORK/diff.txt"
  local updates_file="$TMPDIR_WORK/updates.tsv"
  local block_file="$TMPDIR_WORK/block.md"
  : > "$block_file"

  if [[ -n "$pr_ref" ]]; then
    if [[ ! "$pr_ref" =~ ^([^/#]+/[^/#]+)#([0-9]+)$ ]]; then
      echo "Expected <owner>/<repo>#<number>, got: $pr_ref" >&2; exit 2
    fi
    local repo="${BASH_REMATCH[1]}" pr_num="${BASH_REMATCH[2]}"
    gh_curl "application/vnd.github.v3.diff" "https://api.github.com/repos/${repo}/pulls/${pr_num}" > "$work_diff"
    parse_diff "$work_diff" > "$updates_file"
    if [[ -s "$updates_file" ]]; then
      render_block "$updates_file" "$block_file"
    fi

    if [[ "$patch_pr" == true || "$dry_run" == true ]]; then
      local current_file="$TMPDIR_WORK/current.md"
      local new_file="$TMPDIR_WORK/new.md"
      local norm_file="$TMPDIR_WORK/norm.md"
      local payload_file="$TMPDIR_WORK/payload.json"
      gh_curl "application/vnd.github+json" "https://api.github.com/repos/${repo}/pulls/${pr_num}" \
        | jq -jr '.body // ""' > "$current_file"
      apply_block_to_body "$current_file" "$block_file" "$new_file"
      tr -d '\r' < "$current_file" > "$norm_file"
      if [[ "$dry_run" == true ]]; then
        cat "$new_file"
        printf '\n'
        return 0
      fi
      if cmp -s "$new_file" "$norm_file"; then
        echo "PR ${pr_ref} body already up to date; skipping PATCH."
        return 0
      fi
      jq -Rn --rawfile body "$new_file" '{body: $body}' > "$payload_file"
      gh_curl "application/vnd.github+json" "https://api.github.com/repos/${repo}/pulls/${pr_num}" PATCH "$payload_file" > /dev/null
      local count
      count="$(wc -l < "$updates_file" | tr -d ' ')"
      echo "Updated PR ${pr_ref} body (${count} image update(s))."
      return 0
    fi

    [[ -s "$block_file" ]] && cat "$block_file" && printf '\n'
    return 0
  fi

  if [[ -n "$diff_file" ]]; then
    cat "$diff_file" > "$work_diff"
  else
    cat > "$work_diff"
  fi
  parse_diff "$work_diff" > "$updates_file"
  [[ -s "$updates_file" ]] || return 0
  render_block "$updates_file" "$block_file"
  cat "$block_file"
  printf '\n'
}

main "$@"
