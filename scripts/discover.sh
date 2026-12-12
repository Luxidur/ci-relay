#!/usr/bin/env bash
# Work discovery for the relay. Prints nothing sensitive in the public log: callers use --item N or --matrix.
# --matrix : JSON array of indexes [0,1,..], one per ELIGIBLE repository (stable slots; a slot exits fast when its repo is unchanged)
# --item N : prints "owner/repo sha branch changed(0|1)" for slot N
set -uo pipefail
mode="${1:---matrix}"; want="${2:-}"
items=()
while read -r repo; do
  [ -z "$repo" ] && continue
  [ "$repo" = "${GITHUB_REPOSITORY:-}" ] && continue
  br=$(gh api "repos/$repo" --jq .default_branch 2>/dev/null) || continue
  has=0
  for f in .ci/verify.sh .github/ci/land-checks.sh .relay/task.sh; do
    gh api "repos/$repo/contents/$f?ref=$br" --jq .sha > /dev/null 2>&1 && has=1
  done
  [ "$has" = 1 ] || continue
  sha=$(gh api "repos/$repo/commits/$br" --jq .sha 2>/dev/null) || continue
  last=$(gh api "repos/$repo/contents/RELAY_LAST_SHA?ref=ci-report" --jq .content 2>/dev/null | base64 -d 2>/dev/null | tr -d '[:space:]')
  if [ "$sha" = "$last" ]; then ch=0; else ch=1; fi
  items+=("$repo $sha $br $ch")
done < <(gh api user/repos --paginate --jq '.[] | select(.permissions.push == true) | select(.archived == false) | .full_name' 2>/dev/null | sort)
case "$mode" in
  --item) [ -n "$want" ] && [ "$want" -lt "${#items[@]}" ] && echo "${items[$want]}" ;;
  *) n=${#items[@]}; out="["; for ((i=0;i<n;i++)); do out+="$i"; [ $((i+1)) -lt $n ] && out+=","; done; echo "${out}]" ;;
esac
