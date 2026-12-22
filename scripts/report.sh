#!/usr/bin/env bash
# Write the result back to the PRIVATE repository: a commit status on the exact
# SHA, and (optional) one comment with the log tail on the pull request. The
# private repository is the only place the detail goes. HTTP failures print the
# status code, a request id, rate-limit numbers and one word from a closed list, never
# the response body.
#
# Status names: a suite code (sNN) reports under live/sNN. A check code (cNN) reports
# under the context name found in status.json (already validated by sanitize.py and
# checked again here) or live/cNN when there is none, and always also under the generic
# marker ci/cNN (pending at the start, the final state at the end), which the poller reads.
# The context name is never printed.
#
# Public log: fixed words and HTTP status codes only (no sha, no pull request number, no
# run id, no URL, no name). The inputs are checked again here (the workflow checks them too).
# The generic marker is the poller's "finished" signal, so it is posted only after the
# real status was recorded (2xx); if either post fails the step exits non-zero.
set -uo pipefail
mode="${1:-}"
: "${PRIVATE_REPO:?}" "${PRIVATE_TOKEN:?}" "${SHA:?}" "${SUITE_CODE:?}" "${OUT:?}"
bad() { echo "::error::bad input"; exit 1; }
case "$mode" in pending|final) ;; *) bad;; esac
[[ $SHA =~ ^[0-9a-f]{40}$ ]] || bad
[[ $SUITE_CODE =~ ^(s[0-9]{2}|s1[0-9]{2}|s62[a-d]|c[0-9]{2})$ ]] || bad
[[ -z ${PR:-} || ${PR:-} =~ ^[0-9]{1,6}$ ]] || bad
api="https://api.github.com/repos/${PRIVATE_REPO}"
url="${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
post() {  # $1 path, $2 json file, $3 fixed label; returns 0 on a 2xx answer
  # A refused post (403/429/5xx) is retried up to 4 times, waiting retry-after when GitHub
  # sends it (else 15, 45, 90 s; never more than 120 s). The response is read into the
  # runner's temp area and only FIXED WORDS are printed: the rate-limit headers (numbers),
  # a request id, and one word from a closed list matched in the body. The body itself is
  # never printed (it can carry names).
  local code try=0 hdr body wait reason delays d dl
  # REPORT_RETRY_DELAYS: seconds to wait before each retry, space separated (default "15 45 90").
  # Digits and spaces only, else the default. Its word count is the number of retries.
  delays="${REPORT_RETRY_DELAYS-15 45 90}"
  [[ $delays =~ ^[0-9\ ]{0,40}$ ]] || delays="15 45 90"
  read -ra dl <<< "$delays"
  hdr="$OUT/post.hdr"; body="$OUT/post.body"
  while :; do
    code=$(curl -sS -o "$body" -D "$hdr" -w '%{http_code}' -X POST -H "Authorization: Bearer $PRIVATE_TOKEN" \
      -H "Accept: application/vnd.github+json" --data-binary "@$2" "$api/$1" 2>/dev/null) || code=curl-error
    case "$code" in 2*) echo "reported: $3"; return 0;; esac
    reason=other
    if [ -f "$body" ]; then
      for w in "secondary rate limit" "rate limit exceeded" "Bad credentials" "Resource not accessible" \
               "abuse" "Not Found" "Forbidden" "Repository rule" "token expired"; do
        if grep -qiF -- "$w" "$body" 2>/dev/null; then reason=${w// /-}; break; fi
      done
    fi
    echo "::warning::report failed, http $code, try $((try+1)), reason $reason, $(
      tr -d '\r' < "$hdr" 2>/dev/null | grep -iE '^(x-ratelimit-(limit|remaining|used|reset|resource)|retry-after|x-github-request-id):' \
        | grep -E '^[A-Za-z-]+: [A-Za-z0-9:_-]{1,40}$' | tr '\n' ' ')"
    case "$code" in 403|429|500|502|503|504|curl-error) ;; *) return 1;; esac
    try=$((try+1))
    [ "$try" -le "${#dl[@]}" ] || return 1
    wait=${dl[$((try-1))]}
    if [ -z "${REPORT_RETRY_DELAYS+x}" ]; then   # default delays: honour retry-after
      d=$(tr -d '\r' < "$hdr" 2>/dev/null | sed -n 's/^[Rr]etry-[Aa]fter: *\([0-9]\{1,3\}\) *$/\1/p' | head -n 1)
      [ -z "$d" ] || wait=$d
    fi
    [ "$wait" -le 120 ] || wait=120
    sleep "$wait"
  done
}
mkdir -p "$OUT"
if [ "$mode" = pending ]; then
  case "$SUITE_CODE" in c*) pctx="ci/$SUITE_CODE";; *) pctx="live/$SUITE_CODE";; esac
  jq -n --arg u "$url" --arg c "$pctx" \
    '{state:"pending",description:"running",context:$c,target_url:$u}' > "$OUT/p.json"
  post "statuses/$SHA" "$OUT/p.json" status || true   # advisory: the poller posts its own marker
  exit 0
fi
state=$(jq -r .state "$OUT/status.json" 2>/dev/null || echo error)
case "$state" in success|failure|error) ;; *) state=error;; esac
desc=$(jq -r .description "$OUT/status.json" 2>/dev/null || echo "NOT A RESULT")
[ -n "$desc" ] || desc="NOT A RESULT"
ctx=$(jq -r 'if (.context | type) == "string" and (.context | test("\\A[A-Za-z0-9 ()/,.:+_*-]{1,100}\\z"))
                and ((.context | ascii_downcase | startswith("ci/") or startswith("live/")) | not)
                and (.context == (.context | gsub("^ +| +$"; "")))
             then .context else empty end' "$OUT/status.json" 2>/dev/null || true)
[ -n "$ctx" ] || ctx="live/$SUITE_CODE"
rc=0
jq -n --arg s "$state" --arg d "$desc" --arg u "$url" --arg c "$ctx" \
  '{state:$s,description:$d,context:$c,target_url:$u}' > "$OUT/s.json"
if post "statuses/$SHA" "$OUT/s.json" status; then
  case "$SUITE_CODE" in c*)
    jq -n --arg s "$state" --arg d "$desc" --arg u "$url" --arg c "ci/$SUITE_CODE" \
      '{state:$s,description:$d,context:$c,target_url:$u}' > "$OUT/m.json"
    post "statuses/$SHA" "$OUT/m.json" marker || rc=1;;
  esac
else
  rc=1   # no marker: the poller must not treat an unrecorded result as finished
fi
if [ -n "${PR:-}" ] && [ -f "$OUT/run.log" ]; then
  { printf 'Suite %s on `%s`: **%s** ([run](%s))\n\nLast 60 KB of the log:\n\n```\n' "$SUITE_CODE" "$SHA" "$desc" "$url"
    tail -c 60000 "$OUT/run.log" | tr -d '\000' | sed 's/```/` ` `/g'
    printf '\n```\n'; } > "$OUT/comment.md"
  jq -Rs '{body: .}' "$OUT/comment.md" > "$OUT/c.json"
  post "issues/$PR/comments" "$OUT/c.json" comment || true
fi
exit "$rc"
