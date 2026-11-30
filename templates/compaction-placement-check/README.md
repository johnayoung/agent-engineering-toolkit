# compaction-placement-check

Runnable version of the placement route that closes [What Survives Compaction Is Not What Your Agent Obeys](https://jyoung.dev/blog/context-compaction-guardrails/). It finds every must-never rule in a repo's instruction files, says whether that surface comes back after compaction, and looks for a deny rule or hook that enforces it. Bash + jq.

**Read-only.** It prints a report and an exit code. It moves no rule and writes no setting.

**The post's point, in one exit code:** a rule that survives compaction is still only text. The script exits 1 when any must-never rule has no matching `permissions.deny` entry or deterministic `PreToolUse` hook, even when it sits in the project-root CLAUDE.md.

## Usage

```bash
./compaction-placement-check.sh                       # current directory
./compaction-placement-check.sh /path/to/repo
./compaction-placement-check.sh --accept accepted.txt /path/to/repo
```

`--accept FILE` takes fixed strings, one per line (`#` comments allowed). A rule containing one is reported `ACCEPTED as text`: you answered gate 1 "no", one violation is tolerable. Example line: `never be verbose`.

Exit codes: `0` every must-never rule is enforced or accepted, `1` at least one is text only, `2` usage error or missing jq.

## What each rule gets

| Field | Values |
| --- | --- |
| Status | `ENFORCED deny+hook`, `ENFORCED deny`, `ENFORCED hook`, `ACCEPTED as text`, `TEXT-ONLY` |
| Surface | `SURVIVES` (root CLAUDE.md, `.claude/CLAUDE.md`, unscoped `.claude/rules/`, AGENTS.md imported or symlinked by a root CLAUDE.md, a root AGENTS.md with no CLAUDE.md, `.claude/CLAUDE.md` or CLAUDE.local.md beside it), `SUMMARIZED` (rules with `paths:`, nested CLAUDE.md or AGENTS.md), `NOT-LOADED` (root AGENTS.md beside a root CLAUDE.md or CLAUDE.local.md that does not import it) |
| Gate 1 | Text-only rule: add a deny rule plus a blocking PreToolUse hook, or accept it |
| Gate 2 | Non-enforced rule on a `SUMMARIZED` surface: move it to the root file, drop `paths:`, or re-add it with a SessionStart `compact` hook. On `NOT-LOADED`: add `@AGENTS.md` to the root CLAUDE.md |

Also flagged: a Bash deny with no hook (the deny covers the usual invocation, not the program), a matching hook with no `onFailure: "block"` (fails open on timeout), and prompt or agent hooks that mention the rule (model judgment, not counted).

Settings read: managed (`/etc/claude-code/`, `/Library/Application Support/ClaudeCode/`), `~/.claude/settings.json`, `.claude/settings.json`, `.claude/settings.local.json`. Each match names its scope; user and local scopes enforce on your machine only.

## Limits

- **Matching is a text heuristic.** A deny entry matches when its pattern, globs removed, appears in the rule as whole words. A hook matches when every 3+ character word of a backticked span in the rule appears in the hook command or the script it calls. `ENFORCED` means "mentions the target," not "blocks it."
- Rules with no backticked target can only match deny entries, so a hook that enforces "never commit assets" is not found unless the rule names a command.
- Hook matchers are not evaluated. A `matcher: "Edit"` hook can match a Bash rule.
- `http` and `mcp_tool` hook bodies are not readable from disk and are not matched.
- Must-never shape is `never`, `do not`, `don't` outside code fences. Soft rules ("never be verbose") get flagged too; that is what `--accept` is for. Rules phrased otherwise ("avoid", "must not") are missed.
- Only the repo root is checked for the AGENTS.md decision; a CLAUDE.md in a parent directory also suppresses AGENTS.md and is not seen. Direct AGENTS.md reading needs Claude Code v2.1.277+, and the Project instructions setting can change the default; the script assumes the default.
- Rules stated only in chat cannot be scanned. CLAUDE.local.md is checked for presence but its rules are not scanned. `@`-imports other than AGENTS.md and files a SessionStart hook prints are not read.
- Gate 3 (working state to a file on disk) and gate 4 (force `/compact`, ask for the forbidden action) are yours. The script prints them as reminders.

## Grounding

Canonical post: https://jyoung.dev/blog/context-compaction-guardrails/

Documented facts this script relies on, each cited in the post:

- Project-root CLAUDE.md and unscoped rules are "Re-injected from disk" after compaction; path-scoped rules and nested CLAUDE.md files load on their trigger file, "so compaction summarizes them away with everything else." Earlier hook context is summarized; SessionStart hooks matching `compact` have their output added back. Claude Code Docs: Explore the context window.
- CLAUDE.md is context, not enforced configuration: "To block an action regardless of what Claude decides, use a PreToolUse hook instead." Claude Code Docs: How Claude remembers your project.
- "Permission rules are enforced by Claude Code, not by the model," deny is evaluated first, and a Bash deny rule "isn't a security boundary around the program." Claude Code Docs: Configure permissions.
- PreToolUse exit 2 blocks the call; a timed-out hook "doesn't block the tool call" unless `onFailure: "block"` is set; PreCompact stdout steers the summary. Claude Code Docs: Hooks reference.
- Command, http and mcp_tool hooks execute deterministically; prompt and agent hooks use Claude's judgment. Segner (Anthropic): Steering Claude Code.
- Claude Code reads AGENTS.md when there is no CLAUDE.md or CLAUDE.local.md in the working directory or above it; with one present it reads "Your `CLAUDE.md` files only" unless a CLAUDE.md imports AGENTS.md. Direct reading requires v2.1.277 or later. Claude Code Docs: How Claude remembers your project. Hence `NOT-LOADED`.
- Codex's compaction code re-inserts initial context and never mentions AGENTS.md; issue #25792 reports AGENTS.md rules lost after compaction. openai/codex compact.rs; openai/codex #25792.
- Compacted runs that kept a rule violated it 21.1% of the time against 8.1% with full history (17 cases, 4 models, one compaction). Zha et al.: ARCBench. This is why `SURVIVES` alone never passes.

The four-gate route itself is the author's synthesis, labeled as such in the post.

## Related

`templates/harness-audit/` inventories every hook, permission rule and sandbox key the harness enforces. Run it first; this script asks which of your written rules that inventory actually covers.
