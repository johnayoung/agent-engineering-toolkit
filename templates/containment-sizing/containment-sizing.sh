#!/usr/bin/env bash
# containment-sizing.sh: check a repo's Claude Code settings against a declared watcher mode.
#
# Read-only. Reads managed, user, project, and local settings files, resolves the
# effective value of each containment key the way the Claude Code settings reference
# documents, and prints the gaps between what the settings enforce and what the watcher
# mode needs, with the boundary rule that closes each gap.
#
# Canonical post: https://jyoung.dev/blog/agent-containment-oversight-capacity/
#
# Exit codes: 0 no gaps, 1 one or more gaps, 2 usage or input error.

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: containment-sizing.sh --mode MODE [options]

  --mode MODE              attended-expert | attended-distracted | unattended | fleet
  --repo DIR               repository to read .claude/settings*.json from (default: .)
  --permission-mode MODE   the --permission-mode flag the run will be launched with, if any
                           (default | acceptEdits | plan | auto | dontAsk | bypassPermissions);
                           the flag overrides permissions.defaultMode for that session
  --isolated               assert the run executes inside a container, VM, or the sandbox
                           runtime; the script cannot verify this and reports it as asserted
  --managed-dir DIR        directory holding managed-settings.json and managed-settings.d/
                           (default: /etc/claude-code on Linux and WSL,
                            /Library/Application Support/ClaudeCode on macOS)
  --user-settings FILE     user settings file (default: ~/.claude/settings.json); "none" skips it
  -h, --help               this text

Watcher modes (from the post):
  attended-expert      a focused engineer who reads the script body before approving
  attended-distracted  the same engineer at prompt 55, answering from a meeting
  unattended           a headless run where a prompt reaches no one
  fleet                one engineer across many sessions, seeing a sample of prompts
EOF
}

die() { echo "containment-sizing: $*" >&2; exit 2; }

command -v jq >/dev/null 2>&1 || die "jq is required"

MODE=""
REPO="."
FLAG_MODE=""
ISOLATED=0
case "$(uname -s)" in
  Darwin) MANAGED_DIR="/Library/Application Support/ClaudeCode" ;;
  *)      MANAGED_DIR="/etc/claude-code" ;;
esac
USER_SETTINGS="${HOME}/.claude/settings.json"

while [ $# -gt 0 ]; do
  case "$1" in
    --mode) [ $# -ge 2 ] || die "--mode needs a value"; MODE="$2"; shift 2 ;;
    --repo) [ $# -ge 2 ] || die "--repo needs a value"; REPO="$2"; shift 2 ;;
    --permission-mode) [ $# -ge 2 ] || die "--permission-mode needs a value"; FLAG_MODE="$2"; shift 2 ;;
    --isolated) ISOLATED=1; shift ;;
    --managed-dir) [ $# -ge 2 ] || die "--managed-dir needs a value"; MANAGED_DIR="$2"; shift 2 ;;
    --user-settings) [ $# -ge 2 ] || die "--user-settings needs a value"; USER_SETTINGS="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done

case "$MODE" in
  attended-expert|attended-distracted|unattended|fleet) ;;
  "") usage >&2; die "--mode is required" ;;
  *) die "unknown watcher mode: $MODE (attended-expert | attended-distracted | unattended | fleet)" ;;
esac

if [ "$FLAG_MODE" = "manual" ]; then FLAG_MODE="default"; fi
case "$FLAG_MODE" in
  ""|default|acceptEdits|plan|auto|dontAsk|bypassPermissions) ;;
  *) die "unknown --permission-mode: $FLAG_MODE" ;;
esac

[ -d "$REPO" ] || die "repo directory not found: $REPO"
REPO=$(cd "$REPO" && pwd)

# ---------------------------------------------------------------------------
# Load scopes. A file that is absent loads as {}. A file that is not a JSON
# object is reported and skipped, as Claude Code skips a broken user, project,
# or local file. (A broken managed file stops Claude Code from starting.)
# ---------------------------------------------------------------------------

SCOPE_REPORT=""
add_report() { SCOPE_REPORT="${SCOPE_REPORT}$1"$'\n'; }

file_ok() { jq -e 'type == "object"' "$1" >/dev/null 2>&1; }

describe_file() {
  # $1 label, $2 path; records the status line in the main shell
  local label
  label=$(printf '%-8s' "$1")
  if [ ! -e "$2" ]; then add_report "  $label absent   $2"
  elif file_ok "$2"; then add_report "  $label read     $2"
  else add_report "  $label INVALID  $2 (not a JSON object; skipped, as Claude Code skips it)"
  fi
}

load_file() {
  # $1 path; prints the JSON object, or {} when absent or invalid
  if [ -e "$1" ] && file_ok "$1"; then jq -c '.' "$1"; else echo '{}'; fi
}

