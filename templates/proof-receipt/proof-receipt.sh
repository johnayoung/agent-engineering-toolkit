#!/usr/bin/env bash
# proof-receipt: print which of the three meanings of "verified" a change earns.
#
#   acceptance  the checker accepted it          (runs the tool; this script can earn it)
#   binding     the proof still binds the spec   (statement diff + trust audit; mechanical half)
#   fidelity    the spec means what you wanted   (a named human; this script never earns it)
#
# Detects Lean, Dafny, Verus and Kani in a git repo, runs each tool's own audit
# (#print axioms against an allowlist, dafny audit, verus --no-cheating, Kani with
# unwinding assertions on), diffs theorem / requires / ensures / harness statements
# against the base branch to catch weakening, scans added lines for new assumptions,
# and prints the receipt plus the clause list a human still has to review.
#
# Runs the repo's own build (lake, dafny, verus, cargo kani): only point it at code
# you are willing to build. Exit: 0 acceptance + trusted base + binding all earned
# (fidelity still open), 1 otherwise, 2 usage or environment error.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LIB="$HERE/lib"
POST_URL="https://jyoung.dev/blog/proofs-verifier-agent-written-code/"

usage() {
  cat <<'EOF'
usage: proof-receipt.sh [options] [REPO]

  REPO                 git checkout to inspect (default: .)
  --base REF           base to diff against (default: origin/HEAD, origin/main,
                       origin/master, main, master; first that resolves)
  --no-run             skip the tools; statement diff and assumption scan only
  --allow-axiom NAME   extend the Lean allowlist (default: propext Classical.choice
                       Quot.sound); repeatable
  --dafny-target PATH  file or dfyconfig.toml to verify and audit (default: root
                       dfyconfig.toml if present, else the changed .dfy files); repeatable
  --dafny-arg ARG      extra option for dafny verify only (e.g. --allow-warnings); repeatable.
                       It changes what the checker accepts, so the report prints it
  --verus-root PATH    crate root for verus (default: src/lib.rs or src/main.rs
                       if it uses verus!/vstd)
  --verus-cmd CMD      acceptance command, run with bash -c in the repo root; the
                       audit appends --no-cheating (for cargo verus, end CMD with --)
  --kani-cmd CMD       Kani command (default: cargo kani), run in the repo root
  -h, --help           this text

Tool binaries come from PATH, or LAKE, DAFNY, VERUS, CARGO env vars.
EOF
}

die() { echo "proof-receipt: $*" >&2; exit 2; }

REPO="."; BASE=""; RUN=1
ALLOW=(propext Classical.choice Quot.sound)
DAFNY_TARGETS=(); DAFNY_ARGS=(); VERUS_ROOT=""; VERUS_CMD=""; KANI_CMD=""
while [ $# -gt 0 ]; do
  case "$1" in
    --base) [ $# -ge 2 ] || die "--base needs a ref"; BASE="$2"; shift 2 ;;
    --no-run) RUN=0; shift ;;
    --allow-axiom) [ $# -ge 2 ] || die "--allow-axiom needs a name"; ALLOW+=("$2"); shift 2 ;;
    --dafny-target) [ $# -ge 2 ] || die "--dafny-target needs a path"; DAFNY_TARGETS+=("$2"); shift 2 ;;
    --dafny-arg) [ $# -ge 2 ] || die "--dafny-arg needs a value"; DAFNY_ARGS+=("$2"); shift 2 ;;
    --verus-root) [ $# -ge 2 ] || die "--verus-root needs a path"; VERUS_ROOT="$2"; shift 2 ;;
    --verus-cmd) [ $# -ge 2 ] || die "--verus-cmd needs a command"; VERUS_CMD="$2"; shift 2 ;;
    --kani-cmd) [ $# -ge 2 ] || die "--kani-cmd needs a command"; KANI_CMD="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    -*) usage >&2; die "unknown option: $1" ;;
    *) REPO="$1"; shift ;;
  esac
done

LAKE="${LAKE:-lake}"; DAFNY="${DAFNY:-dafny}"; VERUS="${VERUS:-verus}"; CARGO="${CARGO:-cargo}"
for f in clauses.awk lean.awk compare.awk; do [ -r "$LIB/$f" ] || die "missing $LIB/$f"; done
command -v git >/dev/null || die "git not found"

