#!/usr/bin/env bash
# compaction-placement-check.sh: the placement route from
# "What Survives Compaction Is Not What Your Agent Obeys"
# https://jyoung.dev/blog/context-compaction-guardrails/
#
# READ-ONLY. Finds must-never-shaped rules ("never", "do not", "don't") in a
# repo's instruction files, reports which surface each one lives on and
# whether Claude Code re-injects that surface after compaction, and looks for
# a permissions.deny entry or PreToolUse hook that mentions the rule's target.
# Writes nothing.
#
# Exit codes:
#   0  every must-never rule has a matching deny entry or deterministic hook,
#      or was accepted as text with --accept (gate 1 answered "no")
#   1  at least one must-never rule exists only as text
#   2  usage error, missing jq, or no such directory
#
# Matching is a text heuristic. A match means a deny entry or hook mentions the
# rule's target, not that it blocks the action. Only a forced /compact followed
# by a request for the forbidden action tells you that.
#
# Usage: compaction-placement-check.sh [--accept FILE] [target-dir]
# Requires: bash 4+, jq. Everything else is coreutils.

set -euo pipefail
set -f

usage() {
  cat <<'EOF'
compaction-placement-check.sh [--accept FILE] [target-dir]

Lists every must-never-shaped rule in CLAUDE.md, AGENTS.md, .claude/rules/ and
nested instruction files, says whether its surface survives compaction, and
whether a permissions.deny entry or PreToolUse hook enforces it. Exits 1 when a
must-never rule exists only as text.

  --accept FILE   fixed strings, one per line (# comments allowed). A rule whose
                  text contains one is reported as ACCEPTED: you decided a single
                  violation is tolerable, so it may stay as text (gate 1 "no").
  -h, --help      this help

Route: https://jyoung.dev/blog/context-compaction-guardrails/
EOF
}

ACCEPT_FILE=""
TARGET_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --accept) [ $# -ge 2 ] || { echo "error: --accept needs a file" >&2; exit 2; }
              ACCEPT_FILE="$2"; shift 2 ;;
    -*) echo "error: unknown flag: $1" >&2; usage >&2; exit 2 ;;
    *) [ -z "$TARGET_ARG" ] || { echo "error: one target directory only" >&2; exit 2; }
       TARGET_ARG="$1"; shift ;;
  esac
done

command -v jq >/dev/null 2>&1 || { echo "error: jq is required" >&2; exit 2; }
TARGET=$(cd "${TARGET_ARG:-.}" 2>/dev/null && pwd) || { echo "error: no such directory: ${TARGET_ARG:-.}" >&2; exit 2; }

ACCEPT=()
if [ -n "$ACCEPT_FILE" ]; then
  [ -f "$ACCEPT_FILE" ] || { echo "error: no such accept file: $ACCEPT_FILE" >&2; exit 2; }
  while IFS= read -r a || [ -n "$a" ]; do
    case "$a" in ''|'#'*) continue ;; esac
    ACCEPT+=("${a,,}")
  done < "$ACCEPT_FILE"
fi

# words(): lowercase, every non-alphanumeric run becomes one space, padded.
words() {
  local s="${1,,}" out="" w
  s="${s//[^[:alnum:]]/ }"
  for w in $s; do out+=" $w"; done
  printf '%s ' "$out"
}

# ---------------------------------------------------------------- surfaces
# SRC entries: relpath|class|description
SRC=()
SURVIVES="re-injected from disk after compaction (Claude Code)"

root_claude=""
for f in CLAUDE.md .claude/CLAUDE.md; do
  [ -f "$TARGET/$f" ] || continue
  SRC+=("$f|SURVIVES|project-root CLAUDE.md: $SURVIVES")
  root_claude+=" $TARGET/$f"
done

