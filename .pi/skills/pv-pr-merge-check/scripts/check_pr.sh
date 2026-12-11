#!/usr/bin/env bash
#
# check_pr.sh — Check whether a pv-monitoring PR can be merged.
#
# A PR is mergeable only if every container image that the PR introduces or
# changes is already cached in the local registry (registry.fritz.box)
# for all cluster architectures (linux/amd64 + linux/arm64).
#
# registry.fritz.box (zot) is a pull-through cache: an uncached tag still pulls
# from upstream over the WAN. So a MISSING image is a policy/performance finding
# (slow first pull, docker.io rate-limit exposure, hard failure if upstream has
# dropped the tag) - not a guaranteed ImagePullBackOff.
#
# Handles:
#   * rancher HelmChart resources (helm.cattle.io/v1): resolves the images the
#     new chart version pulls by rendering the chart with the PR's valuesContent.
#   * kustomization.yaml changes: runs `kustomize build` on the PR head copy of
#     the changed overlay and extracts the rendered `image:` references
#     (catches `images: name/newTag` patches, which have no literal `image:` key).
#   * plain manifests with explicit `image:` keys.
#
# Per-image architecture policy exceptions (see required_arches):
#   * ghcr.io/immich-app/immich-machine-learning:<ver>-rocm
#       never mirrored -> ignored entirely by the merge check.
#   * docker.io/bats/bats (kube-prometheus-stack grafana-test Pod,
#     helm.sh/hook: test)
#       test-only image, never mirrored -> ignored entirely.
#   * ghcr.io/immich-app/immich-machine-learning:<ver>-rknn and
#     ghcr.io/immich-app/immich-server
#       mirrored linux/arm64 only (deployed on arm64 nodes only) -> only
#       linux/arm64 is required.
#
# Usage:  check_pr.sh <PR-number> [--mirror <registry>] [--arches "a b"]
#
# Exit codes: 0 = mergeable (all images cached), 1 = NOT mergeable,
#             2 = usage/tooling error.
#
set -uo pipefail

MIRROR="${MIRROR:-registry.fritz.box}"
ARCHES="${ARCHES:-}"
PR="${1:-}"
[[ -n "$PR" ]] && shift || true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --mirror) MIRROR="$2"; shift 2 ;;
    --arches) ARCHES="$2"; shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

for t in gh git helm yq regctl kubectl; do
  command -v "$t" >/dev/null 2>&1 || { echo "missing required tool: $t" >&2; exit 2; }
done

# Determine required architectures from the live cluster (override with --arches).
if [[ -z "$ARCHES" ]]; then
  cluster_arches=$(kubectl get nodes -o json 2>/dev/null \
    | jq -r '.items[].status.nodeInfo.architecture' | sort -u | sed 's|^|linux/|' | tr '\n' ' ' | sed 's/ *$//')
  ARCHES="${cluster_arches:-linux/amd64 linux/arm64}"
fi

TMPDIR=$(mktemp -d)
trap 'git worktree remove --force "$TMPDIR/head" >/dev/null 2>&1; rm -rf "$TMPDIR"; helm repo remove pvprcheck >/dev/null 2>&1 || true' EXIT

# Pick a kustomize renderer. `kubectl kustomize` preferred so the check renders
# with the same (kubectl-pinned) kustomize version the deploy scripts use;
# standalone kustomize is only a fallback.
KUSTOMIZE=()
if kubectl kustomize --help >/dev/null 2>&1; then
  KUSTOMIZE=(kubectl kustomize)
elif command -v kustomize >/dev/null 2>&1; then
  KUSTOMIZE=(kustomize build)
fi

# ---------------------------------------------------------------- helpers ----