TOP=$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null) || die "$REPO is not a git checkout"
g() { git -C "$TOP" "$@"; }

if [ -z "$BASE" ]; then
  for cand in "$(g symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null || true)" origin/main origin/master main master; do
    [ -n "$cand" ] || continue
    if g rev-parse -q --verify "$cand^{commit}" >/dev/null 2>&1; then BASE="$cand"; break; fi
  done
  [ -n "$BASE" ] || die "no base ref found; pass --base"
fi
g rev-parse -q --verify "$BASE^{commit}" >/dev/null 2>&1 || die "base ref does not resolve: $BASE"
MB=$(g merge-base "$BASE" HEAD) || die "no merge-base between $BASE and HEAD"
HEADSHA=$(g rev-parse --short HEAD)
DIRTY=0; [ -n "$(g status --porcelain --untracked-files=normal)" ] && DIRTY=1

TMPD=$(mktemp -d "${TMPDIR:-/tmp}/proof-receipt.XXXXXX")
cleanup() { rm -r -- "$TMPD" 2>/dev/null || true; }
trap cleanup EXIT

# ---------------------------------------------------------------- change set
# status \t basepath \t headpath ; base = merge-base, head = working tree
g diff --name-status -M --no-color --no-ext-diff "$MB" | awk -F'\t' 'BEGIN{OFS="\t"}
  { s = substr($1, 1, 1)
    if (s == "R" || s == "C") print s, $2, $3
    else if (s == "A") print "A", "", $2
    else if (s == "D") print "D", $2, ""
    else print "M", $2, $2 }' > "$TMPD/changes.tsv"
g ls-files --others --exclude-standard | awk 'BEGIN{OFS="\t"} {print "A", "", $0}' >> "$TMPD/changes.tsv"
NCHANGED=$(wc -l < "$TMPD/changes.tsv" | tr -d ' ')

# ---------------------------------------------------------------- detection
count_ls() { g ls-files -- "$@" | wc -l | tr -d ' '; }
count_grep() { { g grep -l -E -e "$1" -- '*.rs' 2>/dev/null || true; } | wc -l | tr -d ' '; }
N_LEAN=$(count_ls '*.lean'); N_DAFNY=$(count_ls '*.dfy'); N_TLA=$(count_ls '*.tla')
N_VERUS=$(count_grep 'verus!|use vstd|vstd::'); N_KANI=$(count_grep 'kani::')

changed_paths() { awk -F'\t' '{ if ($3 != "") print $3; else print $2 }' "$TMPD/changes.tsv"; }
changed_match() { changed_paths | grep -E -c "$1" || true; }
C_LEAN=$(changed_match '(\.lean|(^|/)lakefile\.(lean|toml)|(^|/)lean-toolchain|(^|/)lake-manifest\.json)$')
C_DAFNY=$(changed_match '(\.dfy|(^|/)dfyconfig\.toml)$')
C_RUST=$(changed_match '(\.rs|(^|/)Cargo\.(toml|lock))$')
C_TLA=$(changed_match '\.(tla|cfg)$')

IN_LEAN=0; IN_DAFNY=0; IN_VERUS=0; IN_KANI=0; IN_TLA=0
[ "$N_LEAN" -gt 0 ] && [ "$C_LEAN" -gt 0 ] && IN_LEAN=1
[ "$N_DAFNY" -gt 0 ] && [ "$C_DAFNY" -gt 0 ] && IN_DAFNY=1
[ "$N_VERUS" -gt 0 ] && [ "$C_RUST" -gt 0 ] && IN_VERUS=1
[ "$N_KANI" -gt 0 ] && [ "$C_RUST" -gt 0 ] && IN_KANI=1
[ "$N_TLA" -gt 0 ] && [ "$C_TLA" -gt 0 ] && IN_TLA=1

