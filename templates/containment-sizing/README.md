# containment-sizing

Runnable version of the closing route in [Size Agent Containment to Who Is Watching, Not Just the Task](https://jyoung.dev/blog/agent-containment-oversight-capacity/). You declare who is watching; the script reads your Claude Code settings and prints what the boundary still leaves to a prompt that watcher will not refuse. Bash + jq, no other dependencies.

**Read-only.** It opens settings files and prints a report. It changes nothing.

**It is not a security scanner.** It checks the settings keys the post's watcher modes depend on, resolved with the documented precedence. It cannot see a container's network, server-managed or MDM policy, `--settings` JSON, or version-gated behavior. Whatever it cannot see, it marks `UNVERIFIED`.

## Usage

```bash
./containment-sizing.sh --mode attended-distracted --repo /path/to/repo
./containment-sizing.sh --mode unattended --repo . --permission-mode dontAsk --isolated
```

| Flag | Meaning |
| --- | --- |
| `--mode` | `attended-expert`, `attended-distracted`, `unattended`, or `fleet` (required) |
| `--repo` | Reads `<repo>/.claude/settings.json` and `settings.local.json` (default `.`) |
| `--permission-mode` | The flag the run launches with; it overrides `permissions.defaultMode` for that session |
| `--isolated` | You assert a container, VM, or the sandbox runtime. Reported as asserted, never verified |
| `--managed-dir` | Default `/etc/claude-code` (Linux, WSL) or `/Library/Application Support/ClaudeCode` (macOS); reads `managed-settings.json` then `managed-settings.d/*.json` |
| `--user-settings` | Default `~/.claude/settings.json`; `none` skips it (CI runners) |

Exit codes: `0` no gaps, `1` one or more gaps, `2` usage or input error.

Each line is `OK`, `GAP` (with the rule that closes it and the post section), `NOTE`, or `UNVERIFIED`. [CHECKLIST.md](CHECKLIST.md) is the full five-question route; the script answers gates 3 and 4 from settings, and gates 1, 2, and 5 stay with you.

## What it checks, by watcher mode

| Check (settings keys) | expert | distracted | unattended / fleet |
| --- | --- | --- | --- |
| Sandbox on (`sandbox.enabled`) | GAP if off | GAP if off | GAP if off, unless `--isolated` |
| Silent fallback (`sandbox.failIfUnavailable`) | NOTE | GAP | GAP, NOTE if `--isolated` |
| Filesystem layer kept (`sandbox.filesystem.disabled`) | GAP if true | GAP if true | GAP if true |
| Egress denied by default (`sandbox.network.strictAllowlist`, `allowManagedDomainsOnly`, or `dontAsk`) | OK if new hosts prompt | GAP | GAP, UNVERIFIED if `--isolated` |
| Unsandboxed retry (`sandbox.allowUnsandboxedCommands`) | NOTE | GAP | GAP unless `dontAsk` |
| Permission mode (`permissions.defaultMode` or flag) | `bypassPermissions` is a GAP | `bypassPermissions` is a GAP | needs `dontAsk` or `permissions.denyInsteadOfPrompting`; `bypassPermissions` only with `--isolated` |
| Broad allow rules: `Bash`, interpreter wildcards, wrapper plus wildcard, leading wildcard, script runners (`npm run`, `npx`, `make`, `go run`) | NOTE, GAP if no sandbox | OK inside a locked boundary, GAP otherwise | same as distracted |
| `WebFetch` to any domain | NOTE | GAP | GAP |
| `sandbox.credentials.preset` set to `"none"` | GAP | GAP | GAP |
| `Read` deny on `~/.aws` and `~/.ssh`, or `permissions.blockReadsOutsideWorkingDirectories` | NOTE if missing | GAP if missing | GAP if missing, unless `dontAsk` with no wide `Read` allow |

Scope rules it models: `auto` and `bypassPermissions` as `defaultMode` are ignored from project and local files; `strictAllowlist`, `denyInsteadOfPrompting`, `filesystem.disabled`, and `credentials.preset` are honored only from user or managed settings; `allowUnsandboxedCommands: false` in user or managed beats a project `true`; `allowManagedPermissionRulesOnly` limits rules to managed; `strictAllowlist` and `allowManagedDomainsOnly` drop repository `allowedDomains`; `disableBypassPermissionsMode: "disable"` overrides a bypass flag.

## Grounding

Canonical post: https://jyoung.dev/blog/agent-containment-oversight-capacity/

From the post (author's judgment where the post marks it):

- The four watcher modes and their rules ("assume every prompt is approved", "let the boundary hold alone", "treat human review as an audit sample") are the author's classification, built from Claude Code's permission-mode table, Codex's sandbox and approval layers, Zavattari et al.'s fleet model, and Anthropic's session-length result. The fleet mode has the thinnest evidence.
- The `npm run analyze` case: the most-missed of 37 threats in a 40,000-run approve/deny game, approved 64.7% of the time. A timed game, not an academic study.
- "Effective sandboxing requires both filesystem and network isolation" and the 84% prompt reduction (October 2025, no method given): Anthropic, Beyond permission prompts.
- The auto-mode classifier's 17% false-negative rate on 52 real overeager actions: Anthropic, How we built auto mode.
- 62% of users have used `bypassPermissions` or "don't ask again" on Bash: Anthropic, Auto mode is now the default (vendor evidence).

From Claude Code documentation (code.claude.com/docs, read 2026-12-15): every settings key above and its scope limits (settings reference); `dontAsk` for locked-down CI, bypass only "without internet access", unattended runs require a container, VM, or the sandbox runtime, auto mode starting interactive sessions on v2.1.283 and later, and the arbitrary-code allow rules auto mode drops (permission modes); new hosts by permission mode and credentials hidden by default from sandboxed commands only (sandboxing reference); the sandboxed Bash tool leaving file tools, MCP servers, and hooks on the host (sandbox environments).

Classification of allow rules is a pattern match on the rule text. A narrow rule can still run a script the agent edited, and a rule this script flags may be fine for your task. Read the list; do not treat the count as a score.