# normalize_image <image> -> prints "registry repo:tag" (docker.io/library defaults)
normalize_image() {
  local img="$1" registry remainder repo tag
  local first_part="${img%%[/:]*}"
  if [[ "$first_part" == *.* ]]; then
    registry="$first_part"
    remainder="${img#*/}"
    repo="${remainder%%:*}"
  else
    registry="docker.io"
    repo="${img%%:*}"
  fi
  # Docker official images: a bare name under docker.io implicitly means library/,
  # i.e. docker.io/busybox and docker.io/library/busybox are the same image.
  case "$registry" in
    docker.io|index.docker.io|registry-1.docker.io)
      [[ "$repo" != */* ]] && repo="library/$repo"
      ;;
  esac
  tag="${img##*:}"
  [[ "$img" == "$tag" ]] && tag="latest"
  echo "$registry $repo:$tag"
}

# mirror_candidates <image> -> one mirror path per line to try.
# The normalised path first; for docker.io official images also the bare
# (non-library/) path, so a mirror stored either way counts as present.
mirror_candidates() {
  local img="$1" registry repo_tag bare
  read -r registry repo_tag <<< "$(normalize_image "$img")"
  if [[ "$registry" == "$MIRROR" ]]; then
    echo "$img"
    return
  fi
  echo "$MIRROR/$registry/$repo_tag"
  case "$registry" in
    docker.io|index.docker.io|registry-1.docker.io)
      bare="${repo_tag#library/}"
      [[ "$bare" != "$repo_tag" ]] && echo "$MIRROR/$registry/$bare"
      ;;
  esac
}

# required_arches <image> -> "skip" (excluded from the check) or the space-
# separated architectures this image must be mirrored for (subset of $ARCHES).
# Workload exceptions: images that are intentionally never mirrored or only
# mirrored for a subset of cluster architectures.
required_arches() {
  local img="$1"
  case "$img" in
    # rocm ML build runs outside the mirrored path and is never mirrored.
    ghcr.io/immich-app/immich-machine-learning:*-rocm)
      echo "skip" ;;
    # grafana-test test hook Pod (helm.sh/hook: test, runs only via `helm
    # test`); never mirrored -> never a merge blocker.
    docker.io/bats/bats:*|bats/bats:*)
      echo "skip" ;;
    # rknn + immich-server run on arm64 nodes only; mirrored arm64-only.
    ghcr.io/immich-app/immich-machine-learning:*-rknn|ghcr.io/immich-app/immich-server:*)
      echo "linux/arm64" ;;
    *)
      echo "$ARCHES" ;;
  esac
}

# ------------------------------------------------------------------- PR ----

# Capture stdout only: gh (>= 2.106) prints hints to stderr; merging them into
# the JSON capture breaks jq and yields empty vars -> false "MERGEABLE".
if ! pr_json=$(gh pr view "$PR" --json number,title,state,url,baseRefName,headRefName 2>"$TMPDIR/gh-err.log"); then
  echo "ERROR: gh pr view $PR failed:" >&2
  cat "$TMPDIR/gh-err.log" >&2
  exit 2
fi
if ! echo "$pr_json" | jq -e . >/dev/null 2>&1; then
  echo "ERROR: gh pr view $PR did not return JSON:" >&2
  echo "$pr_json" >&2
  exit 2
fi
if [[ -z "$(echo "$pr_json" | jq -r .headRefName)" || -z "$(echo "$pr_json" | jq -r .baseRefName)" ]]; then
  echo "ERROR: gh pr view $PR returned empty base/head ref" >&2
  exit 2
fi
title=$(echo "$pr_json" | jq -r .title)
state=$(echo "$pr_json" | jq -r .state)
base=$(echo "$pr_json" | jq -r .baseRefName)
head=$(echo "$pr_json" | jq -r .headRefName)
url=$(echo "$pr_json" | jq -r .url)

echo "PR #$PR: $title"
echo "  state: $state   base: $base   head: $head"

# Explicit refspecs so the remote-tracking refs are refreshed (a bare
# `git fetch origin <branch>` only updates FETCH_HEAD on some git versions).
git fetch -q origin "+refs/heads/$base:refs/remotes/origin/$base" \
              "+refs/heads/$head:refs/remotes/origin/$head" >/dev/null 2>&1 || true
BASE_SHA="origin/$base"
HEAD_SHA="origin/$head"
# Renovate PRs use in-repo branches; if head is a fork, origin/$head does not
# exist and we fall back to the PR ref (base stays the base branch!).
if ! git rev-parse -q --verify "$HEAD_SHA" >/dev/null; then
  git fetch -q origin "+refs/pull/$PR/head:refs/remotes/origin/pr-$PR"
  HEAD_SHA="origin/pr-$PR"
fi
git rev-parse -q --verify "$HEAD_SHA" >/dev/null || { echo "ERROR: cannot resolve PR head" >&2; exit 2; }

# Working tree at PR head, so kustomize build can resolve bases/overlays.
WORKTREE="$TMPDIR/head"
if [[ ${#KUSTOMIZE[@]} -gt 0 ]]; then
  git worktree add -q --detach "$WORKTREE" "$HEAD_SHA" 2>/dev/null || {
    echo "WARNING: could not create PR-head worktree; kustomization rendering disabled" >&2
    WORKTREE=""
  }
fi

files=$(git diff --name-only "$BASE_SHA...$HEAD_SHA" -- '*.yaml' '*.yml')
if [[ -z "$files" ]]; then
  echo "  No YAML files changed -> no image changes. MERGEABLE (nothing to cache)."
  exit 0
fi

images_file="$TMPDIR/images.txt"
: >"$images_file"

# ------------------------------------------- direct image refs in manifests --

for f in $files; do
  content=$(git show "$HEAD_SHA:$f" 2>/dev/null) || continue

  # plain `image:` keys anywhere in the changed manifests
  direct=$(echo "$content" | yq -N -r '[.. | select(has("image")) | .image] | .[]' 2>/dev/null | grep -v '^$' || true)

  # ---- kustomization.yaml overlays ----
  if [[ "$(basename "$f")" == kustomization.yaml || "$(basename "$f")" == kustomization.yml ]]; then
    kdir=$(dirname "$f")
    kustom_imgs=""
    if [[ -n "$WORKTREE" ]]; then
      if rendered=$("${KUSTOMIZE[@]}" "$WORKTREE/$kdir" 2>"$TMPDIR/kustomize.err"); then
        kustom_imgs=$(echo "$rendered" | yq -N -r '[.. | select(has("image")) | .image] | .[]' 2>/dev/null | grep -v '^$' || true)
      else
        echo "  WARNING: kustomize build failed for $kdir:" >&2
        sed 's/^/    /' "$TMPDIR/kustomize.err" >&2
      fi
    fi
    if [[ -z "$kustom_imgs" ]]; then
      # fallback: the `images:` patches declared in the changed file itself
      kustom_imgs=$(echo "$content" | yq -N -r '.images[]? | .name + ":" + (.newTag // "latest")' 2>/dev/null | grep -v '^$' || true)
    fi
    if [[ -n "$kustom_imgs" ]]; then
      echo "  checking kustomization images [$f]: $(echo "$kustom_imgs" | sort -u | tr '\n' ' ')"
      direct="$direct"$'\n'"$kustom_imgs"
    fi
  fi

  # ---- rancher HelmChart resources ----
  charts=$(echo "$content" | yq -o=json -N '.' 2>/dev/null \
            | jq -c 'select(.kind=="HelmChart") | {repo:.spec.repo, chart:.spec.chart, version:.spec.version, values:.spec.valuesContent}' \
            || true)

  if [[ -n "$charts" ]]; then
    while IFS= read -r c; do
      [[ -z "$c" ]] && continue
      repo_url=$(echo "$c" | jq -r '.repo')
      chart=$(echo "$c" | jq -r '.chart')
      ver=$(echo "$c" | jq -r '.version')
      echo "$c" | jq -r '.values // ""' > "$TMPDIR/values.yaml"
      echo "  resolving helm chart $chart ($ver) from $repo_url [$f]" >&2
      helm repo add pvprcheck "$repo_url" --force-update >/dev/null 2>&1
      if ! helm template pvprcheck "pvprcheck/$chart" --version "$ver" \
             -f "$TMPDIR/values.yaml" > "$TMPDIR/rendered.yaml" 2>"$TMPDIR/helm.err"; then
        echo "    WARNING: helm template failed; falling back to chart defaults:" >&2
        sed 's/^/    /' "$TMPDIR/helm.err" >&2
      fi
      rendered_imgs=$(yq -N -r '[.. | select(has("image")) | .image] | .[]' "$TMPDIR/rendered.yaml" 2>/dev/null | grep -v '^$' || true)
      direct="$direct"$'\n'"$rendered_imgs"
      echo "  checking helm chart images: $(echo "$rendered_imgs" | sort -u | tr '\n' ' ')"
      # show what currently runs in the target namespace (context only)
      tns=$(echo "$content" | yq -N -r 'select(.kind=="HelmChart") | .spec.targetNamespace // "kube-system"' 2>/dev/null | head -1)
      cur=$(kubectl get pods -n "$tns" -o json 2>/dev/null \
             | jq -r '.items[].spec.containers[].image' | sort -u | tr '\n' ' ')
      [[ -n "$cur" ]] && echo "  current images in namespace $tns: $cur" >&2
    done <<< "$charts"
  fi

  for img in $direct; do
    [[ -n "$img" ]] && echo "$img" >> "$images_file"
  done
done

images=$(sort -u "$images_file" | grep -v '^$' || true)
if [[ -z "$images" ]]; then
  echo "  No container images found in the changed YAML. MERGEABLE (nothing to cache)."
  exit 0
fi

# ---------------------------------------------------------- mirror check ----

regctl registry set --tls=disabled "$MIRROR" >/dev/null 2>&1 || true

echo
echo "Checking mirror $MIRROR (arches: $ARCHES) ..."
missing=0
checked=0
while read -r img; do
  req_arches=$(required_arches "$img")
  if [[ "$req_arches" == "skip" ]]; then
    echo "  SKIP     $img  (never mirrored by design -> excluded from merge check)"
    continue
  fi
  mapfile -t candidates < <(mirror_candidates "$img")
  checked=$((checked+1))
  found="" tried="" best_hit="" best_missing=999 best_missing_list=""
  for cand in "${candidates[@]}"; do
    arch_missing=()
    for arch in $req_arches; do
      if ! regctl manifest head --platform "$arch" "$cand" >/dev/null 2>&1; then
        arch_missing+=("$arch")
      fi
    done
    if [[ ${#arch_missing[@]} -eq 0 ]]; then
      found="$cand"
      break
    fi
    tried="$tried $cand"
    if (( ${#arch_missing[@]} < best_missing )); then
      best_missing=${#arch_missing[@]}
      best_hit="$cand"
      best_missing_list="${arch_missing[*]}"
    fi
  done
  if [[ -n "$found" ]]; then
    if [[ "$req_arches" != "$ARCHES" ]]; then
      echo "  OK       $img  ->  $found  [arch policy: $req_arches]"
    else
      echo "  OK       $img  ->  $found"
    fi
  else
    missing=$((missing+1))
    echo "  MISSING  $img"
    echo "           -> $best_hit  [missing: $best_missing_list]"
    for cand in $tried; do
      [[ "$cand" == "$best_hit" ]] && continue
      echo "           (also tried $cand)"
    done
  fi
done <<< "$images"

echo
if [[ $missing -gt 0 ]]; then
  echo "RESULT: NOT mergeable — $missing of $checked checked image(s) not cached on $MIRROR."
  echo "        Uncached images fall back to upstream: WAN pull, docker.io rate limits, and a"
  echo "        hard failure if upstream no longer serves the tag."
  echo "        Let the regsync CronJob (zot namespace) cache them, or ask the user to run it."
  exit 1
else
  echo "RESULT: MERGEABLE — all $checked checked image(s) cached on $MIRROR for all required architectures."
  exit 0
fi
