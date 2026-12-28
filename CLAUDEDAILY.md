# CLAUDEDAILY.md

The daily operating routine for `trading_options_sim`, the options
paper-trading sim. It has two parts, run at different times:

- **Market-open routine.** Check that the app came through the night
  healthy, then do the three jobs below.
- **Market-close routine.** Check that today's positions were flattened,
  every batch and rollup job finished, then post the day's summary.

Modelled on `../trading_system/CLAUDEDAILY.md`, but much smaller: this
app has three cron jobs, no deploy batches, no replay screen and no shared
position cap.

## The three jobs

Everything else here is health checks and reporting around these:

1. **Create new discovery strategies.** Every morning: forks of what is
   working (M6), new ideas that aren't forks (M6c), and, on Mondays and
   Wednesdays, the literature (M6b). Every one is activated at once.
2. **Promote promising strategies to quarantine.** The 07:00 job does
   most of this on trade count and P&L. This routine also promotes by
   hand any discovery version with a per-session edge that the job's
   20-trade floor misses (M5c).
3. **Put the best in front of trading_live.** Rank quarantine on
   per-session evidence, before and after costs, and keep a short,
   tagged list of the versions that are ready for a live look (M5d).
   Moving one to `test_portfolio`, which is what trading_live imports,
   stays the user's call.

Retiring is the 07:00 job's and LifecycleReview's job, not this
routine's (M4).

**Where the evidence is today (2026-11-04).** Of 102 discovery versions
with at least 5 sessions, 1 has a per-session edge before costs and none
after. Of 127 quarantine versions, 21 have one before costs and 2 after.
The edge is in quarantine and the cost is the spread, so the work that
pays most is (a) getting the 2 to trading_live and (b) forking the other
19 to trade more cheaply (M6, source 1).

**If asked to "run CLAUDEDAILY.md" without saying which routine, ask.**
The open routine writes (forks, activations). The close routine only
reads, except for one recovery step (C2).

**This file must match the code.** If a function, field or time here
stops matching the app, fix the file in the same PR.

---

## Schedule (all times UTC)

| Time | What runs | Notes |
|---|---|---|
| 07:00 | `QuarantineEligibilityWorker` (Oban cron) | Counts yesterday's quarantine days, auto-promotes discovery → quarantine, auto-retires failing quarantine versions. |
| 13:00 (weekdays) | `ContractRollWorker` (Oban cron) | Moves flat monitors whose contract is inside its expiry window (DTE ≤ 1), or whose `atm_offset` strike has drifted 2+ strike-grid steps from today's target (since 2026-11-23, to share IBKR lines), onto a fresh contract, and flat combos whose expiry or strikes have moved; deactivates a version whose pinned `fixed_expiry` is spent. It looks the new contract up first: if the lookup fails for a reason that may clear (no pre-market spot, hub unavailable), the monitor stays on its old contract ("kept"). |
| 14:45 (weekdays, only if 13:00 kept monitors) | `ContractRollWorker` retry (one-shot Oban job, args `retry`) | Retries just the kept symbols after the open. Anything still kept waits for the next morning's roll. |
| 13:30 | US options market opens (EDT; 14:30 during EST) | |
| ~19:49 | `EodCloser` flattens open positions | 11 min before each exchange's close. Versions with `overnight_hold: true` are exempt. |
| 20:00 | Market closes (EDT; 21:00 during EST) | |
| 21:00 | `PerformanceSnapshotWorker` (Oban cron) | Writes one `PerformanceSnapshot` per version with closed runs. Cancels itself if a version that traded got no snapshot. |
| 21:15 | `ExperimentSnapshotWorker` (Oban cron) | Stores a `TrackExperiment` readout snapshot for every running or ready experiment, through the last closed New York session (`TrackExperiment.snapshot_all/1`). Logs and skips an experiment that fails; never retried. Then refreshes `LiveImprovements` (the Active page panel and the navbar "Live ↑N" marker). |

**After the clocks change (from 2026-11-01)** the market closes at
21:00 UTC, the same minute the snapshot runs. The `EodCloser` flatten
at ~20:49 UTC still finishes first, but there's little margin, so check
C1 closely during EST.

**Oban cron doesn't backfill.** If the node is down at 07:00 or 21:00,
that day's job never runs. Both routines check for this.

**Run the open routine** after 07:00 UTC and ideally before 13:30 UTC,
so new forks are running at the open. **Run the close routine** after
21:00 UTC, once the snapshot job has had its chance to run.

---

## Before anything else

1. **Talk to the running node over RPC from a separate throwaway node.**
   Never start a second instance (`mix run`, `iex -S mix`) and never
   `iex --remsh`: ending a remote shell can stop the real node. The node
   is registered as **`trading_options_sim`** on **m6-mini.local** (it moved there
   from Scotts-Mac-mini on 2026-12-20, when it was `trading_option_sim`):

   ```sh
   elixir --name dbg$$@m6-mini.local --cookie $(cat ~/.erlang.cookie) \
     --rpc-eval trading_options_sim@m6-mini.local '<Elixir code>'
   ```

   Start the eval'd code with `Logger.configure(level: :info)` to hide
   the SQL debug logs. For anything longer than one line, write a `.exs`
   file in your scratchpad and run `Code.eval_string(File.read!(path))`.
   `epmd -names` lists the running nodes, and the web UI is on port 4013.

2. **Read-only first.** Everything is a query except: promotion to
   quarantine (M5c), the live shortlist's tags and ratings (M5d), new
   strategies (M6, M6b, M6c) and the snapshot recovery (C2). Never write
   live data in a step that doesn't say to.

3. **Shared libraries are pinned to release tags** in `mix.exs`
   (`trading_core`, `ib_portfolio`, `trading_contract`, `app_status`), so
   a sibling checkout's state doesn't affect this app. After pulling a
   change to a tag, run `mix deps.get` before you compile or restart.

4. **Guard `MonitorRegistry` selects on the key's first element.**
   Every key is a 2-tuple: monitors use `{version_id, contract_or_symbol}`
   (ContractMonitor and ComboMonitor), while the price feeds use
   `{:ibkr_live, occ}`, `{:underlying, sym}` and `{:polygon, sym}`. Match
   the tuple and guard its first element:

   ```elixir
   Registry.select(TradingOptionsSim.MonitorRegistry,
     [{{{:"$1", :"$2"}, :"$3", :_}, [{:is_binary, :"$1"}], [{{:"$1", :"$2", :"$3"}}]}])
   ```

   A match head of plain `{:"$1", :_, :_}` binds the whole tuple, so
   `is_binary(:"$1")` then matches nothing. The guard keeps the feed
   processes out, but combo monitors still pass it. Before calling a
   matched pid, check its kind (a contract key looks like
   `"SYM:exp:strike:R"`, a combo key is the bare symbol). A loose
   select that called the feed processes once crashed 50 of them.

---

## Market-open routine