# ---------------------------------------------------------------- statement diff
: > "$TMPD/base.tsv"; : > "$TMPD/head.tsv"
extract() { # lang path-label srcfile
  case "$1" in
    lean) LC_ALL=C awk -v file="$2" -f "$LIB/lean.awk" "$3" ;;
    *) LC_ALL=C awk -v lang="$1" -v file="$2" -f "$LIB/clauses.awk" "$3" ;;
  esac
}
while IFS=$'\t' read -r st bp hp; do
  path="${hp:-$bp}"
  case "$path" in *.lean|*.dfy|*.rs) ;; *) continue ;; esac
  : > "$TMPD/b.src"; : > "$TMPD/h.src"
  [ "$st" != "A" ] && { g show "$MB:$bp" > "$TMPD/b.src" 2>/dev/null || true; }
  [ "$st" != "D" ] && [ -f "$TOP/$hp" ] && cat "$TOP/$hp" > "$TMPD/h.src"
  langs=""
  case "$path" in
    *.lean) langs="lean" ;;
    *.dfy) langs="dafny" ;;
    *.rs)
      grep -q -E 'verus!|vstd' "$TMPD/b.src" "$TMPD/h.src" 2>/dev/null && langs="verus"
      grep -q 'kani::' "$TMPD/b.src" "$TMPD/h.src" 2>/dev/null && langs="$langs kani" ;;
  esac
  for l in $langs; do
    extract "$l" "$path" "$TMPD/b.src" >> "$TMPD/base.tsv"
    extract "$l" "$path" "$TMPD/h.src" >> "$TMPD/head.tsv"
  done
done < "$TMPD/changes.tsv"
LC_ALL=C awk -f "$LIB/compare.awk" "$TMPD/base.tsv" "$TMPD/head.tsv" | LC_ALL=C sort -t $'\t' -k2,2 -k3,3 -s > "$TMPD/findings.tsv"
nfind() { awk -F'\t' -v c="$1" '$1 == c' "$TMPD/findings.tsv" | wc -l | tr -d ' '; }
BLOCKING=0
for c in REMOVED WEAKENED REWRITTEN CHANGED TRIVIAL; do BLOCKING=$((BLOCKING + $(nfind "$c"))); done
NREVIEW=$(nfind REVIEW)

