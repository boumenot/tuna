---
name: tuna-modeling
description: Create or maintain bounded TLA+ models of Tuna's implementation or proposed designs.
---

# Tuna TLA+ modeling

Use the shared `model-check` workflow when available, the repository
[development lifecycle](../../../docs/development-lifecycle.md), and the
[model guide](../../../docs/model/README.md). The
[source audit](../../../docs/model/source-audit.md) records the source rubric,
model mappings, existing bounds, and known gaps. Do not install skills or
change the shared broker as part of model work.

1. **Map the system.** Pin the source revision and say whether the model
   describes current code or a proposal. Identify actors, inputs, outputs,
   state, ownership, relevant functions and tests. Map each action to code or
   explicitly label it as an environment assumption or abstraction.
2. **Choose atomic steps.** Preserve real transaction, RPC, message delivery,
   process, and lock boundaries. Include relevant concurrent calls, retries,
   lost or delayed replies, cancellation, crashes, recovery, error paths and
   nondeterministic observations. Record omitted paths and platform/kernel
   assumptions. Do not combine steps merely to reduce the state space.
3. **Specify and review.** Review `Init`, every variable's type including
   history variables, actions, `Next`, stuttering, invariants, temporal
   properties, fairness, and deadlocks. Write properties independently of the
   implementation decision where practical. Explain assumptions, bounds,
   constants, symmetry, state constraints, and any restricted scenario;
   never add a restriction merely to make a counterexample disappear.
4. **Check meaning, not just syntax.** Run SANY, the bounded positive cases,
   and relevant deliberate mutations and reachability witnesses using the
   repository harness. Inspect named violation diagnostics, action coverage,
   generated/distinct states, bounds and timing; distinguish a witness from a
   true invariant. Use `check.py --coverage` for families without default
   coverage. Investigate every unexpected counterexample as a possible code,
   model, property or assumption defect.
5. **Connect to implementation.** Reproduce feasible code counterexamples
   as deterministic regressions; use trace/refinement checks only where the
   abstraction and event boundaries make them meaningful. Record cases that
   need separate design work rather than treating a passing finite model as
   proof of the implementation, operating system, or unbounded behavior.
6. **Maintain and report.** Update model-to-code links and model docs when
   code, contracts, assumptions, bounds or checked properties change. Record
   tool version, commands, results, fairness, coverage, timeouts and unrun
   checks. Run short focused checks directly inside Nix on macOS/Linux; run
   full suites, expensive checks and compiles through the installed shared
   Tuna runner. If the broker is unavailable, report the blocker.

Use the existing `.cfg` files and `docs/model/check.py` conventions; an
expected counterexample must name the violated property and match its TLC
exit/diagnostic. Do not weaken existing properties, hide failures, modify
production contracts or install globally without separate authorization.
