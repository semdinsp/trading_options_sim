---
name: track-experiment
description: Use whenever you set up, fork for, tag for, or report on an A/B test, exit test, stop/target test, filter or gating test, parameter grid, screen, lit-review group, or any "does X beat Y" comparison between strategy versions in trading_options_sim. Also use when adding a control arm, writing a decision rule, or reading out experiment results. Experiments are registered with track_experiment before their arms trade.
---

# Experiments in trading_options_sim

track_experiment is the only system of record for experiments here. Tags,
version notes, `docs/experiments/*.md` and memory files don't define or
judge an experiment.

## 1. When this applies

If two or more versions are compared to decide something, it's an
experiment. Register it **before the arms trade**: daily forks, lit-review
groups, exit and stop tests, filter and gate forks, grids, screens.
`compare_from` defaults to the next session, so activating the arms the
same day is fine.

Creating and starting an experiment writes to the live DB. Do it when the
user asked for the experiment or the daily routine (CLAUDEDAILY M6/M6b/M6c)
calls for it, not on your own initiative.

## 2. How to call it

**MCP tools** (this app's server):
- `preview_experiment` (dry run, writes nothing)
- `create_experiment` (draft)
- `start_experiment` (locks the spec)
- `list_experiments`, `get_experiment`, `snapshot_experiment`
- `amend_experiment`, `note_experiment`
- `propose_experiment_conclusion`

There are no conclude, abort or import tools on purpose.

**RPC fallback** against the live node. Use one-shot `--rpc-eval` only,
never `--remsh`. The node name is `trading_option_sim` (no "s"):

```elixir
attrs = %{
  slug: "options-forks-2026-12-01", title: "Forks 2026-12-01", kind: "paired_ab",
  hypothesis: "…", objective: "…",
  analysis_spec: %{metric: "r", cost_basis: "net", session_timezone: "America/New_York",
                   empty_session: "zero", min_sessions: 10, decision_looks: [10, 20]},
  arms: [
    %{label: "C1", role: "control", strategy_version_id: "<control uuid>"},
    %{label: "T1", role: "treatment", strategy_version_id: "<fork uuid>", control: "C1",
      change_description: "adds Below VWAP entry gate"}
  ],
  tags: ["forks"]
}
TrackExperiment.preview_attrs(attrs)        # 1. check arms resolve and health is clean
{:ok, exp} = TrackExperiment.create_experiment(attrs)   # 2. draft
{:ok, exp} = TrackExperiment.start(exp, actor: "claude") # 3. locked
```

Run it as
`elixir --name debugger_$$@Scotts-Mac-mini.local --cookie $(cat ~/.erlang.cookie) --rpc-eval trading_option_sim@Scotts-Mac-mini.local '<code>'`
from this repo's directory (asdf picks the Erlang version there).

## 3. Choosing the spec

- **Metric and cost basis:** only `metric: "r"`, `cost_basis: "net"`
  (`realized_pnl_net / risk_at_entry`). `ExperimentOutcomes.supports?/1`
  rejects anything else at start.
- **Session timezone:** `"America/New_York"`, `session_date_from: :entry`,
  `session_aggregate: :sum`. These are the defaults every experiment here
  uses.
- **empty_session:** `"zero"` for filters, gates, entry timing and
  cooldowns, where the skipped sessions *are* the effect.
  Otherwise `"skip"`, e.g. exit and stop changes on identical entries.
- **session_alignment:** `:pair` by default. Use `:all_arms` only to
  match `stop_ab_report`, which is what `stop-ab-2026-11-27` does.
- **decision_looks:** pre-register them, e.g. `[10, 20]`. With `[]` every
  snapshot is an unplanned look.
- **Floors:** `min_sessions: 10`; `min_closes` 0 or a small floor.

Statistics: `../track_experiment/README.md`, sections "The analysis spec",
"Pooled-arm readouts vs per-pair readouts" and "Health checks".

## 4. Arms

- **Find the real control.** Don't take `parent_version_id` blindly.
  The control is the version the treatment differs from by exactly the
  one change, and it must be active. For a fork of a fork, that's the
  direct parent, not the root. For a new strategy on a control's
  contract, it's that "Control: Always-Long …" version. Read the notes
  ("Fork of <uuid>") and diff `params`/`rules` to confirm.
- Every control is an arm itself (`role: "control"`). Each treatment
  names its own control by label.
- **kind:**
  - `paired_ab`: treatments against named controls; the usual case.
  - `grid`: one parent with parameter steps, e.g. stop rungs.
  - `screen`: candidate symbols or pools with verdicts.
  - `randomized_split` and `observational` exist but are rarely right
    here.
- **group:** treatments that apply the *same* change to different
  parents share a `group`, e.g. `"below-vwap"`. A group is judged as one
  item.

## 5. After it starts

- **Protected arms:** don't retire, deactivate or promote an arm
  mid-test. Check `TrackExperiment.protected?(version_id)`. The
  auto-retire, auto-promote, LifecycleReview and MCP retire paths
  already skip arms.
- **Readouts:** `ExperimentSnapshotWorker` snapshots every running and
  ready experiment at 21:15 UTC. You can also call `snapshot_experiment`
  or open the `/experiments` pages.
- **Per pair, not pooled:** every treatment is judged against its own
  control, and a group averages those pair differences per session.
  Don't hand-build a readout that pools all treatments against all
  controls: parent mix swamps the change, and the sign can flip.
- **Concluding is the user's call.** Use `propose_experiment_conclusion`
  with the outcome and the reason. Concluding and aborting happen in the
  UI. To record something without changing the locked spec, use
  `amend_experiment` or `note_experiment`. To change the design, start a
  linked experiment (`parent_experiment_id`).

## 6. Anti-patterns (real ones from this repo)

- **A decision rule written only in version notes.** CLAUDEDAILY M6 used
  to have forks carry "judged at ≥ 10 sessions…" in notes. Put the rule
  in `analysis_spec`.
- **An experiment recorded only in markdown or memory.**
  `docs/experiments/options-exit-test-2026-10-27.md` and the
  A/B-groups memory list (`Roll-DTE-AB`, `Cost-Fork-*`, …) are legacy. 8
  of those groups had to be registered after the fact on 2026-11-29.
- **A pooled-arm readout.** trading_system's exit-test-2026-10-02 pooled
  readout said +4 to +7.5 bps. Per pair, the same runs gave −5.7 to −1.2.
- **Calling a result from one session**, or from a look that wasn't
  pre-registered. Wait for the decision looks; below them the answer is
  "too early".
- **Retiring a "loser" that is the control of a running experiment.**
  Check `protected?` first.

Legacy tag-tracked groups that are still running (tags like `TP-SL`,
`Vol-AB`, `Experiment-Hold`) keep their protection until they end. Don't
bulk-import them; `TrackExperiment.import_experiment/1` is a UI action,
taken when the user asks.