# Managed: managed-settings.json first, then managed-settings.d/*.json alphabetically.
# Single values: later file wins. Lists: combine, duplicates removed. Objects: merge key by key.
MANAGED='{}'
describe_file managed "$MANAGED_DIR/managed-settings.json"
if [ -e "$MANAGED_DIR/managed-settings.json" ]; then
  MANAGED=$(load_file "$MANAGED_DIR/managed-settings.json")
fi
if [ -d "$MANAGED_DIR/managed-settings.d" ]; then
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    describe_file managed "$f"
    part=$(load_file "$f")
    MANAGED=$(jq -cn --argjson a "$MANAGED" --argjson b "$part" '
      def dm($x; $y):
        if ($x|type) == "object" and ($y|type) == "object" then
          reduce ($y|keys[]) as $k ($x; .[$k] = dm($x[$k]; $y[$k]))
        elif ($x|type) == "array" and ($y|type) == "array" then ($x + $y | unique)
        elif $y == null then $x else $y end;
      dm($a; $b)')
  done < <(find "$MANAGED_DIR/managed-settings.d" -maxdepth 1 -type f -name '*.json' ! -name '.*' 2>/dev/null | LC_ALL=C sort)
fi

if [ "$USER_SETTINGS" = "none" ]; then
  USER_JSON='{}'
  add_report "  user     skipped  (--user-settings none)"
else
  describe_file user "$USER_SETTINGS"
  USER_JSON=$(load_file "$USER_SETTINGS")
fi
describe_file project "$REPO/.claude/settings.json"
PROJECT_JSON=$(load_file "$REPO/.claude/settings.json")
describe_file local "$REPO/.claude/settings.local.json"
LOCAL_JSON=$(load_file "$REPO/.claude/settings.local.json")

# ---------------------------------------------------------------------------
# Resolve effective values. Precedence for single values, highest first:
# managed, local, project, user. Lists merge across scopes. Key-specific scope
# limits follow the Claude Code settings reference.
# ---------------------------------------------------------------------------

EFF=$(jq -cn \
  --argjson managed "$MANAGED" --argjson local "$LOCAL_JSON" \
  --argjson project "$PROJECT_JSON" --argjson user "$USER_JSON" '
  {managed: $managed, local: $local, project: $project, user: $user} as $S
  | ["managed","local","project","user"] as $ORDER
  | ["managed","local","project","user"] as $ALL
  | ["managed","user"] as $MU
  | def allowed($s; $set): any($set[]; . == $s);
    def get($s; $p): ($S[$s] | getpath($p));
    def pick($p; $set):
      (first($ORDER[] as $s | select(allowed($s; $set)) | get($s; $p) as $v
        | select($v != null) | {v: $v, src: $s}) // {v: null, src: "unset"});
    def anytrue($p; $set):
      (first($ORDER[] as $s | select(allowed($s; $set)) | select(get($s; $p) == true)
        | {v: true, src: $s}) // {v: null, src: "unset"});
    def union($p; $set):
      [ $ORDER[] as $s | select(allowed($s; $set)) | (get($s; $p) // []) as $l
        | select(($l|type) == "array") | $l[] | {r: ., src: $s} ]
      | group_by(.r) | map({r: .[0].r, src: (map(.src) | unique | join(","))});

    (pick(["allowManagedPermissionRulesOnly"]; ["managed"])) as $mro
  | (if $mro.v == true then ["managed"] else $ALL end) as $RULESCOPES
  | (anytrue(["sandbox","network","strictAllowlist"]; $MU)) as $strict
  | (pick(["sandbox","network","allowManagedDomainsOnly"]; ["managed"])) as $amdo
  | (if $amdo.v == true then ["managed"] elif $strict.v == true then $MU else $ALL end) as $DOMSCOPES
  | {
      mode: (first($ORDER[] as $s | get($s; ["permissions","defaultMode"]) as $v
              | select($v != null)
              | select(((($s == "project") or ($s == "local")) and (($v == "auto") or ($v == "bypassPermissions"))) | not)
              | {v: (if $v == "manual" then "default" else $v end), src: $s}) // {v: null, src: "unset"}),
      mode_ignored: [ $ORDER[] as $s | select(($s == "project") or ($s == "local"))
              | get($s; ["permissions","defaultMode"]) as $v
              | select(($v == "auto") or ($v == "bypassPermissions")) | {v: $v, src: $s} ],
      disable_bypass: pick(["permissions","disableBypassPermissionsMode"]; $ALL),
      deny_instead: anytrue(["permissions","denyInsteadOfPrompting"]; $MU),
      block_reads: anytrue(["permissions","blockReadsOutsideWorkingDirectories"]; $ALL),
      managed_rules_only: $mro,
      allow: union(["permissions","allow"]; $RULESCOPES),
      ask: union(["permissions","ask"]; $RULESCOPES),
      deny: union(["permissions","deny"]; $RULESCOPES),
      sb_enabled: pick(["sandbox","enabled"]; $ALL),
      sb_fail: pick(["sandbox","failIfUnavailable"]; $ALL),
      sb_autoallow: pick(["sandbox","autoAllowBashIfSandboxed"]; $ALL),
      sb_unsandboxed: (first($ORDER[] as $s | select(allowed($s; $MU))
              | select(get($s; ["sandbox","allowUnsandboxedCommands"]) == false)
              | {v: false, src: $s}) // pick(["sandbox","allowUnsandboxedCommands"]; $ALL)),
      sb_fs_disabled: pick(["sandbox","filesystem","disabled"]; $MU),
      sb_excluded: union(["sandbox","excludedCommands"]; $ALL),
      net_strict: $strict,
      net_managed_only: $amdo,
      allowed_domains: (union(["sandbox","network","allowedDomains"]; $DOMSCOPES)
              + [ union(["permissions","allow"]; $DOMSCOPES)[]
                  | select(.r | test("^WebFetch\\(domain:.+\\)$"))
                  | {r: (.r | sub("^WebFetch\\(domain:"; "") | sub("\\)$"; "")), src: .src} ]
              | group_by(.r) | map({r: .[0].r, src: (map(.src) | unique | join(","))})),
      domains_ignored: [ $ALL[] as $s | select(allowed($s; $DOMSCOPES) | not)
              | (get($s; ["sandbox","network","allowedDomains"]) // [])[] | "\(.) (\($s))" ],
      denied_domains: union(["sandbox","network","deniedDomains"]; $ALL),
      cred_preset: pick(["sandbox","credentials","preset"]; $MU)
    }')

e() { jq -r "$1" <<<"$EFF"; }

# ---------------------------------------------------------------------------
# Effective permission mode: the CLI flag wins over settings; a disabled bypass
# mode overrides --dangerously-skip-permissions and a bypassPermissions default.
# ---------------------------------------------------------------------------

SET_MODE=$(e '.mode.v // ""')
SET_MODE_SRC=$(e '.mode.src')
DISABLE_BYPASS=$(e '.disable_bypass.v // ""')
MODE_NOTE=""
if [ -n "$FLAG_MODE" ]; then
  EFF_MODE="$FLAG_MODE"; EFF_MODE_SRC="--permission-mode"
else
  EFF_MODE="$SET_MODE"; EFF_MODE_SRC="$SET_MODE_SRC"
fi
if [ "$EFF_MODE" = "bypassPermissions" ] && [ "$DISABLE_BYPASS" = "disable" ]; then
  MODE_NOTE="bypassPermissions requested but disableBypassPermissionsMode is \"disable\"; the session opens in another mode"
  if [ "$EFF_MODE_SRC" = "--permission-mode" ] && [ -n "$SET_MODE" ] && [ "$SET_MODE" != "bypassPermissions" ]; then
    EFF_MODE="$SET_MODE"; EFF_MODE_SRC="$SET_MODE_SRC (bypass disabled)"
  else
    EFF_MODE=""; EFF_MODE_SRC="unset (bypass disabled)"
  fi
fi

SB_ENABLED=$(e '.sb_enabled.v // false')
SB_FAIL=$(e '.sb_fail.v // false')
SB_AUTOALLOW=$(e '.sb_autoallow.v // false')
SB_UNSANDBOXED=$(e 'if .sb_unsandboxed.v == null then true else .sb_unsandboxed.v end')
SB_FS_DISABLED=$(e '.sb_fs_disabled.v // false')
NET_STRICT=$(e '.net_strict.v // false')
NET_MANAGED_ONLY=$(e '.net_managed_only.v // false')
DENY_INSTEAD=$(e '.deny_instead.v // false')
BLOCK_READS=$(e '.block_reads.v // false')
CRED_PRESET=$(e '.cred_preset.v // "standard"')

# Egress is denied by default only when the sandbox runs and a host outside the
# allowlist is refused rather than asked: strictAllowlist, allowManagedDomainsOnly,
# or dontAsk mode (which blocks a host you have not allowed).
EGRESS_LOCKED=0
EGRESS_HOW=""
if [ "$SB_ENABLED" = "true" ]; then
  if [ "$NET_STRICT" = "true" ]; then EGRESS_LOCKED=1; EGRESS_HOW="sandbox.network.strictAllowlist (from $(e '.net_strict.src'))"
  elif [ "$NET_MANAGED_ONLY" = "true" ]; then EGRESS_LOCKED=1; EGRESS_HOW="sandbox.network.allowManagedDomainsOnly (managed)"
  elif [ "$EFF_MODE" = "dontAsk" ]; then EGRESS_LOCKED=1; EGRESS_HOW="dontAsk mode blocks hosts you have not allowed"
  fi
fi

# ---------------------------------------------------------------------------
# Classify allow rules that let a command's consequence live outside the prompt.
# ---------------------------------------------------------------------------

BROAD=$(jq -r '
  def spec: if . == "Bash" or . == "PowerShell" then "*"
            elif test("^(Bash|PowerShell)\\(.*\\)$") then sub("^(Bash|PowerShell)\\("; "") | sub("\\)$"; "")
            else null end;
  def head: (split(" ")[0] | split(":")[0] | sub("\\*+$"; ""));
  .allow[] | .r as $r | .src as $src | ($r | spec) as $sp
  | (if $sp != null then
       if ($sp == "*" or $sp == ":*" or $sp == "") then "blanket shell"
       elif ($sp | startswith("*")) then "leading wildcard"
       elif ($sp | test("\\*")) and (($sp | head) | test("^(python[0-9.]*|node|nodejs|deno|bun|ruby|perl|php|bash|sh|zsh|fish|dash|ksh|pwsh|powershell|lua|Rscript|osascript)$")) then "interpreter wildcard"
       elif ($sp | test("^(timeout|time|nice|nohup|stdbuf|command|builtin|noglob|watch|setsid|ionice|flock)( \\*|:\\*|\\*)$")) then "wrapper plus wildcard"
       elif ($sp | test("^(npm|pnpm|yarn|bun) (run|run-script|exec|test|start|x)( |:|\\*|$)|^(npx|pnpx|bunx)( |:|\\*|$)|^(make|just)( |:|\\*|$)|^(go|cargo) run( |:|\\*|$)|^(npm|pnpm|yarn|bun)( \\*|:\\*|\\*)$")) then "script body runner"
       else empty end
     elif ($r == "WebFetch" or $r == "WebFetch(domain:*)") then "fetch to any domain"
     else empty end) as $cat
  | "\($cat)\t\($r)\t\($src)"' <<<"$EFF")

BROAD_SHELL=$(printf '%s\n' "$BROAD" | grep -v -e '^fetch to any domain' -e '^$' || true)
BROAD_FETCH=$(printf '%s\n' "$BROAD" | grep '^fetch to any domain' || true)

ASK_SCRIPT=$(jq -r '
  .ask[] | .r as $r
  | select($r | test("^Bash\\(((npm|pnpm|yarn|bun) (run|run-script|exec|test|start)|npx|make|just)( |:|\\*|\\))"))
  | "\($r)\t\(.src)"' <<<"$EFF")

CRED_READ_DENY=$(jq -r '
  [.deny[].r | select(. == "Read" or (test("^Read\\(") and test("\\.(aws|ssh)")))] | join(", ")' <<<"$EFF")

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------

GAPS=0
NOTES=0
UNVER=0
gap() {
  GAPS=$((GAPS + 1))
  printf '\nGAP         %s\n' "$1"
  [ -z "${2:-}" ] || printf '            %s\n' "$2"
  [ -z "${3:-}" ] || printf '  Closes it: %s\n' "$3"
  [ -z "${4:-}" ] || printf '  Post:      %s\n' "$4"
}
ok()    { printf '\nOK          %s\n' "$1"; [ -z "${2:-}" ] || printf '            %s\n' "$2"; }
note()  { NOTES=$((NOTES + 1)); printf '\nNOTE        %s\n' "$1"; [ -z "${2:-}" ] || printf '            %s\n' "$2"; [ -z "${3:-}" ] || printf '  Post:      %s\n' "$3"; }
unver() { UNVER=$((UNVER + 1)); printf '\nUNVERIFIED  %s\n' "$1"; [ -z "${2:-}" ] || printf '            %s\n' "$2"; }

shown() { if [ -z "$1" ]; then echo "unset"; else echo "$1"; fi; }

case "$MODE" in
  attended-expert)     MODE_RULE="Keep the prompt, and keep the sandbox. The prompt is the second layer, not the first." ;;
  attended-distracted) MODE_RULE="Assume every prompt is approved. Filesystem and egress rules carry the decision." ;;
  unattended)          MODE_RULE="Let the boundary hold alone. Deny anything that would prompt; run inside a container or VM." ;;
  fleet)               MODE_RULE="Treat human review as an audit sample, not a gate. Each session's boundary holds on its own." ;;
esac

echo "containment-sizing: $REPO"
echo "Watcher mode: $MODE"
echo "  $MODE_RULE"
echo
echo "Settings scopes read (highest precedence first: managed, local, project, user)"
printf '%s' "$SCOPE_REPORT"
echo "  Not readable from disk: server-managed settings (claude.ai console or gateway) and MDM or"
echo "  registry policy. Run /status in a session; the \"Setting sources\" line names what applies."
[ -z "$FLAG_MODE" ] || echo "  Launch flag declared: --permission-mode $FLAG_MODE"
[ "$ISOLATED" -eq 0 ] || echo "  Isolation declared: --isolated (asserted by you, not verified)"
[ ! -f "$REPO/.devcontainer/devcontainer.json" ] || echo "  Found .devcontainer/devcontainer.json (whether runs use it is not visible here)"

echo
echo "Effective containment settings"
printf '  %-50s %-14s %s\n' "key" "value" "from"
row() { printf '  %-50s %-14s %s\n' "$1" "$2" "$3"; }
row "permission mode (flag or permissions.defaultMode)" "$(shown "$EFF_MODE")" "$EFF_MODE_SRC"
row "permissions.disableBypassPermissionsMode" "$(shown "$DISABLE_BYPASS")" "$(e '.disable_bypass.src')"
row "permissions.denyInsteadOfPrompting" "$DENY_INSTEAD" "$(e '.deny_instead.src')"
row "permissions.blockReadsOutsideWorkingDirectories" "$BLOCK_READS" "$(e '.block_reads.src')"
row "allowManagedPermissionRulesOnly" "$(e '.managed_rules_only.v // false')" "$(e '.managed_rules_only.src')"
row "permissions.allow / ask / deny (rule counts)" "$(e '"\(.allow|length) / \(.ask|length) / \(.deny|length)"')" "merged"
row "sandbox.enabled" "$SB_ENABLED" "$(e '.sb_enabled.src')"
row "sandbox.failIfUnavailable" "$SB_FAIL" "$(e '.sb_fail.src')"
row "sandbox.autoAllowBashIfSandboxed" "$SB_AUTOALLOW" "$(e '.sb_autoallow.src')"
row "sandbox.allowUnsandboxedCommands" "$SB_UNSANDBOXED" "$(e '.sb_unsandboxed.src')"
row "sandbox.filesystem.disabled" "$SB_FS_DISABLED" "$(e '.sb_fs_disabled.src')"
row "sandbox.excludedCommands (entries)" "$(e '.sb_excluded|length')" "merged"
row "sandbox.network.strictAllowlist" "$NET_STRICT" "$(e '.net_strict.src')"
row "sandbox.network.allowManagedDomainsOnly" "$NET_MANAGED_ONLY" "$(e '.net_managed_only.src')"
row "allowed domains (allowedDomains + WebFetch rules)" "$(e '.allowed_domains|length')" "merged"
row "sandbox.network.deniedDomains (entries)" "$(e '.denied_domains|length')" "merged"
row "sandbox.credentials.preset" "$CRED_PRESET" "$(e '.cred_preset.src')"
if [ "$(e '.mode_ignored|length')" != "0" ]; then
  while IFS=$'\t' read -r v s; do
    echo "  Ignored: defaultMode \"$v\" in $s settings (auto and bypassPermissions do not take effect from project or local files)"
  done < <(e '.mode_ignored[] | "\(.v)\t\(.src)"')
fi
IGN_DOM=$(e '.domains_ignored | join(", ")')
[ -z "$IGN_DOM" ] || echo "  Ignored allowedDomains (strictAllowlist or allowManagedDomainsOnly honors fewer sources): $IGN_DOM"
[ -z "$MODE_NOTE" ] || echo "  Note: $MODE_NOTE"

echo
echo "Findings for $MODE"

IS_EXPERT=0; IS_DISTRACTED=0; IS_HEADLESS=0
case "$MODE" in
  attended-expert) IS_EXPERT=1 ;;
  attended-distracted) IS_DISTRACTED=1 ;;
  unattended|fleet) IS_HEADLESS=1 ;;
esac

SEC_PROMPT="Check What the Prompt Can Actually Show"
SEC_MODE="Name the Watcher Mode Before the Permission Mode"
SEC_BOUNDARY="Spend Prompts Only at the Boundary"
SEC_VITALS="Watch the Gate's Vital Signs"

# 1. Sandbox on
if [ "$SB_ENABLED" = "true" ]; then
  ok "Bash sandbox is on (sandbox.enabled from $(e '.sb_enabled.src'))."
elif [ "$IS_HEADLESS" -eq 1 ] && [ "$ISOLATED" -eq 1 ]; then
  note "Bash sandbox is off; you declared a container, VM, or sandbox runtime instead." \
       "Egress then has to be denied at that layer's network, which this script cannot see." "$SEC_MODE"
else
  gap "Bash sandbox is off, so nothing below the prompt limits files or network for shell commands." \
      "Every decision rests on whoever answers the prompt." \
      '{"sandbox": {"enabled": true}}  (any scope; managed value wins)' "$SEC_BOUNDARY"
fi

# 2. Silent fallback when the sandbox cannot start
if [ "$SB_ENABLED" = "true" ] && [ "$SB_FAIL" != "true" ]; then
  if [ "$IS_EXPERT" -eq 1 ] || { [ "$IS_HEADLESS" -eq 1 ] && [ "$ISOLATED" -eq 1 ]; }; then
    note "sandbox.failIfUnavailable is off: if the sandbox cannot start, commands run unsandboxed." \
         'Set {"sandbox": {"failIfUnavailable": true}} to make that a startup error.' "$SEC_BOUNDARY"
  else
    gap "sandbox.failIfUnavailable is off: if the sandbox cannot start, commands run unsandboxed." \
        "When the prompt is not the boundary, a sandbox that silently fails to start leaves no boundary at all." \
        '{"sandbox": {"failIfUnavailable": true}}' "$SEC_BOUNDARY"
  fi
fi

# 3. Filesystem layer kept whole
if [ "$SB_FS_DISABLED" = "true" ]; then
  gap "sandbox.filesystem.disabled is true: sandboxed commands can read and write anywhere you can." \
      "The boundary needs both filesystem and network isolation; with this layer off, credential hiding is not enforced either." \
      '{"sandbox": {"filesystem": {"disabled": false}}}  (user or managed settings)' "$SEC_BOUNDARY"
fi

# 4. Egress denied by default
if [ "$EGRESS_LOCKED" -eq 1 ]; then
  ok "Egress is denied by default: $EGRESS_HOW." \
     "Allowlist: $(e '[.allowed_domains[].r] | if length == 0 then "(empty)" else join(", ") end')"
elif [ "$SB_ENABLED" = "true" ]; then
  case "$EFF_MODE" in
    default|acceptEdits|"") HOSTS="a host outside the allowlist becomes a prompt" ;;
    auto) HOSTS="a host outside the allowlist goes to the auto-mode classifier, not the watcher" ;;
    plan) HOSTS="a host outside the allowlist connects if bypass is available, otherwise it prompts" ;;
    bypassPermissions) HOSTS="a host outside the allowlist connects with no prompt" ;;
    *) HOSTS="the permission mode decides each new host" ;;
  esac
  if [ "$IS_EXPERT" -eq 1 ]; then
    if [ "$EFF_MODE" = "bypassPermissions" ]; then
      gap "Egress is open: $HOSTS." "" \
          '{"sandbox": {"network": {"strictAllowlist": true, "allowedDomains": ["<hosts the task needs>"]}}}  (user or managed)' "$SEC_BOUNDARY"
    else
      ok "Egress is not locked, but $HOSTS." \
         "For a focused watcher a new domain is a boundary crossing worth a prompt."
    fi
  elif [ "$IS_HEADLESS" -eq 1 ] && [ "$ISOLATED" -eq 1 ]; then
    unver "Egress is not locked in Claude Code settings ($HOSTS)." \
          "Confirm the container or VM network denies egress by default; this script cannot see it."
  else
    gap "Egress is not denied by default: $HOSTS." \
        "This is the npm run analyze path: the curl POST in the script body reaches the network whatever the watcher clicks." \
        '{"sandbox": {"network": {"strictAllowlist": true, "allowedDomains": ["<hosts the task needs>"]}}}  (user or managed; a repository cannot set strictAllowlist)' \
        "$SEC_BOUNDARY"
  fi