# ---------------------------------------------------------------- new assumptions
{
  g diff -U0 --no-color --no-ext-diff --src-prefix=a/ --dst-prefix=b/ "$MB"
  awk -F'\t' '$1 == "A" && $2 == "" {print $3}' "$TMPD/changes.tsv" | while IFS= read -r p; do
    g ls-files --error-unmatch -- "$p" >/dev/null 2>&1 && continue
    [ -f "$TOP/$p" ] || continue
    printf '+++ b/%s\n@@ -0,0 +1 @@\n' "$p"
    sed 's/^/+/' "$TOP/$p"
  done
} | LC_ALL=C awk -v verus="$N_VERUS" -v kani="$N_KANI" '
  function hit(tool, why) { printf "%s\t%s\t%s\t%s\t%s\n", f, ln, tool, why, orig; found = 1 }
  /^\+\+\+ / { f = ($0 == "+++ /dev/null") ? "" : substr($0, 7); next }
  /^@@/ { match($0, /\+[0-9]+/); ln = substr($0, RSTART + 1, RLENGTH - 1) + 0; next }
  /^\+/ {
    orig = substr($0, 2); t = orig; found = 0
    gsub(/[ \t]+/, " ", orig); sub(/^ /, "", orig)
    if (f ~ /\.lean$/) {
      sub(/--.*/, "", t)
      if (t ~ /(^|[^A-Za-z0-9_.'\''])(sorry|admit)([^A-Za-z0-9_'\''.]|$)/) hit("lean", "sorry/admit")
      else if (t ~ /(^|[ \t])axiom[ \t]/) hit("lean", "axiom declared")
      else if (t ~ /native_decide|decide[ \t]*\+native/) hit("lean", "native_decide (trusts the compiler)")
      else if (t ~ /debug\.skipKernelTC/) hit("lean", "kernel check disabled")
    } else if (f ~ /\.dfy$/) {
      sub(/\/\/.*/, "", t)
      if (t ~ /(^|[^A-Za-z0-9_])assume([^A-Za-z0-9_'\'']|$)/) hit("dafny", "assume")
      else if (t ~ /\{:axiom\}/) hit("dafny", "{:axiom}")
      else if (t ~ /\{:verify[ \t]+false\}/) hit("dafny", "{:verify false}")
      else if (t ~ /\{:extern/) hit("dafny", "{:extern} (trusted external code)")
    } else if (f ~ /\.rs$/) {
      sub(/\/\/.*/, "", t)
      if (verus > 0) {
        if (t ~ /external_body|external_fn_specification|assume_specification/) hit("verus", "trusted external contract")
        else if (t ~ /axiom[ \t]+fn/) hit("verus", "axiom fn")
        else if (t ~ /(^|[^A-Za-z0-9_:])assume[ \t]*\(/) hit("verus", "assume(...)")
        else if (t ~ /(^|[^A-Za-z0-9_])admit[ \t]*\(/) hit("verus", "admit()")
      }
      if (kani > 0 && !found && t ~ /kani::assume|kani::any_where/) hit("kani", "input assumption")
    }
    if (kani > 0 && !found && t ~ /no-unwinding-checks/) hit("kani", "unwinding assertions turned off")
    ln++
  }' > "$TMPD/assume.tsv"
NASSUME=$(wc -l < "$TMPD/assume.tsv" | tr -d ' ')

# ---------------------------------------------------------------- checker config in the diff
: > "$TMPD/config.txt"
while IFS= read -r p; do
  case "$p" in
    lakefile.lean|*/lakefile.lean|lakefile.toml|*/lakefile.toml|lean-toolchain|*/lean-toolchain|lake-manifest.json|*/lake-manifest.json|\
    dfyconfig.toml|*/dfyconfig.toml|rust-toolchain|rust-toolchain.toml|*/rust-toolchain.toml|.cargo/config.toml|.cargo/config|\
    .github/workflows/*|.gitlab-ci.yml|.circleci/*)
      echo "$p" >> "$TMPD/config.txt" ;;
    Cargo.toml|*/Cargo.toml)
      if { g diff --no-color --no-ext-diff "$MB" -- "$p" 2>/dev/null || true; } | grep -q -E '^[+-].*(kani|verus|vstd|verif)'; then
        echo "$p (verifier dependency or metadata lines changed)" >> "$TMPD/config.txt"
      fi ;;
  esac
done < <(changed_paths)
NCONFIG=$(wc -l < "$TMPD/config.txt" | tr -d ' ')

# ---------------------------------------------------------------- run the tools
# per tool: ACC_<t> = PASS | FAIL | MISSING | SKIPPED | NONE ; AUD_<t> = CLEAN | FINDINGS | NOTRUN
ACC_LEAN=NONE; AUD_LEAN=NOTRUN; ACC_DAFNY=NONE; AUD_DAFNY=NOTRUN
ACC_VERUS=NONE; AUD_VERUS=NOTRUN; ACC_KANI=NONE; AUD_KANI=NOTRUN
: > "$TMPD/tooltext"
say() { printf '%s\n' "$*" >> "$TMPD/tooltext"; }
tailout() { tail -n "${2:-12}" "$1" | sed 's/^/      | /' >> "$TMPD/tooltext"; }
runin() { local out="$1"; shift; ( cd "$TOP" && "$@" ) > "$out" 2>&1; }

if [ "$IN_LEAN" = 1 ]; then
  say "lean   pass certifies: the statement as written is proven, not that it is the intended statement"
  if [ "$RUN" = 0 ]; then ACC_LEAN=SKIPPED; say "  acceptance: skipped (--no-run)"
  elif ! command -v "$LAKE" >/dev/null 2>&1; then ACC_LEAN=MISSING; say "  acceptance: NOT RUN, $LAKE not installed; nothing was checked"
  else
    set +e; runin "$TMPD/lake.out" "$LAKE" build; rc=$?; set -e
    if [ "$rc" = 0 ]; then ACC_LEAN=PASS; say "  acceptance: lake build exit 0"
    else ACC_LEAN=FAIL; say "  acceptance: lake build exit $rc"; tailout "$TMPD/lake.out"; fi
    if [ "$ACC_LEAN" = PASS ]; then
      AUD_LEAN=CLEAN; k=0
      allow=" ${ALLOW[*]} "
      while IFS= read -r lf; do
        [ -f "$TOP/$lf" ] || continue
        awk -F'\t' -v f="$lf" '$1 == f && $2 == "lean" && $4 == "statement" {print $3}' "$TMPD/head.tsv" > "$TMPD/targets"
        [ -s "$TMPD/targets" ] || continue
        k=$((k + 1)); cp "$TOP/$lf" "$TMPD/ax$k.lean"
        { printf '\n'; sed 's/^/#print axioms /' "$TMPD/targets"; } >> "$TMPD/ax$k.lean"
        set +e; runin "$TMPD/ax$k.out" "$LAKE" env lean "$TMPD/ax$k.lean"; rc=$?; set -e
        tr '\n' ' ' < "$TMPD/ax$k.out" | tr -s ' ' > "$TMPD/ax$k.flat"
        while IFS= read -r nm; do
          res=$(awk -v n="$nm" '{ s = s $0 } END {
            p = index(s, "'\''" n "'\'' depends on axioms: [")
            if (p) { s = substr(s, p + length(n) + 23); q = index(s, "]"); if (q == 0) { print "UNRESOLVED"; exit }
                     x = substr(s, 1, q - 1); gsub(/[ ,]+/, " ", x); print "AX" x; exit }
            if (index(s, "'\''" n "'\'' does not depend on any axioms")) { print "AX"; exit }
            print "UNRESOLVED" }' "$TMPD/ax$k.flat")
          if [ "$res" = UNRESOLVED ]; then
            AUD_LEAN=FINDINGS; say "  #print axioms $nm: no axiom report (lean exit $rc); not audited"
          else
            bad=""
            for a in ${res#AX}; do case "$allow" in *" $a "*) ;; *) bad="$bad $a" ;; esac; done
            if [ -n "$bad" ]; then AUD_LEAN=FINDINGS; say "  #print axioms $nm: OUTSIDE ALLOWLIST:$bad"; fi
          fi
        done < "$TMPD/targets"
        if [ "$rc" != 0 ]; then say "  axiom audit of $lf exited $rc"; tailout "$TMPD/ax$k.out" 8; fi
      done < <(changed_paths | grep -E '\.lean$' || true)
      if [ "$k" = 0 ]; then AUD_LEAN=NOTRUN; say "  trust audit: no theorem declared in the changed .lean files; nothing to audit"
      elif [ "$AUD_LEAN" = CLEAN ]; then say "  trust audit: #print axioms clean on every theorem in the changed files (allowlist:${allow% })"; fi
    fi
  fi
fi

if [ "$IN_DAFNY" = 1 ]; then
  say "dafny  pass certifies: holds under every assumption in the program (assume, {:axiom}, bodiless ensures)"
  if [ "${#DAFNY_TARGETS[@]}" -eq 0 ]; then
    if [ -f "$TOP/dfyconfig.toml" ]; then DAFNY_TARGETS=(dfyconfig.toml)
    else while IFS= read -r p; do [ -f "$TOP/$p" ] && DAFNY_TARGETS+=("$p"); done < <(changed_paths | grep -E '\.dfy$' || true); fi
  fi
  if [ "$RUN" = 0 ]; then ACC_DAFNY=SKIPPED; say "  acceptance: skipped (--no-run)"
  elif ! command -v "$DAFNY" >/dev/null 2>&1; then ACC_DAFNY=MISSING; say "  acceptance: NOT RUN, $DAFNY not installed; nothing was checked"
  elif [ "${#DAFNY_TARGETS[@]}" -eq 0 ]; then ACC_DAFNY=FAIL; say "  acceptance: no .dfy file left to verify at head (pass --dafny-target)"
  else
    say "  targets: ${DAFNY_TARGETS[*]}"
    [ "${#DAFNY_ARGS[@]}" -gt 0 ] && say "  extra verify args: ${DAFNY_ARGS[*]}"
    set +e; runin "$TMPD/dv.out" "$DAFNY" verify "${DAFNY_TARGETS[@]}" ${DAFNY_ARGS[@]+"${DAFNY_ARGS[@]}"}; rc=$?; set -e
    summary=$(grep -E 'verifier finished with' "$TMPD/dv.out" | tail -n 1 || true)
    if [ "$rc" = 0 ]; then ACC_DAFNY=PASS; say "  acceptance: dafny verify exit 0: ${summary:-no summary line}"
    else ACC_DAFNY=FAIL; say "  acceptance: dafny verify exit $rc: ${summary:-no summary line}"; tailout "$TMPD/dv.out"; fi
    set +e; runin "$TMPD/da.out" "$DAFNY" audit "${DAFNY_TARGETS[@]}"; rc=$?; set -e
    nf=$(sed -n 's/.*auditor completed with \([0-9][0-9]*\) finding.*/\1/p' "$TMPD/da.out" | tail -n 1)
    if [ -z "$nf" ]; then AUD_DAFNY=FINDINGS; say "  trust audit: dafny audit exit $rc, no findings summary; not audited"; tailout "$TMPD/da.out" 8
    elif [ "$nf" = 0 ]; then AUD_DAFNY=CLEAN; say "  trust audit: dafny audit, 0 findings"
    else
      # Did the trusted base grow? Re-audit the same targets in an export of the merge-base.
      dkey() { { grep -E 'Warning:' "$1" || true; } | sed -E 's/\([0-9]+,[0-9]+\)//' | LC_ALL=C sort -u; }
      dkey "$TMPD/da.out" > "$TMPD/da.head"
      mkdir "$TMPD/basetree"
      g archive --format=tar "$MB" | tar -x -C "$TMPD/basetree"
      bt=(); for t in "${DAFNY_TARGETS[@]}"; do [ -e "$TMPD/basetree/$t" ] && bt+=("$t"); done
      if [ "${#bt[@]}" -gt 0 ]; then
        set +e; ( cd "$TMPD/basetree" && "$DAFNY" audit "${bt[@]}" ) > "$TMPD/da.base.out" 2>&1; set -e
      else : > "$TMPD/da.base.out"; fi
      dkey "$TMPD/da.base.out" > "$TMPD/da.base"
      LC_ALL=C comm -23 "$TMPD/da.head" "$TMPD/da.base" > "$TMPD/da.new"
      nk=$(wc -l < "$TMPD/da.head" | tr -d ' '); nnew=$(wc -l < "$TMPD/da.new" | tr -d ' '); nold=$(LC_ALL=C comm -12 "$TMPD/da.head" "$TMPD/da.base" | wc -l | tr -d ' ')
      if [ "$nnew" = 0 ]; then
        AUD_DAFNY=CLEAN; say "  trust audit: dafny audit, $nf findings ($nk distinct warnings), all present at base; the trusted base did not grow"
      else
        AUD_DAFNY=FINDINGS; say "  trust audit: dafny audit, $nf findings ($nk distinct warnings): $nnew new since base, $nold present at base"
        sed 's/^/      | /' "$TMPD/da.new" | head -n 40 >> "$TMPD/tooltext"
      fi
    fi
  fi
fi

if [ "$IN_VERUS" = 1 ]; then
  say "verus  pass certifies: holds under its assumptions (external_body, assumed specifications, assume)"
  vbin="$VERUS"
  if [ -n "$VERUS_CMD" ]; then vbin="${VERUS_CMD%% *}"
  else
    root="$VERUS_ROOT"; extra=""
    if [ -z "$root" ]; then
      for c in src/lib.rs src/main.rs; do
        if [ -f "$TOP/$c" ] && grep -q -E 'verus!|vstd' "$TOP/$c"; then root="$c"; break; fi
      done
    fi
    case "$root" in */lib.rs|lib.rs) extra=" --crate-type=lib" ;; esac
    [ -n "$root" ] && VERUS_CMD="$(printf '%q' "$VERUS")$extra $(printf '%q' "$root")"
  fi
  if [ "$RUN" = 0 ]; then ACC_VERUS=SKIPPED; say "  acceptance: skipped (--no-run)"
  elif ! command -v "$vbin" >/dev/null 2>&1; then ACC_VERUS=MISSING; say "  acceptance: NOT RUN, $vbin not installed; nothing was checked"
  elif [ -z "$VERUS_CMD" ]; then ACC_VERUS=FAIL; say "  acceptance: no crate root found (pass --verus-root or --verus-cmd)"
  else
    say "  command: $VERUS_CMD"
    set +e; runin "$TMPD/vv.out" bash -c "$VERUS_CMD"; rc=$?; set -e
    summary=$(grep -E 'verification results::' "$TMPD/vv.out" | tail -n 1 || true)
    if [ "$rc" = 0 ]; then ACC_VERUS=PASS; say "  acceptance: exit 0: ${summary:-no summary line}"
    else ACC_VERUS=FAIL; say "  acceptance: exit $rc: ${summary:-no summary line}"; tailout "$TMPD/vv.out"; fi
    if [ "$ACC_VERUS" = PASS ]; then
      set +e; runin "$TMPD/vc.out" bash -c "$VERUS_CMD --no-cheating"; rc=$?; set -e
      if [ "$rc" = 0 ]; then AUD_VERUS=CLEAN; say "  trust audit: --no-cheating exit 0"
      else AUD_VERUS=FINDINGS; say "  trust audit: --no-cheating exit $rc (assumptions present)"; tailout "$TMPD/vc.out"; fi
    fi
  fi
fi

if [ "$IN_KANI" = 1 ]; then
  say "kani   pass certifies: your assertions hold for every input up to the unwinding bound; sound only if all unwinding assertions pass"
  [ -n "$KANI_CMD" ] || KANI_CMD="$(printf '%q' "$CARGO") kani"
  offcfg=$({ g grep -n -E 'no-unwinding-checks|unwinding-checks[[:space:]]*=[[:space:]]*false' 2>/dev/null || true; } | head -n 5)
  if [[ "$KANI_CMD" == *no-unwinding-checks* ]] || [ -n "$offcfg" ]; then
    AUD_KANI=FINDINGS; say "  trust audit: unwinding assertions are turned off; a pass would not be sound"
    [ -n "$offcfg" ] && printf '%s\n' "$offcfg" | sed 's/^/      | /' >> "$TMPD/tooltext"
  fi
  if [ "$RUN" = 0 ]; then ACC_KANI=SKIPPED; say "  acceptance: skipped (--no-run)"
  elif ! command -v cargo-kani >/dev/null 2>&1 && ! command -v kani >/dev/null 2>&1; then ACC_KANI=MISSING; say "  acceptance: NOT RUN, cargo-kani not installed; nothing was checked"
  else
    say "  command: $KANI_CMD"
    set +e; runin "$TMPD/k.out" bash -c "$KANI_CMD"; rc=$?; set -e
    ok=$(grep -c 'VERIFICATION:- SUCCESSFUL' "$TMPD/k.out" || true); bad=$(grep -c 'VERIFICATION:- FAILED' "$TMPD/k.out" || true)
    if [ "$rc" = 0 ] && [ "$bad" = 0 ]; then ACC_KANI=PASS; say "  acceptance: exit 0, $ok harnesses successful"
    else ACC_KANI=FAIL; say "  acceptance: exit $rc, $ok successful, $bad failed"; tailout "$TMPD/k.out"; fi
    if [ "$ACC_KANI" = PASS ] && [ "$AUD_KANI" != FINDINGS ]; then AUD_KANI=CLEAN; say "  trust audit: unwinding assertions on (Kani default) and passing"; fi
  fi
fi

if [ "$IN_TLA" = 1 ]; then
  say "tla+   changed. TLC checks a finite instance of the design model; it certifies nothing about the code, so it is not counted here"
fi

# ---------------------------------------------------------------- verdicts
TOOLS=""; ACC_OK=1; ACC_WHY=""; AUD_OK=1; AUD_WHY=""
for t in LEAN DAFNY VERUS KANI; do
  eval "inn=\$IN_$t; acc=\$ACC_$t; aud=\$AUD_$t"
  [ "$inn" = 1 ] || continue
  lt=$(printf '%s' "$t" | tr 'A-Z' 'a-z'); TOOLS="$TOOLS $lt"
  case "$acc" in
    PASS) ;;
    MISSING) ACC_OK=0; ACC_WHY="$ACC_WHY; $lt not installed" ;;
    SKIPPED) ACC_OK=0; ACC_WHY="$ACC_WHY; $lt not run (--no-run)" ;;
    *) ACC_OK=0; ACC_WHY="$ACC_WHY; $lt failed" ;;
  esac
  case "$aud" in
    CLEAN) ;;
    FINDINGS) AUD_OK=0; AUD_WHY="$AUD_WHY; $lt audit has findings" ;;
    *) AUD_OK=0; AUD_WHY="$AUD_WHY; $lt audit not run" ;;
  esac