Order: M0 → M1 → M2 → M3 → M4 → M5 → (M5b) → M5c → M5d → M6 → M6c →
(M6b) → M7. Promotion and the shortlist come before forking, so the
forks start from today's evidence. Two steps only run on some days:
- **M5b** (the weekly risk-control review): on the first trading day of
  each week, before forking in M6.
- **M6b** (the literature review): every Monday and Wednesday, after M6.
  If either day is a market holiday, run it on the next trading day
  instead.

Stop and report if M0 or M1 finds the app unhealthy: forking onto a
broken app only hides the problem.

### M0 — Is the app up?

- `epmd -names` lists `trading_options_sim`, and something is listening
  on port 4013.
- Note the boot time (`:erlang.statistics(:wall_clock)`). A restart
  overnight is normal, but every later step should account for it.

### M1 — Did the monitors come back?

Each active version (`activated_at` set, `deactivated_at` nil, not
deleted) should have one `ContractMonitor` per pool member.

```elixir
import Ecto.Query
alias TradingOptionsSim.{Repo, Sim}
active = Sim.list_active_strategy_versions()
expected = active |> Enum.map(&length(Sim.get_target_pool!(&1.target_pool_id).target_pool_members)) |> Enum.sum()
IO.inspect({length(active), expected, Registry.count(TradingOptionsSim.MonitorRegistry)})
```

- The registry count includes some non-monitor processes, so expect it
  to be close to `expected`, not exactly equal.
- If it's well short, `SimReactivator` may still be working through
  activation; after hours each contract lookup can take ~10 s. Check
  again a few minutes later. If the count isn't rising, look for
  `SimReactivator` / `SimActivator` warnings, especially
  `hub_unavailable` (trading_hub not answering).
- About a minute after a boot, the log has a `HubLineSweep:` line: the
  release of trading_hub option lines the previous process left behind
  (an abrupt stop skips the listeners' own release). Report its counts.
  A `could not list` or `unreachable` warning means it didn't run;
  report it, since the old lines then stay up until the next restart.
- `activated_at` must **not** have moved to the boot time. Since PR
  #108 a restart leaves it alone. If every active version shows the
  boot time again, that fix has regressed. Stop and report.

### M2 — Did the overnight jobs run?

```elixir
Repo.all(from j in Oban.Job, where: j.inserted_at > ago(36, "hour"),
  order_by: j.scheduled_at,
  select: {j.worker, j.state, j.scheduled_at, j.completed_at, j.errors})
```

Expect, all `completed`:
- yesterday's 21:00 `PerformanceSnapshotWorker`
- yesterday's 21:15 `ExperimentSnapshotWorker` (its log line gives snapshots written and any that failed)
- today's 07:00 `QuarantineEligibilityWorker`
- today's 13:00 `ContractRollWorker` (weekdays; if the routine runs before 13:00, yesterday's). Its log line says how many monitors it rolled, which it kept on their old contract (and why), and which versions it deactivated. If it kept any, expect a 14:45 retry job with a `(retry)` log line; a symbol kept by both is still on its old contract and needs a look (re-activate after the open, or check the hub has its spot).

| You see | Meaning | Do |
|---|---|---|
| Snapshot job `cancelled` | A version closed runs in the last 24 h but got no snapshot. Its snapshot window, which starts at `activated_at`, is wrong. | Check `activated_at` on the versions that traded. Report; don't re-run the job, since it would duplicate the snapshots it did write. |
| A job missing entirely | The node was down at its cron time. | Quarantine job: tell the user; running `Sim.run_quarantine_eligibility_check(date)` for the missed date is a write and needs their OK. Snapshot job: see C2. |
| `retryable` / `discarded` | The job raised an error. | Report the `errors` text. |

`Sim.cron_worker_health/0` returns the same picture; it's what the
System Performance page shows.

### M3 — Anything left over from yesterday?

```elixir
today = DateTime.new!(Date.utc_today(), ~T[00:00:00])
Repo.all(from r in TradingOptionsSim.Sim.SimRun,
  join: v in assoc(r, :strategy_version),
  where: r.status == "open" and not is_nil(r.entry_at) and r.entry_at < ^today,
  select: {v.id, v.overnight_hold, r.symbol, r.entry_at})
```

- An open position from a previous day on a version with
  `overnight_hold: false` means `EodCloser` missed it. Report it. One
  known cause: an entry filled on the closing tick (`entry_at` at
  exactly the close, e.g. 20:00:00 UTC), after the ~19:49 flatten pass
  had already run. This was seen on 2026-09-30, on 5 QQQ positions.
- Open runs with **no** `entry_at` are monitors waiting for an entry.
  That's normal and fine.
- Don't call `Sim.exclude_runs/2` (reasons `stale_ibkr_data`,
  `orphaned_position`, `duplicate_entry`) without the user's OK. It
  changes every score.

### M4 — What did the lifecycle job change overnight?

Check for versions with `quarantine_started_at` or `retired_reason`
set in the last 24 h, and list them in the summary.

- **Never downgrade a version by hand, and never promote one except
  discovery → quarantine under M5c's bar.** Everything else
  (`test_portfolio`, unretire, retire) is the user's call.
- Gate values: discovery → quarantine needs ≥ 20 closed runs (with an
  entry) and realized P&L ≥ 0. Quarantine → retired needs ≥ 20
  quarantine trading days and a loss/win ratio > 2.0.
- **Nothing is retired automatically before it has traded on 15
  distinct days** (`Sim.min_trading_days_to_retire/0`, since
  2026-10-22). Calendar age doesn't count: a version 120 days old that
  traded on 14 of them stays. This applies to both the quarantine job
  and LifecycleReview. Before it, LifecycleReview retired discovery
  losers after only 3 sessions.
- **LifecycleReview** runs right after the 07:00 job
  (`TradingOptionsSim.LifecycleReview`). It looks at active discovery
  versions with at least 30 trades and negative net P&L, and at failing
  quarantine versions.
  - If one trend x vol regime cell was profitable (at least 15 trades
    over at least 2 sessions, net > 0), it forks the version with an
    entry gate on that regime (tag `Regime-Gated-Fork`) and retires the
    parent (`retired_reason: "lifecycle_review"`). Otherwise it just
    retires the parent. Retired, not deactivated, since 2026-10-08, so
    losers leave /candidates and the leaderboards; unretire + activate
    reverses it.
  - It never touches live-linked or `test_portfolio` versions, controls,
    `Noise-Baseline` or `od:slope-hold`.
  - Mode is `config :trading_options_sim, :lifecycle_review_mode`.
    `:dry_run` (the default) only logs a line like
    `LifecycleReview (dry_run): N regime forks, M retirements`.
    Report the planned actions; switching to `:apply` is the user's call.
- Live-linked versions are now excluded from automatic retirement
  (2026-10-03). Quarantine failure is judged on NET P&L, and losses with
  zero wins count as failing.
- Always-long controls (strategy name contains "Control") are excluded
  from quarantine retirement too (2026-10-12): they are the baselines and
  are expected to lose a little. Since 2026-10-15 they are also never
  promoted from discovery to quarantine. Controls promoted before that
  stay in quarantine unless the user moves them.

### M5 — Rank the discovery leaderboard