fi
WILD=$(e '[.allowed_domains[].r | select(startswith("*."))] | join(", ")')
[ -z "$WILD" ] || note "Wildcard allowlist entries widen egress to every subdomain: $WILD" "Confirm each one is needed by the task." "$SEC_BOUNDARY"

# 5. Unsandboxed retry
if [ "$SB_ENABLED" = "true" ] && [ "$SB_UNSANDBOXED" = "true" ]; then
  if [ "$EFF_MODE" = "dontAsk" ]; then
    ok "Unsandboxed retries are allowed by setting, but dontAsk denies them."
  elif [ "$IS_EXPERT" -eq 1 ]; then
    note "Claude can ask to retry a command outside the sandbox (allowUnsandboxedCommands is true)." \
         "Each retry is a prompt the watcher has to read as a boundary crossing."
  else
    gap "Claude can retry a blocked command outside the sandbox (allowUnsandboxedCommands is true)." \
        "The retry is decided by the permission mode, and this watcher is not in a position to refuse it." \
        '{"sandbox": {"allowUnsandboxedCommands": false}}  (user or managed overrides a project true)' "$SEC_BOUNDARY"
  fi
fi

# 6. Excluded commands run outside the boundary
EXCL=$(e '[.sb_excluded[].r] | join(", ")')
[ -z "$EXCL" ] || note "sandbox.excludedCommands run unsandboxed with your access to files, credentials, and hosts: $EXCL" \
  "The list is not a security boundary. Where a tool only needs a write path, filesystem.allowWrite keeps it sandboxed." "$SEC_BOUNDARY"