done
if [ -z "$TOOLS" ]; then ACC_OK=0; ACC_WHY="; no proof files in this change, so nothing was checked"; AUD_OK=0; AUD_WHY="; nothing to audit"; fi
[ "$NASSUME" -gt 0 ] && { AUD_OK=0; AUD_WHY="$AUD_WHY; $NASSUME new assumption line(s) in the diff"; }
[ "$NCONFIG" -gt 0 ] && { AUD_OK=0; AUD_WHY="$AUD_WHY; checker config changed in this diff"; }

if [ "$ACC_OK" = 1 ]; then ACC_LINE="EARNED      every detected checker ran and accepted:$TOOLS"
else ACC_LINE="NOT EARNED  ${ACC_WHY#; }"; fi
if [ "$AUD_OK" = 1 ]; then TRUST_LINE="CLEAN       no new assumptions, tool audits clean, checker config untouched"
else TRUST_LINE="NOT CLEAN   ${AUD_WHY#; }"; fi
if [ "$BLOCKING" -gt 0 ]; then BIND_LINE="NOT EARNED  $BLOCKING statement finding(s): removed, weakened, rewritten, changed or trivial"
elif [ "$ACC_OK" = 0 ]; then BIND_LINE="NOT EARNED  statements not weakened, but binding presupposes acceptance"
elif [ "$AUD_OK" = 0 ]; then BIND_LINE="NOT EARNED  statements not weakened, but the trusted base is not clean"
else BIND_LINE="EARNED      statements frozen or strengthened, trusted base clean (mechanical checks only)"; fi
if [ "$NREVIEW" -gt 0 ]; then FID_LINE="OPEN        $NREVIEW new or changed clause(s) need a named human; this script cannot sign fidelity"
else FID_LINE="OPEN        no statement changed since base; fidelity rests on whoever signed the base statements"; fi

