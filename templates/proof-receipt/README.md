# proof-receipt

Runnable version of the proof gates in [Proofs for Agent-Written Code: What “Verified” Actually Buys You](https://jyoung.dev/blog/proofs-verifier-agent-written-code/). Point it at a branch that claims "verified" and it prints a receipt with one line per meaning of the word: acceptance, binding, fidelity. Bash + POSIX awk + git, no other dependencies.

**It runs your build.** Acceptance means running the repo's own checker (`lake build`, `dafny verify`, `verus`, `cargo kani`). Only point it at code you are willing to build, and run it in CI from a checkout the agent cannot write to.

**It never earns fidelity.** No script can say a spec means what you wanted. The receipt lists the clauses a named human still has to review.

## Usage

```bash
./proof-receipt.sh --base origin/main /path/to/repo
./proof-receipt.sh --no-run .                          # statement diff + assumption scan only
DAFNY=/opt/dafny/dafny ./proof-receipt.sh --dafny-target dfyconfig.toml .
./proof-receipt.sh --verus-cmd 'cargo verus verify --' .
```

| Flag | Meaning |
| --- | --- |
| `--base REF` | Diff against the merge-base with REF (default: first of `origin/HEAD`, `origin/main`, `origin/master`, `main`, `master`). Head is the working tree, uncommitted and untracked files included |
| `--no-run` | Skip the checkers. Acceptance and the tool audits then read NOT EARNED / NOT CLEAN |
| `--allow-axiom NAME` | Extend the Lean allowlist (default `propext Classical.choice Quot.sound`) |
| `--dafny-target PATH` | What to verify and audit (default: root `dfyconfig.toml`, else the changed `.dfy` files) |
| `--dafny-arg ARG` | Extra `dafny verify` option such as `--allow-warnings`. It loosens the checker, so the report prints it |
| `--verus-root PATH` | Crate root (default `src/lib.rs` or `src/main.rs` if it uses `verus!`/`vstd`) |
| `--verus-cmd CMD` | Acceptance command; the audit reruns it with `--no-cheating` appended |
| `--kani-cmd CMD` | Default `cargo kani` |

Binaries come from `PATH` or the `LAKE`, `DAFNY`, `VERUS`, `CARGO` env vars. Exit `0`: acceptance earned, trusted base clean, binding earned (fidelity is still open). Exit `1`: anything less. Exit `2`: usage or environment error.

## What each receipt line checks

| Line | Earned when |
| --- | --- |
| `acceptance` | Every checker whose files the change touches ran and passed. A missing tool reads `NOT EARNED ... not installed`, never a pass |
| `trusted base` | No assumption added in the diff, every tool audit clean, no checker config touched (`lakefile`, `lean-toolchain`, `dfyconfig.toml`, `rust-toolchain`, CI workflows, verifier lines in `Cargo.toml`) |
| `binding` | Acceptance earned, trusted base clean, and no theorem / `requires` / `ensures` / harness statement removed, weakened, rewritten, or made trivial since base |
| `fidelity` | Never by this script. Lists every new or changed clause for a human |

Per tool:

| Tool | Acceptance | Trust audit |
| --- | --- | --- |
| Lean | `lake build` | `#print axioms` on every theorem in the changed files, run on a copy outside the repo; any axiom outside the allowlist fails, and so does a theorem with no axiom report |
| Dafny | `dafny verify` (warnings fail it, Dafny's default) | `dafny audit`, re-run on a `git archive` of the merge-base; findings already present at base count as the existing trusted base, new ones fail |
| Verus | the verus command | same command with `--no-cheating` |
| Kani | `cargo kani` | fails if unwinding assertions are turned off in the command or repo config |
| TLA+ | not counted | noted only: TLC checks a finite model of the design, not the code |

Assumption scan on added lines: Lean `sorry`, `admit`, `axiom`, `native_decide`, `decide +native`, `debug.skipKernelTC`; Dafny `assume`, `{:axiom}`, `{:verify false}`, `{:extern}`; Verus `external_body`, `external_fn_specification`, `assume_specification`, `axiom fn`, `assume(`, `admit(`; Kani `kani::assume`, `kani::any_where`, `no-unwinding-checks`.

Statement diff rules: a dropped `ensures` or harness assertion is WEAKENED; an added `requires` or `kani::assume` is WEAKENED (it narrows what is proved); a clause both dropped and added is REWRITTEN; a changed Lean statement is CHANGED, because direction cannot be decided mechanically. `ensures true` and a Lean statement ending `: True` are TRIVIAL. All five block binding. An added `ensures` is STRENGTHENED and does not block.

## Limits

- The extractors are text heuristics, not parsers. They read declaration headers up to the body brace. Lean covers `theorem` and `lemma`, not Prop-valued `def`. A moved declaration shows as REMOVED in one file and NEW in another. A formatting-only edit is ignored (whitespace is stripped before comparing); a renamed identifier is not.
- Dafny targets default to the changed files, so callers in other files are not re-verified unless you pass `--dafny-target`.
- A Lean `private` theorem prints under a mangled name. Its axiom audit then reports "no axiom report" and fails closed.
- REWRITTEN and CHANGED mean "a human compares these", not "weaker".

Dogfooded 2026-12-21. Exercised for real: Dafny 4.11 (verify, audit, base re-audit) on `dafny-lang/libraries` and the statement diff on real Lean (`leanprover-community/batteries`) and Verus (`verus-lang/verus` examples) history. **Not executed: the Lean, Verus, and Kani run paths.** No Lean toolchain or Kani install was available, and the Verus release binary needs a newer glibc than the test host had. On those repos the receipt reported the tool as not installed, as designed.

## Grounding

Canonical post: https://jyoung.dev/blog/proofs-verifier-agent-written-code/

- Three surfaces, checked in sequence (acceptance, binding, fidelity): Vempaty et al., Verified but Vacuous. Their 99.1% acceptance vs 1.9% binding comes from one Dafny pipeline on HumanEval. It shows the gap; it does not describe every tool.
- Gaming routes the scan and statement diff look for: weakening the theorem statement, leaving a `sorry`, introducing an axiom (Ganguly et al.); `assume(false)`/`sorry` and `ensures true` (Bursuc et al., vericoding benchmark).
- Lean allowlist of three axioms: Vero's grader (Ye et al.). `#print axioms` and `native_decide` trusting the compiler: Lean Language Reference. A sorry-token scan that `#print axioms` beat: Vamshi and Yang (one prover, one Lean version).
- `dafny audit` and bodiless declarations with `ensures`: Dafny User Guide. `--no-cheating`, `external_body`: Verus guide, assumptions and trusted components. Kani is sound only if all unwinding assertions pass: Kani book, Soundness. TLC models are finite instances of a design: Lamport.
- Frozen statement, checker outside the agent's write path, no self-reported success: Ganguly et al. One mutant per `ensures` clause: PDD Kit (Lavaee and Philipose). The trivial-input probe: Lahiri, Intent Formalization. No LLM sign-off on formalization: Ammanamanchi et al.
- The receipt format and the new-assumption diff are the author's operationalization of those sources, not a format any source prescribes.