```elixir
Sim.full_universe_version_metrics()
```

This returns one row per discovery/quarantine version, computed fresh
from runs. Several numeric fields (`cost_margin`, the `mean_daily_r*` /
`sd_daily_r*` statistics) are `Decimal`s, so convert them before doing
arithmetic. The fields to rank on:

| Field | Meaning |
|---|---|
| `n_closes` | Closed, non-churn, non-excluded trades (`scored_runs` is the same number). Below 30 the gate `N` fails; treat any ranking on fewer than 30 trades as noise and say so. |
| `lcb95` | Lower 95% bound of expectancy in R. The main ranking key: positive means the edge probably survives the sample size. |
| `scored_expectancy_r`, `final_score` | Mean R per trade, and R per capital-hour (scaled by 10^6). Use them to break ties, not to rank on alone. |
| `cost_margin` | Expectancy minus round-trip commission. Below 0 means the edge doesn't cover costs. |
| `exit_reason_histogram` | Gate `X` fails when forced exits (`eod_flatten`, `expiry`, `stop_loss`, `take_profit`, `max_hold`) are 70% or more of real exits: the "edge" may just be the stop or the flatten. Mostly `rule_exit` is healthy and passes. |

R's denominator depends on direction (the row's `r_denominator`): a long
uses the premium paid, a short its Reg-T naked margin (since 2026-10-19,
`Sim.compute_short_risk_at_entry/6`). Short R is therefore much smaller
per trade than long R, but both mean net P&L per dollar of capital. The
85 short runs entered before then were backfilled to the margin basis on
2026-10-17 (old value kept in `context["risk_at_entry_premium_basis"]`).

**Multi-leg combos** (credit verticals and iron condors since
2026-10-18, long straddles since 2026-12-28) are a third basis: `r_denominator` `"max_loss"`. The
version's `option_leg_config["multi_leg"]` names the `structure`
(`put_credit_spread`, `call_credit_spread`, `iron_condor`,
`long_straddle`); a
`ComboMonitor` trades all its legs together. A combo run's
`entry_price`/`exit_price` are the **net credit** per share, its
`risk_at_entry` is the structure's max loss (width − credit) × 100 × qty,
and its legs are in `sim_run_legs` (one fill per leg, with `leg_index`).
The run's own `strike`/`right` are only the primary leg, so read
the legs before describing the position. Combos never promote to
trading_live (`PromotionExport` refuses them). Compare a combo against
the naked short on the same pool, not against the long control.

A `long_straddle` buys the at-the-money put and call and is the one
combo with `direction: "long"`: its `entry_price`/`exit_price` are the
**net debit** and its max loss is that debit. Flat combos are re-resolved
by the morning contract roll, so their strikes and expiry follow the leg
config until they enter.

**Time stop:** `params["max_hold_sessions"]` (single-leg and combo)
closes a position after that many US sessions, exit reason `max_hold`
(`TradingOptionsSim.HoldLimit`). It needs `overnight_hold: true` to ever
fire. Versions export with it.

