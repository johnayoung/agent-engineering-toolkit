# sdlc-leak-audit

Charts the GitHub half of your delivery chain month by month and names the rung whose ratio dropped most. The script behind "Find Where Your Agent Gains Leak Out" in [The Agentic SDLC: Where the Bottleneck Moves When Agents Code](https://jyoung.dev/blog/agentic-sdlc/).

## Run

```bash
./sdlc-leak-audit.sh --repo your-org/your-repo --from 2026-06 --to 2026-11
./sdlc-leak-audit.sh --repo your-org/your-repo --incidents 3,2,4,6   # one per month, oldest first
```

Needs `gh` (authenticated), `jq`, GNU `date`. Defaults: `--to` is the last full UTC month, `--from` three months before it. Pick a window that straddles your agent rollout. Each month costs about six API calls plus one per 100 merged PRs.

## What it reports

- **Chain:** default-branch commits, PRs opened, PRs merged, releases, revert commits, and incidents if you pass them (the post: incidents come from your paging tool, not GitHub).
- **Review signals:** share of merged PRs with no review, median hours to the first human non-author review, median PR size in lines changed.
- **Rung ratios:** PRs opened / commits, PRs merged / PRs opened, releases / PRs merged, plus each ratio's month-over-month change.
- **Leak:** the ratio with the largest month-over-month drop, and the post section that addresses it. It warns when that ratio rests on monthly counts under 10 or a partial month.
- **Signals:** first month vs last, checked against the post's review table (no-review share rising, review time rising with merges, PR size rising with review time) and its release section (reverts or incidents per merged PR rising).

## Caveats

- Counts divided by counts. A falling ratio says where to look, not why.
- Reverts are commits whose message contains `This reverts commit` (the `git revert` default). Hand-written reverts are missed.
- First-review time skips bot reviewers (Copilot, review bots) and is measured from PR creation, so drafts inflate it. GitHub's `review:none` treats a bot review as a review.
- In squash-merge repos each merged PR is one default-branch commit, so PRs opened / commits can exceed 1.
- PR detail (size, review time) is capped at 1000 merged PRs per month by GitHub search; the output says when.

## Grounding

Canonical post: https://jyoung.dev/blog/agentic-sdlc/

- The chain and the "divide each rung by the one above it" method: Demirer, Musolff and Yang, [NBER: Writing Code vs. Shipping Code](https://www.nber.org/papers/w35275) (working paper, not peer-reviewed). Agent effects fall from +240% on commits to +30% on releases.
- Review signals (review time, unreviewed merges, PR size): [Faros AI: The AI Productivity Paradox](https://www.faros.ai/blog/ai-software-engineering) and [Faros AI: The AI Acceleration Whiplash](https://www.faros.ai/blog/ai-acceleration-whiplash-takeaways); first-review wait from [DX: State of AI Impact in Engineering, Q3](https://getdx.com/report/state-of-ai-impact-in-engineering-q3-report/). Vendor telemetry, correlational.
- Instability per merged PR as a release metric: [DORA: 2025 AI Capabilities Model](https://services.google.com/fh/files/misc/2025_dora_ai_capabilities_model.pdf) and the Faros incidents-to-PR ratio. The post marks the release gates as author's judgment.

The script prints no benchmark numbers; every figure in its output comes from your repository.
