#!/usr/bin/env bash
# Verifies one private repository at its newest default-branch commit and writes the results back to that repository.
# The PUBLIC log must never contain code, names or output: everything goes to files; only counts are printed.
# usage: verify-repo.sh <index>
set -uo pipefail
idx="$1"
item=$(bash "$(dirname "$0")/discover.sh" --item "$idx")
[ -z "$item" ] && { echo "nothing to do for this slot"; exit 0; }
read -r repo sha br changed <<< "$item"
[ "$changed" = "1" ] || { echo "unchanged since the last verification"; exit 0; }
echo "::add-mask::$repo"; echo "::add-mask::${repo#*/}"; echo "::add-mask::$sha"
base="${RELAY_CLONE_BASE:-https://x-access-token:${GH_TOKEN}@github.com/}"
work=/tmp/work; rm -rf "$work"; log=/tmp/relay.log; : > "$log"
api_put() { # api_put <path-in-repo> <file> <message>   (to the ci-report branch; creates the branch if missing)
  local p="$1" f="$2" m="$3" s
  s=$(gh api "repos/$repo/contents/$p?ref=ci-report" --jq .sha 2>/dev/null || true)
  jq -n --arg message "$m" --arg content "$(base64 -w0 "$f")" --arg sha "$s" '{message:$message,content:$content,branch:"ci-report"} + (if $sha != "" then {sha:$sha} else {} end)' > /tmp/body.json
  gh api -X PUT "repos/$repo/contents/$p" --input /tmp/body.json > /dev/null 2>&1
}
ensure_branch() { gh api "repos/$repo/branches/ci-report" > /dev/null 2>&1 || gh api -X POST "repos/$repo/git/refs" -f ref=refs/heads/ci-report -f sha="$sha" > /dev/null 2>&1; }
ensure_branch
# Mark this commit as attempted first, so the next tick does not start a duplicate run.
printf '%s\n' "$sha" > /tmp/last.txt; api_put RELAY_LAST_SHA /tmp/last.txt "relay: started $sha"
if ! git clone -q "${base}${repo}.git" "$work" >> "$log" 2>&1; then echo "clone failed"; exit 0; fi
cd "$work" && git checkout -q "$sha" >> "$log" 2>&1
export GITHUB_REPOSITORY="$repo" GITHUB_SHA="$sha" GITHUB_REF="refs/heads/$br" GITHUB_SERVER_URL="https://github.com" GITHUB_RUN_ID="${GITHUB_RUN_ID:-0}"
task_code=""
if [ -f .relay/task.sh ]; then
  cp .relay/task.sh /tmp/task.sh
  git config user.name "ci-relay"; git config user.email "ci-relay@users.noreply.github.com"
  git rm -q .relay/task.sh && git commit -q -m "Relay task consumed" && git push -q origin "HEAD:$br" >> "$log" 2>&1 || echo "could not consume the task" >> "$log"
  timeout 5400 bash /tmp/task.sh > /tmp/task.out 2>&1; task_code=$?
  { echo "# Relay task log"; echo; echo "- Commit: $sha"; echo "- Exit status: $task_code"; echo; echo '```'; tail -c 60000 /tmp/task.out; echo '```'; } > /tmp/task.md
  api_put RELAY_TASK_LOG.md /tmp/task.md "relay: task log for $sha"
  git fetch -q origin "$br" >> "$log" 2>&1; git checkout -q -f "origin/$br" >> "$log" 2>&1; sha=$(git rev-parse HEAD); export GITHUB_SHA="$sha"
fi
cmd=""; [ -f .ci/verify.sh ] && cmd="bash .ci/verify.sh"; [ -z "$cmd" ] && [ -f .github/ci/land-checks.sh ] && cmd="bash .github/ci/land-checks.sh"
if [ -z "$cmd" ]; then echo "no verification command; task exit=${task_code:-none}"; exit 0; fi
# Run the checks in their own process group and watch the branch: if a newer commit lands while they run,
# this run is stale. Abandon it at once so the newest commit is verified without waiting.
setsid timeout 5000 bash -c "$cmd" > /tmp/out.log 2>&1 &
vpid=$!; superseded=0
while kill -0 "$vpid" 2>/dev/null; do
  sleep "${RELAY_WATCH_SECONDS:-20}"
  now=$(gh api "repos/$repo/commits/$br" --jq .sha 2>/dev/null)
  if [ -n "$now" ] && [ "$now" != "$GITHUB_SHA" ]; then superseded=1; kill -TERM -- "-$vpid" 2>/dev/null; kill -TERM "$vpid" 2>/dev/null; break; fi
done
wait "$vpid" 2>/dev/null; code=$?
if [ "$superseded" = 1 ]; then echo "superseded by a newer commit; not reporting"; exit 0; fi
if [ -f .ci/verify.sh ]; then
  : # that script publishes its own CI_REPORT.md (it uses GH_TOKEN, which here is the relay token)
else
  { echo "# CI report"; echo; echo "- Result: $([ $code -eq 0 ] && echo success || echo failure)"; echo "- Commit: $sha"; echo "- Ref: refs/heads/$br"; echo "- Run: relay (public log intentionally empty)"; echo "- Time: $(date -u +%Y-%m-%dT%H:%M:%SZ)"; echo
    if [ $code -ne 0 ]; then echo '```'; tail -c 40000 /tmp/out.log; echo '```'; else echo "Checks passed."; grep -E '^(ℹ|# )(tests|pass|fail|skipped)' /tmp/out.log | tail -8; fi; } > /tmp/report.md
  api_put CI_REPORT.md /tmp/report.md "relay: CI report for $sha"
fi
echo "verified one repository: exit $code, task ${task_code:-none}"