**Rank by session, before and after costs** (since 2026-10-22, from
trading_live's review). `lcb95` above is per *trade*, and same-day
trades on one underlying aren't independent, so it overstates the
evidence. Each row also carries per-session sufficient statistics on
three cost bases, one observation per UTC exit date (`daily_r` is the
**sum** of that day's R, per `0_SPEC.md`):

| Fields | Basis |
|---|---|
| `mean_daily_r_mid`, `sd_daily_r_mid` | Before costs: mid-to-mid, slippage and commission added back. |
| `mean_daily_r`, `sd_daily_r` | As simulated (the published, net R). |
| `mean_daily_r_touch`, `sd_daily_r_touch` | Every fill pays the full half-spread, plus commission. |

Compute the one-sided 90% bound yourself, `mean − 1.2816 × sd / √n_sessions`
(the spec's `lcb90` z). A strategy has an edge only if the **mid** bound
is above zero; it is worth promoting only if the **net** bound is too.
Report the touch bound alongside. `cost_share` is the share of the mid
edge the costs take; `quote_fill_share` how much of the evidence had a
real quote. Ignore any version with fewer than 10 sessions for
promotion, and with fewer than 5 for anything.

M5c, M5d and M6 all rank on these bounds, so compute them once:

```elixir
f = fn nil -> nil; %Decimal{} = d -> Decimal.to_float(d); x -> x end
lb = fn m, s, n -> if n && n > 1 && m && s, do: f.(m) - 1.2816 * f.(s) / :math.sqrt(n) end
rows =
  for r <- Sim.full_universe_version_metrics(), (r.n_sessions || 0) >= 5 do
    n = r.n_sessions
    Map.merge(r, %{
      lb_mid: lb.(r.mean_daily_r_mid, r.sd_daily_r_mid, n),
      lb_net: lb.(r.mean_daily_r, r.sd_daily_r, n),
      lb_touch: lb.(r.mean_daily_r_touch, r.sd_daily_r_touch, n)
    })
  end
```

The row's id is `strategy_version_id` and its name `strategy_name`.

**Luck count.** At a 10% one-sided bound, about 10% of the versions you
look at clear it by chance. Say how many cleared and how many luck
alone would give. On 2026-11-04, 21 of 127 quarantine versions cleared
the mid bound and 2 cleared net, against about 13 that luck alone
would give. That is weak evidence, which is why M5d needs a version to
stay on the list, not just appear once.
The spread, not commission, is the cost here: 1-lot commission is
~0.001R on a 45-DTE premium.

The `/candidates` page shows the same rows with the nine gate letters
(N S E D X C R G T). The gates are advisory and never block anything.

Compare each family against its control (the "Control: Always-Long …"
version on the same pool). A strategy that doesn't beat buying the
option and holding it has no edge, however it ranks.

Experiments are judged in track_experiment, never from tags, notes or
memory. Read each one's latest snapshot (the `/experiments` pages, or the
MCP `list_experiments` / `snapshot_experiment` tools). It compares each
treatment with its own control, session by session, from the
experiment's `compare_from`. See the `track-experiment` skill.

*Legacy:* tag-tracked A/B groups from before track_experiment (tags like
`TP-SL`, `Micro-Filter-AB`, `Vol-AB`) that are still running are compared
only on runs from the group's start date onward.

### M5b — Weekly risk-control review (first trading day of the week)

Read-only, except for one write: re-tagging. The goal is to keep the
default stop/target honest. A stop or target that never fires does
nothing, and one that fires too often turns a good entry into a loss.

**Current default:** `percent_of_entry`, stop 10% / take-profit 20%
(set 2026-10-02). The earlier 15% / 25% almost never fired on 45-DTE
options held intraday (VWAP Spread Reversion Put: 0 of 43 exits).
When this review recommends a new default, change this line in a PR.

**Methods available:**

| Method | Levels from | Keys |
|---|---|---|
| `percent_of_entry` | a fixed % of the premium | `stop_loss_percent`, `take_profit_percent` |
| `volatility_multiple` | the premium's implied daily move (IV) | `sl_vol_mult`, `tp_vol_mult`, plus the two percents as fallback |
| `atr` (since 2026-10-22) | k × the underlying's daily ATR(14) × the entry delta, from trading_signal | `sl_atr_mult`, `tp_atr_mult`, plus the two percents as fallback |

An `atr` run records `atr`, `atr_premium_daily_vol` and any
`risk_fallback_reason` (`no_atr`) in its context, so an A/B review can
drop the runs that fell back. `atr` versions are **not promotable** yet:
trading_live has no ATR source for option stops, and the export refuses
them.

1. **How often each setting fires.** Over the last 5 sessions, group
   closed, entered runs by their version's risk settings (method, SL%,
   TP%, ratchet/trailing, or none). For each group report:
   - trades;
   - share of exits by `stop_loss`, `take_profit`, `rule_exit` and
     `eod_flatten`;
   - net P&L per trade.

   ```elixir
   since = DateTime.add(DateTime.utc_now(), -7 * 86_400, :second)
   Repo.all(from r in SimRun, join: v in assoc(r, :strategy_version),
     where: r.status == "closed" and not is_nil(r.entry_at) and is_nil(r.excluded_reason) and r.exit_at >= ^since,
     group_by: [fragment("?->'risk_controls'", v.params), fragment("?->'exit_strategy'", v.params), r.exit_reason],
     select: {fragment("?->'risk_controls'", v.params), fragment("?->'exit_strategy'", v.params), r.exit_reason,
              count(r.id), sum(r.realized_pnl_net)})
   ```

2. **The experiments built to answer this.** Read the latest snapshot
   of each running or ready risk-control experiment in track_experiment,
   e.g. `stop-ab-2026-11-27`. A new risk-control test is registered as an
   experiment before its arms trade (see the `track-experiment` skill).
   *Legacy* tag-tracked groups from before track_experiment, while
   their arms still trade, each compared against its parent and only
   from its compare-from date:
   - `Exit-Var`: SL10/TP15, SL8/TP25, Ratchet 15/8 and new exit rules;
   - `RC-Added`: SL10/TP20 vs. the same strategy with none;
   - `Vol-AB`: volatility_multiple vs. fixed percent;
   - `TP-SL improved` vs. `TPSL-none`, where both arms are still active.
3. **Versions still without risk controls.** List active versions whose
   `params` have neither `risk_controls` nor `exit_strategy`, other than
   the always-long controls. Tag any new ones `NO Risk Controls`; that's
   this step's only write. Each gets a risk-controls fork in M6.
4. **Recommend.** Give the best-practice settings the data supports,
   per family if they differ (reversion vs. momentum, puts vs. calls),
   with the evidence (n, fire rates, net per trade). Flag anything
   decided on fewer than ~30 trades per arm as provisional. Changing
   the default is the user's call: propose it, don't apply it.

### M5c — Promote strong discovery versions to quarantine

**This step writes.** The 07:00 job promotes on ≥ 20 closes and
P&L ≥ 0, with no significance test. That lets in luck, and it holds back
low-frequency versions with a real edge until they reach 20 trades.
Promote by hand any **discovery** row from M5 that meets **all** of:

- **Sample:** ≥ 10 sessions. No trade-count floor: this is what the
  job misses.
- **Edge:** mid and net per-session bounds > 0, `cost_margin > 0`, and
  net `realized_pnl > 0`.
- **Exits:** gate `X` passes (the edge isn't the stop or the flatten).
- **Pool:** a `target_pool_id` (the call returns
  `{:error, :no_target_pool}` otherwise).
- **Not excluded:** controls (name contains "Control"), `Noise-Baseline`,
  versions tagged `Experiment-Hold`, arms of a running or ready
  tracked experiment (`TrackExperiment.protected?(id)`; the MCP
  `list_experiments` tool lists them), an arm of a *legacy* tag-tracked
  A/B group still running (see the A/B memory; legacy groups only, new
  experiments are in track_experiment), and versions on a noise signal.
  Promoting one arm of an experiment changes how it's judged mid-test.
- **At most one per strategy per day,** the one with the best net bound,
  and at most 3 a day. If more qualify, list the rest.

```elixir
v = Sim.get_strategy_version!(id)
{:ok, v} = Sim.set_strategy_version_notes(v, (v.notes || "") <>
  "\n\n#{Date.utc_today()} M5c manual promotion: #{n} sessions, #{c} closes, " <>
  "session lcb90 mid #{m} / net #{ne} / touch #{t}, net P&L $#{p}.")
{:ok, _} = Sim.promote_strategy_version(v, "quarantine")
```

`POST /api/v1/versions/:id/promote {"to": "quarantine"}` does the same.
Promotion resets `quarantine_trading_days` to 0; the version keeps
trading unchanged.

Expect 0–2 a day. On 2026-11-04 none qualified (the best discovery
version had 7 sessions). Nothing qualifying is a normal result: say so.

### M5d — The live shortlist (put the best in front of trading_live)

**This step writes tags and ratings only.** trading_live imports a
version only from `test_portfolio`, through the "Promote
trading_options_sim version id" box on its Strategy Monitor page.
Moving a version to `test_portfolio` is the user's call. This step makes
that call easy: a short, current, evidenced list.

**A quarantine version is on the shortlist when all of these hold:**
1. **Sample:** ≥ 10 sessions and ≥ 20 closes, counted from its creation
   date (its parent's results are in-sample for it, since every fork
   here is a variant in a sweep).
2. **Edge:** mid and net per-session bounds > 0. Report touch too; a
   touch bound > 0 is the strongest case.
3. **Exits:** gate `X` passes.
4. **Exportable:** `TradingOptionsSim.Sim.PromotionExport.build(id)`
   returns `{:ok, _}`. It refuses versions with no `risk_controls`,
   `atr` stops and combos other than long straddles (which run on paper
   only in trading_live). A refused version with an edge needs a
   promotable fork (M6, source 1), not an exception.
5. **Not a duplicate:** not a sibling of a `test_portfolio` or
   live-linked version that takes the same trades (the XLE VWAP Trend
   variants are one bet; so are the Slope Momentum Put forks). Of a
   family, list only the best. trading_live also checks correlation
   against what's live.
6. **Stays:** it was on the list at the previous run too, or its net
   bound is above 0.01R. A version that clears once by a hair is a
   watch item, not a candidate.

**Writes:**
- Tag each version on the list `live-candidate` and rate it 5★
  (`Sim.set_strategy_version_rating(v, 5)`; ratings are advisory and
  change no behaviour). `/candidates` shows both; `/active_strategies`
  shows the rating and `/strategy_versions` the tag. No version had a
  rating before 2026-11-04, so a 5★ means this list unless the user
  rates by hand.
- Remove the tag from a version that has dropped off, clear its rating
  (`Sim.set_strategy_version_rating(v, nil)`) if it is still the 5★ this
  step set, and say why it dropped. There's no remove-by-name call:

  ```elixir
  v = Sim.get_strategy_version!(id)
  Sim.put_strategy_version_tags(v, for(t <- v.tags, t.name != "live-candidate", do: t.id))
  ```
- Never change the stage. The `test_portfolio` versions and live-linked
  ones are listed separately, with their bounds since promotion, so the
  user can see whether live is getting what the sim promised. "Since
  promotion" means since `test_portfolio_at` (set when the version
  entered test_portfolio; backfilled for older versions from their first
  test_portfolio snapshot, so it's the end of that day). Not
  `promoted_at`: that field is for imports from trading_system and is
  always nil. `live_linked_at` is when trading_live first linked it.

**Report each candidate** with: id, name, sessions, closes, the three
bounds, net P&L, the luck count from M5, the family it stands for, and
the two calls the user would make:

```
trading_options_sim:  POST /api/v1/versions/<id>/promote {"to": "test_portfolio"}
trading_live:         Strategy Monitor → "Promote trading_options_sim version id" → <id>
```

The export carries `session_evidence` (date, `n`, `r_mid`, `r_net`,
`r_touch`), which trading_live asked for as quarantine evidence.

**Near misses** (mid bound > 0, net ≤ 0) go in the report too: they
have an edge the costs take. They are M6's first fork source.

On 2026-11-04 the shortlist would be one version: `01a10c03` "Lit: TICK
Exhaustion Reversal Put [Confirm30]" (13 sessions, 28 closes, mid
+0.010, net +0.003, touch −0.002), which fails rule 6 on its first
appearance. `01a151ed` "Regime: Chop Reversion Call [Exit: z>0.5]"
clears both bounds but has only 6 sessions.

### M6 — Fork new discovery strategies

**This step writes. Activate each new fork immediately**: this is
paper trading, and the user doesn't need to approve each fork.

**Which to fork,** in this order of sources (rows from M5, any stage
but retired, ≥ 5 sessions):
1. **Edge the costs take:** the M5d shortlist and its near misses (mid
   bound > 0). Fork with **one cost-cutting change**: a contract with a
   tighter book (closer to the money, a nearer expiry, a more liquid
   pool member), fewer trades (`reentry_cooldown_seconds`,
   `entry_confirm_seconds`), or a longer hold so each trade carries
   more move per spread paid. Also fork an unexportable one (no
   `risk_controls`, `atr` stops) into its promotable twin.
2. **The best of the rest:** by net per-session mean, then `lcb95`,
   with `cost_margin > 0`. Use the per-trade `lcb95` only to break ties.
3. **Gate `X` failures with a mid edge:** fork with a rule exit, never
   just a different stop.

- Usually 3–10 forks a day. If nothing qualifies, fork fewer or none,
  and say why. Never fork to fill a quota.
- **Per-strategy cap:** at most 10% of a strategy's existing version
  count per day, rounded down, minimum 1. If a candidate is at its cap,
  move to the next one and note it.
- **Don't repeat a fork.** Before creating one, check no active version
  already has the same rules, leg config, pool and direction (forks of
  forks often converge on the same change).
- **Don't fork** retired versions, or versions whose edge comes from an
  exit artefact (gate `X` failing), except under source 3.
- **The parent keeps trading as the control.** The fork's notes name it.

**How to fork.** In this app a fork is a **new Strategy at version 1**
with the parent recorded. The REST API and RPC call the same `Sim`
functions, so either path gives the same result:

```elixir
parent = Sim.get_strategy_version!(parent_id)
{:ok, s} = Sim.create_strategy(%{name: "<Family>: <idea> [<change>]", notes: notes})
{:ok, v} = Sim.create_strategy_version(s, %{
  version: 1,
  parent_version_id: parent.id,
  generation: (parent.generation || 1) + 1,
  rules: new_rules,
  params: new_params,            # min_hold_seconds, max_hold_sessions, risk_controls, exit_strategy
  option_leg_config: leg_config, # right, expiry_selection, dte_target, strike_selection, strike_offset
  position_sizing: parent.position_sizing,
  direction: parent.direction,
  target_pool_id: parent.target_pool_id
})
{:ok, v} = Sim.set_strategy_version_notes(v, "Fork of #{parent.id} (<parent name>). " <> notes)
for t <- tags, do: Sim.add_tag_to_strategy_version_by_name(v, t)
TradingOptionsSim.SimActivator.activate(v)  # expect {:ok, [pids], []}
```

- **Simpler: `fork_version`** (MCP, scope `mcp:write`) or
  `POST /api/v1/versions/:id/fork` (REST, `strategies:write`), both via
  `TradingOptionsSim.VersionFork.fork/2`. Give it `name` plus `entry_gate`
  (AND-ed onto the source entry; exit untouched) **or** `rules` (full
  replacement), and optional `notes`, `tags` and `activate: true`. It
  copies everything else exactly (params including `risk_controls`,
  leg config, pool, sizing, `overnight_hold`, `trading_hours_policy`),
  sets the lineage, appends "Forked from …" to the notes, validates the
  rules and rejects signal names that aren't a monitor key or a known
  trading_signal signal. Changing params, the hold or the contract still
  needs the script above.
- REST equivalents of the script (Bearer token from `/settings`):
  `POST /api/v1/strategies`, then `POST /api/v1/strategies/:id/versions`
  with the same body, then `POST /api/v1/versions/:id/activate`.
- **Combos fork the same way.** `fork_version` copies the leg config
  including `multi_leg`; to change the structure, offset or width, use
  the script with a new `option_leg_config["multi_leg"]`
  (`structure`, `short_offset`, `width`; an iron condor uses the same
  offset and width on both sides). `direction` must be `"short"`, except
  `long_straddle`, which takes no offset or width and must be `"long"`.
- The MCP `create_strategy_version` tool **drops `params`**, so it can't
  set holds, stops or exits. Don't use it for forks.
- Make the script idempotent: skip a name that already exists. Dry-run
  it first: print what it would create without writing.

**One change per fork.** Change the entry, the exit, the hold, the
stop/target, the contract (DTE, strike offset) or the risk sizing, but
only one of them, so the result says which change mattered.

**Every new strategy and fork has risk controls.** `params` must include
`risk_controls`, plus `exit_strategy` where it suits. Use the current
default from M5b unless testing a different setting. If the parent had
none, the fork still gets them: note it, and don't count it as the
fork's one change. The only exception is always-long controls, which
are baselines.

**Other entry params available** (per version, all optional):
- `entry_delay_minutes`: the app default is 5. Set 0 to trade from the
  open. The operator can also override it on a running strategy (the
  "min delay" box on the version page and the Active Strategies row,
  stored in `StrategyVersion.entry_delay_minutes`). Precedence:
  override, then this param, then the app default
  (`TradingOptionsSim.EntryDelay.effective/1`). A change reaches running
  monitors at once. The app default lives only in config (no runtime
  settings store), so changing it needs a restart.
- `entry_confirm_seconds`: the entry rule must hold this long on every
  tick before entering. Use it for flickery signals.
- `reentry_cooldown_seconds`: no re-entry on a contract for this long
  after an exit. Use it against churn.
- `skip_entry_when_exit_true` (default **on**; set `false` to turn off):
  the last entry gate. While the version's own exit rule already reads
  true on the entry tick, the entry is skipped and re-checked on the
  next tick, with no backoff. This applies to contract and combo monitors.
  The position-only keys `run_current_price`, `run_stop_loss_price` and
  `run_take_profit_price` are dropped before the check. Skipped ticks
  show as `entries_skipped_exit_true` in the monitor's snapshot. Added
  2026-12-01 for parity with trading_system (PR #520) and trading_live,
  after overlapping entry/exit rules made ~6,200 zero-second round trips
  in trading_system on 2026-11-30.
- `stop_arm_seconds`: the initial stop-loss can't fire until this long
  after entry; a stop a ratchet or trail has moved is live at once, and
  the take-profit is never delayed. Off by default, and single-leg only:
  combo monitors ignore it (the entry guard below covers both). It doesn't stop the wide-spread loop below on its own:
  with a frozen quote the stop fires as soon as it arms.

**Wide spreads and tight stops.** The stop is set off the fill, which
crosses part of the spread, but it's checked against the option's price
or mid. When the spread is wide compared with the stop distance, that
price is already through the stop at entry. Since 2026-11-04 the monitor
refuses an entry unless the price is at least a quarter of the way from
the stop (and from the take-profit) back to the fill, logging "too close to the stop"
(or "take-profit") once per blocked spell and then at most every 10
minutes per contract, and retries on every tick. Before that, XLV and
XLU defensive calls entered and stopped out within a second, 45 times in
one day. Combos get the same guard on their net credit or debit against the net
leg price their stops are checked on. A version that logs this often needs a wider stop, a
tighter-book contract or a different pool.

**Rule tree basics:**
- A rule is `{"entry": node, "exit": node}`. A leaf is
  `{"signal": key, "op": "gt|gte|lt|lte|eq", "value": n}`. Combine
  leaves with `{"all": [...]}`, `{"any": [...]}` or `{"not": node}`.
- **Built-in keys:**
  - option prices and Greeks: `run_current_price`, `run_underlying_price`, `run_delta`, `run_theta` …
  - underlying movement and VWAP: `run_poly_ret_1m_bps`, `run_poly_ret_5m_bps`, `run_poly_vwap_dev_bps`, `run_poly_rel_volume` …
  - regime: `regime_trend_ordinal`, `regime_vol_ordinal`
- A `trading_signal` definition is referenced as
  `"definition:<uuid>"`. The monitor subscribes to it automatically.
- A missing signal counts as **false** (the rule fails closed), so a
  dead feed stops entries; it doesn't cause them.
- **Never use the transition operators** (`crosses_above`,
  `crosses_below`, `sign_flip`, `changed`). This app never supplies the
  previous value they need, so they never fire.
- The comparison ops are `gt`, `gte`, `lt`, `lte`, `eq` and `ne` (`ne`
  since trading_core v0.4.5; before that it silently never fired).
  `StrategyVersion` validates rules with
  `TradingCore.RuleEngine.validate_rules/2` and rejects unknown ops
  (`neq`, `!=` …), transition ops, leaves without a numeric `value` or a
  `value_signal`, `"any": []` and malformed nodes. Check a rule before
  creating it with `StrategyVersion.rules_errors/1`.
- "Always true" is `run_underlying_price gt 0`. "Hold to the
  end-of-day flatten" is `run_underlying_price lt 0`.

**Signal hygiene:**
- **Never use a `trading_signal` definition classified as noise**:
  QQQ/VIX derivatives, the SPY/QQQ wavelet derivatives and
  accelerations, short-horizon changes or crossings of raw VIX, SPY IV
  rank, QQQ volume z, XLE signed volume. Prefer the persistent ones:
  wavelet levels, VWAP deviation, self-z scores, NYSE TICK, `run_poly_*`.
- **Two exceptions** (trading_signal "CAVEATS FIRST" notes, item 2,
  2026-11-23):
  - **Raw VIX (`ibkr_vix_vix`, `1612bf63`): the level is OK as a gate.**
    Only its short-horizon changes are noise. The level carries
    information: mean |1-minute SPY return| rises from 1.5 to 6.4 bps
    from the lowest to the highest VIX bucket (2026-09-21..11-20). Use it
    as a level/regime gate (e.g. VIX > 22), never for entry timing off
    its changes or crossings.
  - **SPY derivative (`massive_spy_derivative`, `fc6b3f93`): redundant
    with the 5-minute return, not independent evidence.** It is ≈
    0.000244 × the trailing 5-minute SPY return in bps (corr 0.996 at
    VIX > 22; −0.002 ≈ −8.2 bps), and a threshold on it picks the same
    minutes as the same threshold on `run_poly_ret_5m_bps` (Jaccard
    0.96). Build on `run_poly_ret_5m_bps` directly, and never pair the
    two in one rule as if they were separate signals.
- Don't use Kyle's lambda as a filter until trading_core's unit
  rescale lands: most readings currently round to 0.
- Before relying on a definition, read its `notes` (the "CAVEATS FIRST"
  block) and check its persistence:

  ```sql
  -- from signal_value_history, persisted every 1 minute
  -- lag-1 autocorrelation near 0, or ~50% sign flips, means noise at this cadence
  ```

  **That test is wrong for signals built on overlapping windows.**
  Derivatives, n-minute returns and rolling sums are like this: a
  5-minute change written every minute shares 4 of its 5 minutes with
  the next reading. Pure noise built that way already has a lag-1
  autocorrelation of about (k−1)/k (0.80 for 5 minutes), with only
  ~20% sign flips. For these signals, compare the autocorrelation with a
  **matched random-walk null**: the same window and cadence applied to a
  random walk, per session, as the Signal Quality Board does. A signal
  is persistent only if it sits clearly above that null. Example: the
  SPY derivative (`fc6b3f93`) has a lag-1 autocorrelation of 0.79,
  which looks persistent but is at the 17.6th percentile of its null,
  so it is not independent persistence. Its sign is just the trailing
  5-minute return (`run_poly_ret_5m_bps`), so a sign rule on it adds
  nothing. Its magnitude can still carry information: its bottom decile
  is followed by about +5 bps over 60 minutes, a mean-reversion effect
  (trading_signal, 2026-10-21).

- Don't set thresholds from history that predates a known fix:
  - OFI (all symbols): ignore history before 2026-09-28.
  - RSP–SPY spread: ignore history before 2026-09-24.
- A coin-flip signal is still useful as an A/B **filter on top of** a
  persistent parent: the test is whether it beats taking a random half
  of the parent's trades. Never use one as the sole entry trigger.

**Register the forks as an experiment (the system of record):**
A fork exists to be compared with its control, so each day's forks are
registered with track_experiment before they trade. Follow the
`track-experiment` skill:
- Run `preview_experiment`, then `create_experiment`, then
  `start_experiment`, typically as one `paired_ab` per batch, e.g. slug
  `options-forks-<YYYY-MM-DD>`.
- Each fork is a treatment that names its real control, and the control
  is an arm too.
- The decision rule goes in `analysis_spec`. Use `empty_session: "zero"`
  for a filter or gate, and `min_sessions` 10.
- `compare_from` defaults to the next session, so activating the forks
  straight away is fine.

Results come from the experiment's snapshots, not from notes, tags or
memory.

**Notes and tags (labels for people, not the experiment):**
- **Notes:** start with "Fork of <uuid> (<name>)." Then give:
  - the hypothesis;
  - the one change made;
  - the expected edge against the ~0.4% round-trip cost;
  - which control it has to beat;
  - the experiment slug it is registered under;
  - any signal caveats.

  Write it so it still makes sense in 90 days. Don't edit the
  hypothesis once it trades; fork instead. The decision rule lives in
  the experiment's `analysis_spec`, which is locked once it starts.
- **Tags:**
  - always a batch tag, `options-discovery-<YYYY-MM-DD>`;
  - a family tag;
  - an A/B tag plus `<tag>-parent` on the parent may stay as a label,
    but it no longer defines the experiment.
- Don't record new experiment groups in the A/B experiments memory. That
  memory covers only legacy groups from before track_experiment.

### M6c — New ideas (every morning)

**This step writes.** Forks only explore around what already exists.
Create **2–5 new strategies a day** that aren't forks, under M6's rules
(risk controls, notes, tags, immediate activation, and registration
with track_experiment against the control each one has to beat).
Good sources, best first:

1. **Carry what works to a new place.** A shortlist or near-miss idea
   (M5d) on another pool member or sector ETF with a strike grid, or the
   other right (a working put reversion as a call reversion on the
   mirror signal). Prefer tight-book underlyings: the spread is the
   cost (M5).
2. **Signals nobody trades yet.** List trading_signal's definitions
   (`GET http://localhost:4006/api/signal_definitions`, or the
   trading-signal MCP tools) and drop the ones any active version
   already references (`"definition:<uuid>"` in `rules`). Keep only
   persistent, non-noise ones that are running now (see M6's signal
   hygiene). A definition that isn't running fails closed and the new
   strategy never trades.
3. **The other side of a consistent loser.** A lineage that loses on a
   steady mid bound below zero (not one stop wave) can seed a new
   strategy taking the opposite trade. Build it as a **new strategy**
   with the opposite right or the short side, never as a fork with a
   flipped `direction`.
4. **A defined-risk version of a working naked short,** as a credit
   spread on the same pool and signal (compare against the naked
   short, per M5). Combos never go to trading_live, so this is for
   learning, not the shortlist.

**How:** the M6 script with no `parent_version_id` and `generation: 1`,
on a control's contract and pool so the control is the comparison.
Name it `<Family>: <idea> [<detail>]`, tag it
`options-discovery-<YYYY-MM-DD>` and `New-Idea-<YYYY-MM-DD>`, and say in
the notes which source it came from. If an idea needs a signal that
doesn't exist, draft a trading_signal prompt (as in M6b) instead of
building a proxy.

Never create to fill the quota: on a day with nothing good, create none
and say why.

### M6b — Literature review (Mondays and Wednesdays)

**This step writes. Deploy each new strategy the same day**, under the
same rules as M6: risk controls, one idea per version, notes, tags, and
immediate activation. It runs alongside M6, not instead of it, and has
its own budget.

**1. Search.** Use web search for recent research on strategies this app
can trade:
- intraday or overnight options and ETF strategies on the pools the app
  has (SPY, QQQ, RSP, TLT, XLE and the other sector ETFs);
- short-horizon signals: VWAP, opening range, order flow and imbalance,
  NYSE TICK, intraday momentum and reversal, end-of-day effects;
- volatility timing: VIX term structure, the variance risk premium,
  realized vs. implied vol, calm vs. stressed regimes;
- premium selling and defined-risk structures: credit verticals and iron
  condors.

Prefer SSRN, arXiv q-fin, journals and named practitioner research.
Prefer work from the last ~3 years, but don't skip an older result that
was never tested here. Run several searches in one turn.

**2. Check what's already here.** Before building anything, search the
existing versions' names and notes for the paper and the idea:

```elixir
Repo.all(from v in Sim.StrategyVersion, join: s in assoc(v, :strategy),
  where: ilike(s.name, ^"%<keyword>%") or ilike(v.notes, ^"%<keyword>%"),
  select: {v.id, s.name, v.lifecycle_stage, v.retired_reason})
```

- If a paper is already implemented, build only what the paper says the
  existing version lacks (a filter, an exit, a time window), as a
  one-change fork. Lit-Review-2026-10-19 did this.
- If the same idea was tried and retired, don't rebuild it unless the
  paper gives a concrete reason the earlier version failed.

**3. Keep only what the app can test honestly:**
- **The signals exist.** It uses built-in monitor keys or a
  `trading_signal` definition. Don't use noise-classified signals or
  transition operators, as in M6.
- **The holding period fits the app.** Intraday, or `overnight_hold`.
  Multi-day close-to-close setups, such as Connors RSI(2) exits, only
  fit as `overnight_hold` versions; say so in the notes.
- **The edge can plausibly clear costs.** It must beat the ~0.4%
  round-trip cost at a 45-DTE ATM option's delta. A paper's stock-level
  edge of a few basis points per trade doesn't survive the spread.
- **No AMD or MU,** and no pool without a strike grid.

**If a paper needs a signal that doesn't exist,** don't build a proxy
silently. Draft a prompt for trading_signal's session describing the
signal, and give it to the user. Note the idea as "waiting on signal" in
the summary.

**4. Build.** At most **5** new versions per review, and fewer or none
if nothing qualifies. Never build to fill a quota.
- **Name:** `Lit: <idea> [<detail>]`.
- **Form:** either a one-change fork of the closest existing version, or
  a new strategy on a control's contract and pool, with the paper's rule
  as the entry gate. The second form makes the control the comparison.
  Don't put "Control" in the name: controls are never promoted or
  retired.
- **Notes:** start with the paper: authors, year, title and URL. Then:
  - the claimed effect and its size;
  - exactly what was implemented and how it differs from the paper
    (instrument, horizon, thresholds);
  - which version or control it has to beat;
  - the signal caveats, as in M6.
- **Thresholds:** use the paper's, or textbook values. If you fit one to
  this app's history instead, say so ("in-sample").
- **Tags:** the batch tag `options-discovery-<YYYY-MM-DD>`, plus
  `Lit-Review-<YYYY-MM-DD>`; on a fork's parent,
  `Lit-Review-<YYYY-MM-DD>-parent`.
- **Activate immediately** and check that `activate` returned no
  `unsubscribed_symbols`.
- **Register the group** with track_experiment before it trades, as one
  experiment (slug `lit-review-<YYYY-MM-DD>`). Each new version is a
  treatment against the version or control it has to beat, and that
  version or control is an arm too. See the `track-experiment` skill.
  Don't record it in the A/B experiments memory.

**5. Follow up the previous review.** Read the latest snapshot of the
last two `lit-review-*` experiments: per-pair readouts against each
version's comparison, with sessions and decision. Groups from before
track_experiment have only `Lit-Review-*` tags; give each version's
trades and per-session net against its comparison by hand. Don't judge
anything on fewer than ~10 sessions; say "too early" instead.

### M7 — Morning summary

Report, briefly:
- **App health:**
  - boot time;
  - monitors running vs. expected;
  - whether `activated_at` held.
- **Overnight jobs:** each job's state; the snapshot count and `missed`.
- **Leftovers:** positions EodCloser missed, if any.
- **Lifecycle changes:** promoted / retired overnight.
- **Leaderboard:** the top 5 and bottom 5 by net per-session bound (with
  sessions and closes), how each compares with its control, and the
  luck count.
- **Promotions to quarantine (M5c):** id, name and the numbers in the
  note line, or "none qualified" with the closest miss.
- **Live shortlist (M5d), first and in full:** each candidate with its
  bounds, family and the two calls; versions added and dropped since the
  last run; the near misses; and how the `test_portfolio` versions are
  doing since promotion.
- **Forks created (M6):**
  - name, parent, the source (1–3) and the one change;
  - candidates skipped because of the per-strategy cap.
- **New ideas (M6c):** name, source and the control it has to beat.
- **Weekly risk-control review (M5b, first trading day of the week):**
  - fire rates and net per trade by setting;
  - the experiment readouts (track_experiment snapshots; legacy tag
    groups by hand);
  - versions newly tagged `NO Risk Controls`;
  - the recommended defaults.
- **Literature review (M6b, Mondays and Wednesdays):**
  - the papers found, with links;
  - what was built from each (name, form, comparison);
  - what was rejected, and why;
  - ideas waiting on a new signal (with the drafted trading_signal
    prompt);
  - the previous groups' follow-up.
- **Problems:** anything needing the user's decision.

---

## Market-close routine

Mostly read-only. Run after 21:00 UTC (22:00 during EST).

### C0 — Were today's positions flattened?

```elixir
Repo.all(from r in TradingOptionsSim.Sim.SimRun,
  join: v in assoc(r, :strategy_version),
  where: r.status == "open" and not is_nil(r.entry_at) and v.overnight_hold == false,
  select: {v.id, r.symbol, r.entry_at})
```

- After ~19:49 UTC (EDT) this should be empty.
- Anything left is a position `EodCloser` didn't flatten: report the
  version and symbol.
- Positions on `overnight_hold: true` versions are expected to stay open.
- `EodCloser` hands back, every minute, any open run with an entry that
  no running monitor holds (e.g. after a monitor crashed mid-position):
  to its own monitor, or by re-activating an active version once. Its
  log says "held by no monitor", "has no monitor" or "will not be
  closed automatically" (inactive version). A run left here after the
  close is one it could not hand back: report it, and close it only
  with the user's OK.

Also check today's exit-reason mix (`eod_flatten`, `rule_exit`,
`stop_loss`, `take_profit` …). A day of almost all `eod_flatten` exits
means the exit rules aren't firing.

### C1 — Did the snapshot job run, and cover everyone?

Find today's 21:00 `PerformanceSnapshotWorker` job in `oban_jobs`.

| State | Do |
|---|---|
| `completed` | Check that today's snapshot count matches the number of snapshot-eligible versions with an entered, closed, non-excluded run. Expect them to be close. |
| `cancelled` | Its `errors` say how many versions were missed. Their `activated_at` is wrong: check whether a restart reset it, and report. Don't re-run the job (it would duplicate the rows it did write). |
| missing | The node was down at 21:00. Go to C2. |

### C2 — Recover a missed snapshot (the only write)

Only if C1 found **no** snapshot job for today, at all, in any state:

```elixir
Oban.insert!(TradingOptionsSim.Sim.Workers.PerformanceSnapshotWorker.new(%{}))
```

Wait for it to complete, then repeat C1.

- Never enqueue a second one on a day that already has one. The table
  is append-only, so it would double the day's rows.
- Tell the user it was run by hand.

### C3 — Is the job queue empty?

```elixir
TradingOptionsSim.Sim.oban_pending_job_count()
```

- Expect 0. Anything `available`, `scheduled`, `retryable` or
  `executing` after the close is stuck work: report the worker and
  errors.
- Also report any job `discarded` or `cancelled` today.

### C4 — Did this morning's forks run?

For each version created in M6, M6b or M6c:
- its monitors are running;
- it isn't missing contracts (`activate` returned
  `unsubscribed_symbols`);