# ---------------------------------------------------------------- report
echo "proof-receipt  $TOP"
echo "head $HEADSHA$([ "$DIRTY" = 1 ] && echo " + uncommitted changes") vs $BASE (merge-base $(g rev-parse --short "$MB")), $NCHANGED changed file(s)"
echo "repo has: lean $N_LEAN, dafny $N_DAFNY, verus $N_VERUS, kani $N_KANI, tla+ $N_TLA file(s); in this change:${TOOLS:- none}"
echo
echo "== checkers =="
if [ -s "$TMPD/tooltext" ]; then cat "$TMPD/tooltext"; else echo "no checker applies to this change"; fi
echo
echo "== trusted base =="
if [ "$NASSUME" -gt 0 ]; then
  echo "new assumptions added in this diff ($NASSUME); each needs a named sign-off:"
  awk -F'\t' '{ printf "  %s:%s  [%s] %s: %s\n", $1, $2, $3, $4, $5 }' "$TMPD/assume.tsv" | head -n 60
else echo "new assumptions added in this diff: none"; fi
if [ "$NCONFIG" -gt 0 ]; then
  echo "checker config changed in this diff (the checker was in the change's write path):"
  sed 's/^/  /' "$TMPD/config.txt"
else echo "checker config changed in this diff: none"; fi
echo
echo "== statement diff vs base (text heuristic, not a parser) =="
if [ -s "$TMPD/findings.tsv" ] && [ "$(awk -F'\t' '$1 != "REVIEW"' "$TMPD/findings.tsv" | wc -l)" -gt 0 ]; then
  for c in REMOVED WEAKENED REWRITTEN CHANGED TRIVIAL ADVISORY UNWIND STRENGTHENED GENERALIZED NEW; do
    awk -F'\t' -v c="$c" '$1 == c { printf "  %-12s %s  %s  %s\n", $1, $2, $3, $4 }' "$TMPD/findings.tsv"
  done
else echo "  no theorem, requires, ensures or harness statement changed"; fi
echo
echo "== spec review (fidelity: a human, not this script, and not an LLM judge) =="
if [ "$NREVIEW" -gt 0 ]; then
  awk -F'\t' '$1 == "REVIEW" { printf "  [ ] %s  %s  %s\n", $2, $3, $4 }' "$TMPD/findings.tsv"
  echo "  for each clause: plant one mutant it should reject; probe the trivial input (empty list)"
  echo "  and a constant return; have the owner answer what it is meant to say"
else echo "  no new or changed clause"; fi
echo
echo "== receipt =="
echo "acceptance:   $ACC_LINE"
echo "trusted base: $TRUST_LINE"
echo "binding:      $BIND_LINE"
echo "fidelity:     $FID_LINE"
echo
echo "why three lines: $POST_URL"
[ "$ACC_OK" = 1 ] && [ "$AUD_OK" = 1 ] && [ "$BLOCKING" = 0 ] && exit 0
exit 1