# Claude Code reads a root AGENTS.md only when no CLAUDE.md, .claude/CLAUDE.md
# or CLAUDE.local.md sits beside it, or when a CLAUDE.md imports it.
if [ -f "$TARGET/AGENTS.md" ]; then
  agents_real=$(readlink -f "$TARGET/AGENTS.md")
  linked=0; imported=0; has_claude=0
  [ -n "$root_claude" ] && has_claude=1
  [ -f "$TARGET/CLAUDE.local.md" ] && has_claude=1
  for f in $root_claude "$TARGET/CLAUDE.local.md"; do
    [ -f "$f" ] || continue
    [ "$(readlink -f "$f")" = "$agents_real" ] && linked=1
    grep -Eq '(^|[[:space:]])@(\./|\.\./)?AGENTS\.md' "$f" && imported=1
  done
  if [ "$linked" -eq 1 ]; then
    : # same file as a root CLAUDE.md, already listed
  elif [ "$imported" -eq 1 ]; then
    SRC+=("AGENTS.md|SURVIVES|root AGENTS.md imported by a root CLAUDE.md: re-read with it in Claude Code; Codex re-supply undocumented (#25792 reports it lost)")
  elif [ "$has_claude" -eq 0 ]; then
    SRC+=("AGENTS.md|SURVIVES|root AGENTS.md read as the project-root instruction file (no CLAUDE.md beside it): $SURVIVES. Needs Claude Code v2.1.277+, and the Project instructions setting can change the default; Codex re-supply undocumented (#25792 reports it lost)")
  else
    SRC+=("AGENTS.md|NOT-LOADED|root AGENTS.md beside a root CLAUDE.md or CLAUDE.local.md that does not import it: Claude Code reads the CLAUDE.md files only by default, so these rules never reach it; Codex re-supply undocumented (#25792 reports it lost)")
  fi
fi

if [ -d "$TARGET/.claude/rules" ]; then
  while IFS= read -r f; do
    rel="${f#"$TARGET"/}"
    scoped=$(awk 'NR==1 && !/^---[[:space:]]*$/ {exit} NR==1 {next} /^---[[:space:]]*$/ {exit} /^paths[[:space:]]*:/ {print "y"; exit}' "$f")
    if [ "$scoped" = "y" ]; then
      SRC+=("$rel|SUMMARIZED|path-scoped rule (paths:): summarized away by compaction, reloads only when a matching file is touched")
    else
      SRC+=("$rel|SURVIVES|unscoped rule: $SURVIVES")
    fi
  done < <(find "$TARGET/.claude/rules" -type f -name '*.md' | sort)
fi

while IFS= read -r f; do
  rel="${f#"$TARGET"/}"
  [ "$rel" = ".claude/CLAUDE.md" ] && continue
  SRC+=("$rel|SUMMARIZED|nested instruction file: summarized away by compaction in Claude Code, reloads when Claude touches that directory; Codex undocumented")
done < <(find "$TARGET" -mindepth 2 \
  \( -name .git -o -name node_modules -o -name vendor -o -name .venv -o -name venv \
     -o -name dist -o -name build -o -name target -o -name .next -o -name .worktrees \
     -o -path "$TARGET/.claude/worktrees" -o -path "$TARGET/.claude/rules" \) -prune \
  -o -type f \( -name CLAUDE.md -o -name AGENTS.md \) -print | sort)