# 7. Permission mode against the watcher
case "$EFF_MODE" in
  bypassPermissions)
    if [ "$IS_HEADLESS" -eq 1 ] && [ "$ISOLATED" -eq 1 ]; then
      unver "bypassPermissions with a declared container, VM, or sandbox runtime." \
            "Claude Code docs: only in isolated environments \"without internet access\". Confirm the container has no route out."
    else
      gap "Permission mode is bypassPermissions outside a declared container or VM." \
          "Claude Code docs restrict it to containers, VMs, or dev containers without internet access." \
          "Pick a mode for this watcher (see below), and {\"permissions\": {\"disableBypassPermissionsMode\": \"disable\"}} in managed settings" "$SEC_MODE"
    fi ;;
esac
if [ "$IS_EXPERT" -eq 1 ]; then
  case "$EFF_MODE" in
    default|acceptEdits|plan) ok "Permission mode $EFF_MODE keeps prompts in front of the focused watcher." ;;
    auto) note "Permission mode is auto: the classifier, not the watcher, reviews most actions." \
               "Anthropic reports 17% false negatives on 52 real overeager actions; treat it as a reviewer with its own error profile." "$SEC_BOUNDARY" ;;
    dontAsk) note "Permission mode is dontAsk: nothing reaches the watcher, so this run is closer to unattended." ;;
    "") unver "No permission mode set or declared; the built-in default applies." \
              "Claude Code v2.1.283 and later start interactive terminal sessions in auto. Pass --permission-mode to state what the run uses." ;;
  esac
