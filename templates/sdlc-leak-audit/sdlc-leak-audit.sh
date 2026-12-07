#!/usr/bin/env bash
# sdlc-leak-audit: chart a GitHub repo's delivery chain month by month and
# name the rung whose conversion ratio dropped most month over month.
#
# Operationalizes "Find Where Your Agent Gains Leak Out" from
# https://jyoung.dev/blog/agentic-sdlc/
#
# Needs: gh (authenticated), jq, GNU date.
set -euo pipefail

usage() {
  cat <<'EOF'
usage: sdlc-leak-audit.sh --repo OWNER/NAME [--from YYYY-MM] [--to YYYY-MM]
                          [--incidents N,N,...]

  --repo        GitHub repository (required)
  --from        first month, UTC (default: three months before --to)
  --to          last month, UTC (default: last full month)
  --incidents   one incident count per month, comma-separated, oldest first,
                from your paging tool. Adds incidents per merged PR as a signal.

Per month it pulls: default-branch commits, PRs opened, PRs merged, PRs merged
with no review, median hours to first human non-author review, median PR size
(additions + deletions), releases published, and revert commits. Then it divides
each rung by the one above it and reports the ratio with the largest
month-over-month drop.

Keep the window modest (3 to 6 months); each month costs about six API calls
plus one per 100 merged PRs.
EOF
}

die() { echo "sdlc-leak-audit: $*" >&2; exit 1; }

REPO="" FROM="" TO="" INCIDENTS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO="${2:-}"; shift 2 ;;
    --from) FROM="${2:-}"; shift 2 ;;
    --to) TO="${2:-}"; shift 2 ;;
    --incidents) INCIDENTS="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done