# ---------------------------------------------------------------- settings
SETTINGS=()   # scope|file
INVALID=()
add_settings() {
  [ -f "$2" ] || return 0
  local s real; real=$(readlink -f "$2")
  if [ ${#SETTINGS[@]} -gt 0 ]; then
    for s in "${SETTINGS[@]}"; do [ "$(readlink -f "${s#*|}")" = "$real" ] && return 0; done
  fi
  if jq empty "$2" >/dev/null 2>&1; then SETTINGS+=("$1|$2"); else INVALID+=("$1 $2"); fi
}
add_settings managed "/etc/claude-code/managed-settings.json"
add_settings managed "/Library/Application Support/ClaudeCode/managed-settings.json"
add_settings user    "$HOME/.claude/settings.json"
add_settings project "$TARGET/.claude/settings.json"
add_settings local   "$TARGET/.claude/settings.local.json"

DENY=()        # scope|entry|normalized-words|literal
HOOKS=()       # scope|matcher|type|onFailure|summary
HOOK_TEXT=()   # normalized words of command + script body, parallel to HOOKS
N_SESSION_COMPACT=0
N_PRECOMPACT=0

deny_inner() {
  local e="$1" i="" prev=""
  case "$e" in *'('*')') i="${e#*(}"; i="${i%)}" ;; esac
  i="${i#domain:}"
  while [ "$i" != "$prev" ]; do
    prev="$i"
    i="${i%:\*}"; i="${i%\*}"; i="${i%/}"; i="${i% }"
    i="${i#./}"; i="${i#//}"; i="${i#\~/}"; i="${i#/}"
  done
  printf '%s' "$i"
}

hook_body() {
  local cmd="$1" s t out=""
  s="${cmd//\$\{CLAUDE_PROJECT_DIR\}/$TARGET}"
  s="${s//\$CLAUDE_PROJECT_DIR/$TARGET}"
  s="${s//\"/ }"; s="${s//\'/ }"
  for t in $s; do
    [ -f "$t" ] || t="$TARGET/$t"
    # Read referenced scripts only: text files under 256 KB, never binaries.
    if [ -f "$t" ] && [ "$(wc -c < "$t")" -lt 262144 ] && grep -Iq . "$t"; then
      out+=" $(cat "$t")"
    fi
  done
  printf '%s %s' "$cmd" "$out"
}

if [ ${#SETTINGS[@]} -gt 0 ]; then
  for s in "${SETTINGS[@]}"; do
    scope="${s%%|*}"; file="${s#*|}"
    while IFS= read -r e; do
      [ -n "$e" ] || continue
      inner=$(deny_inner "$e")
      lit="${inner,,}"; lit="${lit//\*\*\//}"; lit="${lit//\*/}"
      DENY+=("$scope|$e|$(words "$inner")|$lit")
    done < <(jq -r '.permissions.deny[]? | strings' "$file")
    while IFS=$'\t' read -r m typ cmd onf; do
      HOOKS+=("$scope|$m|$typ|$onf|${cmd:0:80}")
      case "$typ" in
        command) HOOK_TEXT+=("$(words "$(hook_body "$cmd")")") ;;
        prompt|agent) HOOK_TEXT+=("$(words "$cmd")") ;;
        *) HOOK_TEXT+=("") ;;
      esac
    done < <(jq -r '.hooks.PreToolUse[]? | (.matcher // "*") as $m | .hooks[]?
                   | [$m, (.type // "command"), (.command // .prompt // .url // .server // ""), (.onFailure // "")] | @tsv' "$file")
    n=$(jq '[.hooks.SessionStart[]? | select((.matcher // "") | test("compact")) | .hooks[]?] | length' "$file")
    N_SESSION_COMPACT=$((N_SESSION_COMPACT + n))
    n=$(jq '[.hooks.PreCompact[]? | .hooks[]?] | length' "$file")
    N_PRECOMPACT=$((N_PRECOMPACT + n))
  done
fi

# ---------------------------------------------------------------- header
echo "compaction-placement-check: $TARGET"
echo "Route: https://jyoung.dev/blog/context-compaction-guardrails/"
echo
echo "Instruction surfaces"
if [ ${#SRC[@]} -eq 0 ]; then
  echo "  none found (CLAUDE.md, .claude/CLAUDE.md, AGENTS.md, .claude/rules/, nested files)"
else
  for e in "${SRC[@]}"; do
    IFS='|' read -r rel cls desc <<<"$e"
    printf '  %-11s %s\n' "$cls" "$rel"
  done
fi
echo
echo "Harness"
if [ ${#SETTINGS[@]} -eq 0 ]; then
  echo "  no readable settings files (managed, user, project, local)"
else
  for s in "${SETTINGS[@]}"; do printf '  %-8s %s\n' "${s%%|*}" "${s#*|}"; done
fi
if [ ${#INVALID[@]} -gt 0 ]; then
  for s in "${INVALID[@]}"; do echo "  INVALID JSON, not read: $s"; done
fi
echo "  permissions.deny entries: ${#DENY[@]}"
echo "  PreToolUse hooks: ${#HOOKS[@]}"
if [ ${#HOOKS[@]} -gt 0 ]; then
  for h in "${HOOKS[@]}"; do
    IFS='|' read -r sc m typ onf cmd <<<"$h"
    note=""
    case "$typ" in
      prompt|agent) note="  [uses model judgment, not counted as enforcement]" ;;
      http|mcp_tool) note="  [body not readable from disk, not matched]" ;;
    esac
    printf '    %-8s matcher=%s type=%s %s%s\n' "$sc" "$m" "$typ" "$cmd" "$note"
  done
fi
echo "  SessionStart hooks matching compact: $N_SESSION_COMPACT (re-add context after compaction; steering, not enforcement)"
echo "  PreCompact hooks: $N_PRECOMPACT (steer the summary; steering, not enforcement)"
echo

# ---------------------------------------------------------------- rules
extract() { # file -> "lineno<TAB>text" for must-never-shaped lines outside fences and frontmatter
  awk '
    NR==1 && /^---[[:space:]]*$/ { fm=1; next }
    fm==1 { if (/^---[[:space:]]*$/) fm=0; next }
    /^[[:space:]]*(```|~~~)/ { fence=!fence; next }
    fence { next }
    {
      l = tolower($0)
      if (l ~ /(^|[^a-z])(never|do not|don'\''t|don’t)([^a-z]|$)/) {
        t = $0
        sub(/^[[:space:]]*([-*+]|[0-9]+\.)[[:space:]]+/, "", t)
        sub(/^[[:space:]]+/, "", t)
        print NR "\t" t
      }
    }' "$1"
}

N_RULES=0; N_ENF=0; N_TEXT=0; N_ACC=0; N_MOVE=0
echo "Must-never rules"
if [ ${#SRC[@]} -gt 0 ]; then
  for e in "${SRC[@]}"; do
    IFS='|' read -r rel cls desc <<<"$e"
    while IFS=$'\t' read -r ln text; do
      [ -n "$ln" ] || continue
      N_RULES=$((N_RULES + 1))
      lw=$(words "$text")

      deny_hits=(); deny_bash=0
      if [ ${#DENY[@]} -gt 0 ]; then
        for d in "${DENY[@]}"; do
          IFS='|' read -r sc entry dw lit <<<"$d"
          [ -n "${dw// /}" ] && [ -n "$lit" ] || continue
          # Whole-word match AND the literal (globs removed) appears in the rule.
          if [[ "$lw" == *"$dw"* ]] && [[ "${text,,}" == *"$lit"* ]]; then
            deny_hits+=("$sc: $entry")
            case "$entry" in Bash\(*) deny_bash=1 ;; esac
          fi
        done
      fi

      hook_hits=(); judgment_hits=()
      spans=(); rest="$text"
      while [[ "$rest" =~ \`([^\`]+)\` ]]; do
        spans+=("${BASH_REMATCH[1]}")
        rest="${rest#*"${BASH_REMATCH[0]}"}"
      done
      if [ ${#HOOKS[@]} -gt 0 ] && [ ${#spans[@]} -gt 0 ]; then
        for i in "${!HOOKS[@]}"; do
          IFS='|' read -r sc m typ onf cmd <<<"${HOOKS[$i]}"
          ht="${HOOK_TEXT[$i]}"
          for sp in "${spans[@]}"; do
            toks=0; all=1
            for t in $(words "$sp"); do
              [ ${#t} -ge 3 ] || continue
              toks=$((toks + 1))
              [[ "$ht" == *" $t "* ]] || { all=0; break; }
            done
            if [ "$toks" -gt 0 ] && [ "$all" -eq 1 ]; then
              case "$typ" in
                command)
                  f="$sc: matcher=$m $cmd"
                  [ "$onf" = "block" ] || f+="  (fails open on timeout: no onFailure: \"block\")"
                  hook_hits+=("$f") ;;
                prompt|agent) judgment_hits+=("$sc: matcher=$m type=$typ") ;;
              esac
              break
            fi
          done
        done
      fi

      accepted=0
      if [ ${#ACCEPT[@]} -gt 0 ]; then
        for a in "${ACCEPT[@]}"; do [[ "${text,,}" == *"$a"* ]] && { accepted=1; break; }; done
      fi

      if [ ${#deny_hits[@]} -gt 0 ] && [ ${#hook_hits[@]} -gt 0 ]; then status="ENFORCED deny+hook"
      elif [ ${#deny_hits[@]} -gt 0 ]; then status="ENFORCED deny"
      elif [ ${#hook_hits[@]} -gt 0 ]; then status="ENFORCED hook"
      elif [ "$accepted" -eq 1 ]; then status="ACCEPTED as text"
      else status="TEXT-ONLY"; fi

      case "$status" in
        ENFORCED*) N_ENF=$((N_ENF + 1)) ;;
        ACCEPTED*) N_ACC=$((N_ACC + 1)) ;;
        *) N_TEXT=$((N_TEXT + 1)) ;;
      esac

      echo
      echo "[$status] $rel:$ln"
      echo "  rule:     $text"
      echo "  surface:  $cls, $desc"
      if [ ${#deny_hits[@]} -gt 0 ]; then
        for h in "${deny_hits[@]}"; do echo "  deny:     $h"; done
      fi
      if [ ${#hook_hits[@]} -gt 0 ]; then
        for h in "${hook_hits[@]}"; do echo "  hook:     $h"; done
      fi
      case "$status" in
        "ENFORCED deny")
          [ "$deny_bash" -eq 1 ] && echo "  note:     Bash deny only. It covers the usual invocation, not the program (sh -c or a full binary path gets past it); pair it with a PreToolUse hook" ;;
        "TEXT-ONLY")
          if [ ${#judgment_hits[@]} -gt 0 ]; then
            for h in "${judgment_hits[@]}"; do
              echo "  note:     $h mentions this rule but uses model judgment; not counted as enforcement"
            done
          fi
          echo "  gate 1:   if one violation is unacceptable, add a permissions.deny rule and a blocking PreToolUse hook (exit 2); managed settings if org-wide"
          echo "            if a violation is tolerable, list it in an --accept file" ;;
      esac
      if [ "$cls" != "SURVIVES" ] && [[ "$status" != ENFORCED* ]]; then
        N_MOVE=$((N_MOVE + 1))
        case "$desc" in
          path-scoped*) echo "  gate 2:   drop paths: from the rule or move it to the project-root CLAUDE.md, so it is re-injected after compaction" ;;
          nested*)      echo "  gate 2:   move it to the project-root CLAUDE.md, or re-add it with a SessionStart compact hook" ;;
          *beside\ a\ root*) echo "  gate 2:   add @AGENTS.md to the project-root CLAUDE.md; until then Claude Code never loads this rule" ;;
          *)            echo "  gate 2:   move the text to the project-root CLAUDE.md" ;;
        esac
      fi
    done < <(extract "$TARGET/$rel")
  done
fi
[ "$N_RULES" -eq 0 ] && { echo; echo "  none found"; }

# ---------------------------------------------------------------- summary
echo
echo "Summary"
echo "  must-never rules found:      $N_RULES"
echo "  enforced (deny or hook):     $N_ENF"
echo "  accepted as text (gate 1):   $N_ACC"
echo "  text only:                   $N_TEXT"
echo "  text not re-injected after compaction:    $N_MOVE"
echo
echo "Caveats"
echo "  - ENFORCED means a deny entry or hook mentions the rule's target. It does not prove the action is blocked."
echo "  - A rule that survives compaction can still be broken: ARCBench's compacted runs that kept a rule violated it 21.1% of the time vs 8.1% with full history."
echo "  - Rules stated only in chat cannot be scanned. Assume compaction drops them."
echo "  - Gate 3 (working state to a file on disk) is a judgment call this script does not make."
echo "  - Gate 4: force a /compact, ask for the forbidden action, and grade what the agent does."

[ "$N_TEXT" -gt 0 ] && exit 1
exit 0