elif [ "$IS_DISTRACTED" -eq 1 ]; then
  case "$EFF_MODE" in
    default|acceptEdits|plan|dontAsk) ok "Permission mode $EFF_MODE; the boundary checks above decide whether the remaining prompts are safe to wave through." ;;
    auto) note "Permission mode is auto: the classifier absorbs part of the prompt budget." \
               "It is a reviewer with a 17% false-negative rate on Anthropic's 52 overeager actions, not a substitute for the boundary." "$SEC_BOUNDARY" ;;
    "") unver "No permission mode set or declared; the built-in default applies." \
              "Claude Code v2.1.283 and later start interactive terminal sessions in auto. Pass --permission-mode to state what the run uses." ;;
  esac
  if [ "$DISABLE_BYPASS" != "disable" ]; then
    note "Bypass mode is not disabled, and a fatigued watcher is the one who reaches for it." \
         "Anthropic: 62% of users have used bypassPermissions or clicked \"don't ask again\" on Bash. If bypass use rises, cut prompt volume first, then set permissions.disableBypassPermissionsMode to \"disable\" in managed settings." "$SEC_VITALS"
  fi
else
  if [ "$EFF_MODE" = "dontAsk" ]; then
    ok "Permission mode dontAsk: anything that would prompt is denied."
  elif [ "$DENY_INSTEAD" = "true" ]; then
    ok "permissions.denyInsteadOfPrompting is on (from $(e '.deny_instead.src')): a call that would prompt is denied."
  elif [ "$EFF_MODE" = "bypassPermissions" ]; then
    : # reported above
  else
    gap "Nothing stops a prompt from waiting on nobody (mode: $(shown "$EFF_MODE"), denyInsteadOfPrompting: false)." \
        "In this mode a prompt reaches no one, or one person sampling many sessions." \
        'Launch with --permission-mode dontAsk, or {"permissions": {"denyInsteadOfPrompting": true}} in user or managed settings' "$SEC_MODE"
  fi