- its `definition:` signals arrived (the monitor's `last_snapshot` has
  the key);
- whether it entered at all.

A fork that never entered because one of its signals never arrived is a
setup problem, not a result.

### C4b — Live improvements

```elixir
for e <- TradingOptionsSim.LiveImprovements.refresh().live,
    f <- e.forks, f.decision in [:adopt, :extend],
    do: {e.version.name, f.change, f.id, f.sessions, f.mean, f.lcb, f.decision}
```

For each version trading_live runs now, the forks that trade the same
pool, direction and right, compared with it on the same sessions since
each fork was created (net R per session, p90 lower bound, ≥ 10
sessions; sessions only one of them traded count as 0). This is the
Active page's "Live improvements" panel.

- Report every `:adopt` fork: live version, change, sessions, Δ R per
  session and lower bound. Moving it into trading_live is the user's
  call, made there; never change a live link from here.
- Mention `:extend` forks with ≥ 15 sessions as "close".

### C5 — Close summary

Report:
- **Today's results:** closed trades and realized P&L (gross and net)
  across all versions; the top 5 and bottom 5 versions by today's net
  P&L.
- **Close checks:**
  - positions not flattened (C0);
  - snapshot job state, count and `missed` (C1);
  - whether C2 was needed;
  - pending/failed jobs (C3).