command -v gh >/dev/null || die "gh not found"
command -v jq >/dev/null || die "jq not found"
[ -n "$REPO" ] || { usage >&2; die "--repo is required"; }
[[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "--repo must be OWNER/NAME"
OWNER="${REPO%%/*}" NAME="${REPO##*/}"

THIS_MONTH="$(date -u +%Y-%m)"
[ -n "$TO" ] || TO="$(date -u -d "${THIS_MONTH}-01 -1 month" +%Y-%m)"
[ -n "$FROM" ] || FROM="$(date -u -d "${TO}-01 -3 month" +%Y-%m)"
for m in "$FROM" "$TO"; do
  [[ "$m" =~ ^[0-9]{4}-(0[1-9]|1[0-2])$ ]] || die "months must be YYYY-MM, got: $m"
done

MONTHS=()
m="$FROM"
while [[ "$m" < "$TO" || "$m" == "$TO" ]]; do
  MONTHS+=("$m")
  m="$(date -u -d "${m}-01 +1 month" +%Y-%m)"
  [ "${#MONTHS[@]}" -le 24 ] || die "window longer than 24 months; narrow it"
done
[ "${#MONTHS[@]}" -ge 2 ] || die "need at least two months to compare (--from before --to)"

INC=()
if [ -n "$INCIDENTS" ]; then
  IFS=',' read -r -a INC <<<"$INCIDENTS"
  [ "${#INC[@]}" -eq "${#MONTHS[@]}" ] \
    || die "--incidents has ${#INC[@]} values for ${#MONTHS[@]} months"
  for v in "${INC[@]}"; do [[ "$v" =~ ^[0-9]+$ ]] || die "--incidents values must be integers"; done
fi

PARTIAL=""
if [[ ! "$TO" < "$THIS_MONTH" ]]; then PARTIAL="$TO"; fi

BRANCH="$(gh api "repos/$REPO" --jq .default_branch)" || die "cannot read $REPO"

count_search() {  # $1 = search query; prints issueCount
  gh api graphql -f query='query($q:String!){search(query:$q,type:ISSUE,first:1){issueCount}}' \
    -F q="$1" --jq .data.search.issueCount
}

# Merged-PR detail: per PR, size and hours to first review by a human other
# than the author (bot reviewers such as Copilot are skipped).
# GitHub search returns at most 1000 results per query.
merged_detail() {  # $1 = start date, $2 = end date; prints JSON array
  local q="repo:$REPO is:pr is:merged merged:$1..$2" cursor="" page all="[]" args
  while :; do
    args=(-f query='query($q:String!,$after:String){search(query:$q,type:ISSUE,first:100,after:$after){
      pageInfo{hasNextPage endCursor}
      nodes{... on PullRequest{createdAt additions deletions author{login}
        reviews(first:20){nodes{submittedAt author{__typename login}}}}}}}' -F q="$q")
    [ -n "$cursor" ] && args+=(-F after="$cursor")
    page="$(gh api graphql "${args[@]}")"
    all="$(jq -c --argjson acc "$all" '$acc + .data.search.nodes' <<<"$page")"
    [ "$(jq -r .data.search.pageInfo.hasNextPage <<<"$page")" = "true" ] || break
    cursor="$(jq -r .data.search.pageInfo.endCursor <<<"$page")"
  done
  printf '%s\n' "$all"
}

RELEASES="$(gh api "repos/$REPO/releases?per_page=100" --paginate \
  --jq '.[] | select(.draft == false) | .published_at // empty')"

TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT

echo "sdlc-leak-audit: $REPO (default branch $BRANCH), ${FROM} to ${TO}, UTC months" >&2
i=0
for m in "${MONTHS[@]}"; do
  start="${m}-01"
  end="$(date -u -d "${start} +1 month -1 day" +%Y-%m-%d)"
  echo "  fetching $m" >&2

  commits="$(gh api graphql -f query='query($o:String!,$n:String!,$b:String!,$s:GitTimestamp!,$u:GitTimestamp!){
    repository(owner:$o,name:$n){ref(qualifiedName:$b){target{... on Commit{history(since:$s,until:$u){totalCount}}}}}}' \
    -F o="$OWNER" -F n="$NAME" -F b="refs/heads/$BRANCH" \
    -F s="${start}T00:00:00Z" -F u="${end}T23:59:59Z" \
    --jq .data.repository.ref.target.history.totalCount)"
  opened="$(count_search "repo:$REPO is:pr created:$start..$end")"
  merged="$(count_search "repo:$REPO is:pr is:merged merged:$start..$end")"
  noreview="$(count_search "repo:$REPO is:pr is:merged merged:$start..$end review:none")"
  reverts="$(gh api -X GET search/commits \
    -f q="repo:$REPO committer-date:$start..$end \"This reverts commit\"" --jq .total_count)"
  releases="$(printf '%s\n' "$RELEASES" \
    | awk -v s="$start" -v e="${end}T23:59:59Z" 'NF && $0 >= s && $0 <= e' | wc -l | tr -d ' ')"

  stats="$(merged_detail "$start" "$end" | jq -r '
    def median: sort | length as $n
      | if $n == 0 then "na"
        elif $n % 2 == 1 then .[($n - 1) / 2]
        else (.[$n / 2 - 1] + .[$n / 2]) / 2 end;
    [ .[] | select(.createdAt != null) ] as $prs
    | ($prs | map(.additions + .deletions) | median) as $size
    | ($prs | map(. as $p
        | [ .reviews.nodes[]
            | select(.submittedAt != null and .author.__typename == "User"
                    and .author.login != ($p.author.login // "")) ]
        | sort_by(.submittedAt) | first
        | select(. != null)
        | ((.submittedAt | fromdateiso8601) - ($p.createdAt | fromdateiso8601)) / 3600)) as $ttfr
    | "\($size)\t\($ttfr | median)\t\($ttfr | length)\t\($prs | length)"')"

  inc="na"; [ "${#INC[@]}" -gt 0 ] && inc="${INC[$i]}"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$m" "$commits" "$opened" "$merged" "$noreview" "$releases" "$reverts" "$inc" "$stats" >>"$TMP"
  i=$((i + 1))
done

awk -F'\t' -v repo="$REPO" -v branch="$BRANCH" -v partial="$PARTIAL" '
function ratio(a, b) { return (b > 0) ? a / b : "na" }
function fmt(x, d) { return (x == "na") ? "n/a" : sprintf("%." d "f", x) }
function pct(a, b) { return (a == "na" || b == "na" || a == 0) ? "na" : (b - a) / a * 100 }
function fpct(x) { return (x == "na") ? "n/a" : sprintf("%+.0f%%", x) }
{
  n++; M[n] = $1; C[n] = $2; O[n] = $3; G[n] = $4; NR_[n] = $5; R[n] = $6
  V[n] = $7; I[n] = $8; S[n] = $9; T[n] = $10; TN[n] = $11; GN[n] = $12
  RA[1, n] = ratio(O[n], C[n]); RA[2, n] = ratio(G[n], O[n]); RA[3, n] = ratio(R[n], G[n])
  if (I[n] != "na") hasinc = 1
}
END {
  RN[1] = "PRs opened / commits"; RN[2] = "PRs merged / PRs opened"; RN[3] = "releases / PRs merged"
  NUM[1] = "O"; DEN[1] = "C"; NUM[2] = "G"; DEN[2] = "O"; NUM[3] = "R"; DEN[3] = "G"
  FIX[1] = "Size the Spec to the Change / Plan in Merge-Ready Task Length: work is committed but not packaged as reviewable PRs"
  FIX[2] = "Staff Review as the Binding Constraint: PRs are opened faster than they merge"
  FIX[3] = "Harden the Release Gate, Do Not Relax It: merged work is not reaching a release"

  printf "sdlc-leak-audit  %s  (default branch %s, UTC calendar months)\n\n", repo, branch
  printf "Chain\n%-8s %8s %8s %8s %9s %8s %8s\n", "month", "commits", "opened", "merged", "releases", "reverts", "incid."
  for (k = 1; k <= n; k++)
    printf "%-8s %8d %8d %8d %9d %8d %8s%s\n", M[k], C[k], O[k], G[k], R[k], V[k], \
      (I[k] == "na" ? "-" : I[k]), (M[k] == partial ? "  (partial month)" : "")

  printf "\nReview signals (merged PRs)\n%-8s %10s %16s %14s\n", "month", "no-review", "1st human rev h", "median size"
  for (k = 1; k <= n; k++) {
    nrs[k] = ratio(NR_[k], G[k])
    printf "%-8s %9s%% %16s %14s%s\n", M[k], (nrs[k] == "na" ? "n/a" : sprintf("%.0f", nrs[k] * 100)), \
      fmt(T[k], 1), (S[k] == "na" ? "n/a" : sprintf("%d", S[k])), \
      (G[k] > GN[k] ? sprintf("  (detail on first %d of %d)", GN[k], G[k]) : "")
  }

  printf "\nRung ratios (each rung / the rung above it)\n%-8s", "month"
  for (r = 1; r <= 3; r++) printf " %24s", RN[r]
  printf "\n"
  for (k = 1; k <= n; k++) {
    printf "%-8s", M[k]
    for (r = 1; r <= 3; r++) printf " %24s", fmt(RA[r, k], 3)
    printf "\n"
  }

  printf "\nMonth-over-month change in each ratio\n%-26s", "ratio"
  for (k = 2; k <= n; k++) printf " %16s", substr(M[k-1], 3) ">" substr(M[k], 3)
  printf "\n"
  worst = "na"
  for (r = 1; r <= 3; r++) {
    printf "%-26s", RN[r]
    for (k = 2; k <= n; k++) {
      d = pct(RA[r, k-1], RA[r, k])
      printf " %16s", fpct(d)
      if (d != "na" && (worst == "na" || d < worst)) { worst = d; wr = r; wk = k }
    }
    printf "\n"
  }

  printf "\n"
  if (worst == "na" || worst >= 0) {
    printf "Leak: no rung ratio fell month over month in this window.\n"
  } else {
    printf "Leak: %s fell %.0f%% from %s to %s, the largest month-over-month drop on the chain.\n", \
      RN[wr], -worst, M[wk-1], M[wk]
    printf "  Fix first: %s.\n", FIX[wr]
    lo = 0
    for (k = wk - 1; k <= wk; k++) {
      a = (NUM[wr] == "O") ? O[k] : (NUM[wr] == "G") ? G[k] : R[k]
      b = (DEN[wr] == "C") ? C[k] : (DEN[wr] == "O") ? O[k] : G[k]
      if (a < 10 || b < 10) lo = 1
    }
    if (lo) printf "  Low counts behind this ratio (under 10 in a month): one event moves it a lot. Confirm with a longer window before acting.\n"
    if (M[wk] == partial || M[wk-1] == partial) printf "  The drop involves a partial month; rerun after it closes.\n"
  }

  # Rising-signal checks, first month vs last month (the post'\''s review table).
  printf "\nSignals, %s vs %s\n", M[1], M[n]
  flagged = 0
  if (nrs[1] != "na" && nrs[n] != "na" && nrs[n] > nrs[1]) {
    printf "  Share merged with no review rose (%.0f%% to %.0f%%). Post signal: the review gate is being bypassed, not scaled.\n", nrs[1]*100, nrs[n]*100; flagged++ }
  if (T[1] != "na" && T[n] != "na" && T[n] > T[1] && G[n] > G[1]) {
    printf "  Median hours to first review (%.1f to %.1f) and merge count (%d to %d) both rose. Post signal: the queue is absorbing agent output.\n", T[1], T[n], G[1], G[n]; flagged++ }
  if (S[1] != "na" && S[n] != "na" && T[1] != "na" && T[n] != "na" && S[n] > S[1] && T[n] > T[1]) {
    printf "  Median PR size (%d to %d lines) rose with time to first review. Post signal: batches may be too large to read.\n", S[1], S[n]; flagged++ }
  rv1 = ratio(V[1], G[1]); rvn = ratio(V[n], G[n])
  if (rv1 != "na" && rvn != "na" && rvn > rv1) {
    printf "  Reverts per merged PR rose (%.3f to %.3f). Post signal: more volume is buying more rework.\n", rv1, rvn; flagged++ }
  if (hasinc) {
    i1 = ratio(I[1], G[1]); iN = ratio(I[n], G[n])
    if (i1 != "na" && iN != "na" && iN > i1) {
      printf "  Incidents per merged PR rose (%.3f to %.3f). Post signal: instability is scaling with throughput.\n", i1, iN; flagged++ }
  }
  if (!flagged) printf "  None of the review or instability signals rose.\n"
  if (!hasinc) printf "  Incidents not supplied; pass --incidents from your paging tool to add the last rung.\n"

  printf "\nHow to read this: ratios are counts divided by counts, not causal effects. Commits are\n"
  printf "default-branch only; reverts are commits whose message contains \"This reverts commit\";\n"
  printf "first review is the earliest review by a human other than the PR author (bot reviews are skipped\n"
  printf "here but still count as a review for the no-review share), measured from PR creation; size is\n"
  printf "additions + deletions; bot-authored PRs count everywhere. In squash-merge repos each merged\n"
  printf "PR is one default-branch commit, so PRs opened / commits can exceed 1; lean on the other ratios.\n"
}' "$TMP"