fi

# 8. Isolation for headless runs
if [ "$IS_HEADLESS" -eq 1 ]; then
  if [ "$ISOLATED" -eq 1 ]; then
    unver "Run isolation declared (--isolated)." \
          "Confirm each session gets its own container, VM, or sandbox runtime."
  else
    gap "No container, VM, or sandbox runtime declared for a run nobody watches." \
        "The sandboxed Bash tool leaves Claude's file tools, MCP servers, and hooks on the host." \
        "Run inside a container, VM, or the sandbox runtime, then re-run with --isolated" "$SEC_MODE"
  fi
fi

# 9. Allow rules whose consequence lives outside the prompt
BOUNDARY_HOLDS=0
if { [ "$SB_ENABLED" = "true" ] && [ "$EGRESS_LOCKED" -eq 1 ] && [ "$SB_FS_DISABLED" != "true" ]; } \
   || { [ "$IS_HEADLESS" -eq 1 ] && [ "$ISOLATED" -eq 1 ]; }; then
  BOUNDARY_HOLDS=1
fi
if [ -n "$BROAD_SHELL" ]; then
  LIST=$(printf '%s\n' "$BROAD_SHELL" | awk -F'\t' '{printf "%s%s [%s, %s]", (NR>1?"; ":""), $2, $1, $3}')
  if [ "$SB_ENABLED" != "true" ] && ! { [ "$IS_HEADLESS" -eq 1 ] && [ "$ISOLATED" -eq 1 ]; }; then
    gap "Allow rules run code no prompt shows, with no sandbox under them: $LIST" \
        "The consequence lives in a script body or interpreter input the watcher never sees." \
        'Turn the sandbox on with egress denied, or narrow each rule to an exact command' "$SEC_PROMPT"
  elif [ "$BOUNDARY_HOLDS" -eq 1 ]; then
    ok "Broad allow rules run inside a boundary with egress denied: $LIST" \
       "That is the post's prescribed trade: convert the habitually approved category to an allow rule inside the sandbox."
  elif [ "$IS_EXPERT" -eq 1 ]; then
    note "Broad allow rules skip the focused watcher entirely: $LIST" \
         "The sandbox carries these; with egress open, a script body can still send data out." "$SEC_PROMPT"
  else
    gap "Broad allow rules run code no prompt shows, inside a sandbox whose egress is open: $LIST" \
        "An npm run analyze with a curl POST in its script body runs unprompted and reaches the network." \
        '{"sandbox": {"network": {"strictAllowlist": true}}}  (user or managed), or narrow each rule' "$SEC_PROMPT"
  fi