- **This morning's forks:** how each one did (C4).
- **Live improvements:** every fork that beats a live version (C4b), or
  "none".
- **Tomorrow:** anything the open routine should check first.

Two things happen at tomorrow's 07:00 job, not tonight: quarantine day
counts, and promotion/retirement. Don't expect them in tonight's numbers.

---

## Never

- Never place a real order or touch `trading_live`. This app is paper
  only.
- Never promote a version by hand except discovery → quarantine under
  M5c's bar, and never downgrade one by hand (API, MCP or `Sim`). Never
  move a version to `test_portfolio`: that is the user's decision, and
  it's what trading_live imports. Other lifecycle changes are the 07:00
  job's or the user's.
- Never broadcast on `TradingHub.PubSub` or `TradingSignal.PubSub` from
  this node. Subscribe only.
- Never edit another app's code or data (`trading_signal` notes,
  `trading_hub`, `trading_core`). Draft a prompt for that app's session
  instead.
- Never `exclude_runs`, backfill, or otherwise rewrite run or version
  history without the user's OK.
- Never re-run `PerformanceSnapshotWorker` on a day it already ran.
- Never use a noise-classified signal in a new strategy.
- Never create a strategy version without risk controls (`risk_controls`
  and/or `exit_strategy`), except an always-long control.
- Never `iex --remsh` into the live node, or start a second instance of
  the app.
