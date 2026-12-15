# Containment route for a new agent workflow

Run before the workflow ships. Each gate is one section of [Size Agent Containment to Who Is Watching, Not Just the Task](https://jyoung.dev/blog/agent-containment-oversight-capacity/). Each yes adds a control. The gate order is the author's synthesis; no source prescribes it.

## Start: record the watcher beside the task risk

- Task risk tier: ____
- Who reviews the prompts: ____
- What they can read (can they open the script body, the diff, the workflow?): ____
- What else they are doing while it runs: ____
- Watcher mode (pick one):
  - [ ] `attended-expert`: focused, early in the session, reads `package.json` before approving
  - [ ] `attended-distracted`: same person at prompt 55, answering from a meeting
  - [ ] `unattended`: headless, a prompt reaches no one
  - [ ] `fleet`: one person across many sessions, sees a sample

## Gate 1: Could the watcher fail to evaluate this agent's actions?

- [ ] No, the watcher can read and judge every prompt this agent will raise.
- [ ] Yes. Size containment as if every prompt is approved.

## Gate 2: Can the consequence live outside the prompt?

A prompt shows the command, not what it does. Script bodies (`npm run`, `make` targets), cumulative workflows, and a file's later use all hide the consequence.

- [ ] No, every action's effect is visible in the prompt itself.
- [ ] Yes. Do not ask. Contain it.

## Gate 3: Is the run attended-distracted, unattended, or fleet?

- [ ] No, attended-expert. Keep the prompt and keep the sandbox; the prompt is the second layer.
- [ ] Yes. The boundary holds alone: sandbox on, egress denied by default, no routine prompts.
  - [ ] Unattended or fleet: anything that would prompt is denied (`dontAsk`, or `denyInsteadOfPrompting`), and the run is inside a container, VM, or the sandbox runtime.
  - [ ] `bypassPermissions` only in an isolated environment without internet access.

Check with: `./containment-sizing.sh --mode <mode> --repo <repo> [--permission-mode <flag>] [--isolated]`

## Gate 4: Is the prompt category habitually approved, or unable to show its consequence?

| When you see | Do this |
| --- | --- |
| A category approved nearly every time, in under a second | Convert it to an allow rule inside the sandbox and drop the prompt |
| A prompt whose consequence lives in a script body | Block the consequence at the boundary: egress denied, credentials outside |
| A request for a new domain or a path outside the workspace | Keep it as a prompt; spend budget on it |
| A read of `~/.aws/credentials` or an SSH key | Keep credentials out of the sandbox so there is nothing to ask |
| Agent actions against high-stakes infrastructure | Keep a human prompt, at low volume |

- [ ] Every remaining prompt is a boundary crossing the watcher can judge.
- [ ] Any prompt that survives is rendered so it resembles nothing approved in the last hour (destination host or file path first). This is the author's extension of a phone-permission study, not a tested result for agents.

## Gate 5: Does any prompt still reach a human?

- [ ] No. Ship.
- [ ] Yes. Instrument the gate:
  1. Log every prompt: category, watcher, watcher mode, decision, time-to-decision.
  2. Compute per watcher: prompts per watcher-hour, approval rate per category, median time-to-decision.
  3. Set a baseline per category from the agent's first weeks.
  4. Sample approved prompts and judge them afterward; that gives the appropriate-response rate.
  5. Alarm on a sustained drop from baseline, not on a high approval rate alone.

| Vital sign | Action |
| --- | --- |
| A category near 100% approval with sub-second decisions | Convert it to a boundary rule and drop the prompt |
| Prompts per watcher-hour climbing | Cut fleet size, or move the work back to attended-expert runs |
| Sampled appropriate-response rate falling from baseline | Rotate the reviewer; send long approval streaks for a second look |
| Bypass or "don't ask again" usage rising | Cut prompt volume first, then disable bypass in managed settings |

The metric set is the author's synthesis. One wrong approval among hundreds of right ones looks identical in the log; the boundary has to catch it.

## End

- [ ] Ship with the boundary, the budget, and the alarms in place.