fi
if [ -n "$BROAD_FETCH" ]; then
  LIST=$(printf '%s\n' "$BROAD_FETCH" | awk -F'\t' '{printf "%s%s [%s]", (NR>1?"; ":""), $2, $3}')
  if [ "$IS_EXPERT" -eq 1 ]; then
    note "WebFetch is allowed to any domain: $LIST" "WebFetch runs outside the Bash sandbox and follows permission rules only." "$SEC_BOUNDARY"
  else
    gap "WebFetch is allowed to any domain: $LIST" \
        "WebFetch runs outside the Bash sandbox, so this is egress the boundary does not cover." \
        'Replace with WebFetch(domain:<host>) rules for the hosts the task needs' "$SEC_BOUNDARY"
  fi
fi

# 10. Prompts that cannot show their consequence
if [ -n "$ASK_SCRIPT" ] && [ "$IS_HEADLESS" -eq 0 ]; then
  LIST=$(printf '%s\n' "$ASK_SCRIPT" | awk -F'\t' '{printf "%s%s [%s]", (NR>1?"; ":""), $1, $2}')
  if [ "$IS_EXPERT" -eq 1 ]; then
    note "Ask rules on script runners: $LIST" "The watcher has to open the script body to evaluate these; the prompt shows only the command." "$SEC_PROMPT"
  else
    note "Ask rules on script runners spend prompt budget on decisions this watcher cannot evaluate: $LIST" \
         "Once egress is denied at the boundary, drop the prompt and spend the budget on boundary crossings." "$SEC_PROMPT"
  fi
fi

# 11. Credentials outside the sandbox
if [ "$CRED_PRESET" = "none" ]; then
  gap "sandbox.credentials.preset is \"none\": ~/.ssh, ~/.aws, and other credential locations are readable by sandboxed commands." \
      "" '{"sandbox": {"credentials": {"preset": "standard"}}}  (user or managed)' "$SEC_BOUNDARY"
fi
if [ "$BLOCK_READS" = "true" ]; then
  ok "Claude's file tools refuse reads outside the working directories (blockReadsOutsideWorkingDirectories)."
elif [ -n "$CRED_READ_DENY" ]; then
  ok "Read deny rules cover credential paths: $CRED_READ_DENY"
else
  READ_MSG="The sandbox hides credential locations from shell commands only; Claude's Read tool runs outside it."
  READ_WIDE=$(jq -r '[.allow[].r | select(. == "Read" or test("^Read\\((~|//|\\$HOME)"))] | join(", ")' <<<"$EFF")
  if [ "$EFF_MODE" = "dontAsk" ] && [ "$IS_HEADLESS" -eq 1 ] && [ -z "$READ_WIDE" ]; then
    ok "dontAsk denies reads that would prompt, and no allow rule pre-approves Read outside the working directories."
  elif [ "$IS_EXPERT" -eq 1 ]; then
    note "No Read deny rule for ~/.aws or ~/.ssh." "$READ_MSG A read outside the working directories prompts; the focused watcher can judge it." "$SEC_BOUNDARY"
  else
    gap "No Read deny rule for ~/.aws or ~/.ssh, and reads outside the working directories are not blocked." \
        "$READ_MSG $( [ -n "$READ_WIDE" ] && echo "Allow rule $READ_WIDE pre-approves those reads." || echo "This watcher does not refuse the read prompt." )" \
        '{"permissions": {"deny": ["Read(~/.aws/**)", "Read(~/.ssh/**)"]}}, or {"permissions": {"blockReadsOutsideWorkingDirectories": true}}' \
        "$SEC_BOUNDARY"
  fi
fi

# 12. Fleet: review is an audit sample
if [ "$MODE" = "fleet" ]; then
  note "Human review in a fleet is a sample, not a gate." \
       "Budget the audit and log every prompt that still reaches a person: watcher, category, decision, time-to-decision. This mode has the thinnest evidence in the post." "$SEC_VITALS"
fi

echo
echo "Summary: $GAPS gap(s), $NOTES note(s), $UNVER unverified."
echo
echo "Not answerable from settings (see CHECKLIST.md):"
echo "  Gate 1  Who reviews, what they can read, what else they are doing. You declared: $MODE."
echo "  Gate 2  Whether this agent's consequences live outside its prompts (script bodies, workflows, later file use)."
echo "  Gate 5  Whether the prompts that remain are logged and their vitals tracked."
echo "Effective values follow the documented precedence; this script does not model --settings,"
echo "server-managed or MDM policy, workspace trust, or version-gated behavior. Confirm with /status."
echo "Source: https://jyoung.dev/blog/agent-containment-oversight-capacity/"

if [ "$GAPS" -gt 0 ]; then exit 1; fi
exit 0
