defmodule TradingOptionsSim.SimActivator do
  @moduledoc """
  Starts `ContractMonitor`s for a `StrategyVersion`'s target pool
  members, mirroring `TradingLive.StrategyActivator`'s
  `start_for_member/2` shape. See `OPTIONS_SIM_ARCHITECTURE_PLAN.md` §6.

  ## v1 contract resolution

  `option_leg_config`'s `"strike_selection"`/`"expiry_selection"` fields
  (`fixed_delta`/`dte_target`/etc — see plan §2) describe how a real
  options-chain-aware resolver would eventually pick a contract, but no
  such resolver exists yet (needs `trading_hub`'s live options chain
  data, not yet frame-verified — see plan §5a's update note). v1 only
  supports `"fixed_strike"`/`"fixed"` selection, requiring
  `option_leg_config` to carry the exact `"strike"`/`"expiry"` to trade
  — `activate/1` returns `{:error, :unsupported_leg_config}` for
  anything else rather than guessing a contract. This is a real,
  deliberate gap, not an oversight: extend this module (not
  `ContractMonitor`) once delta/DTE-target resolution has real chain
  data to resolve against.
  """

  require Logger

  alias TradingOptionsSim.Combo
  alias TradingOptionsSim.ComboMonitor
  alias TradingOptionsSim.ContractMonitor
  alias TradingOptionsSim.ContractSelector
  alias TradingOptionsSim.Pricing.PolygonSubscription
  alias TradingOptionsSim.Pricing.UnderlyingSubscription
  alias TradingOptionsSim.PolygonRelay
  alias TradingOptionsSim.Sim
  alias TradingOptionsSim.Sim.SimRun
  alias TradingOptionsSim.Sim.StrategyVersion

  @doc """
  Activates `version`: for each of its target pool's members, resolves a
  contract per `option_leg_config` and starts a `ContractMonitor` (a
  no-op if one is already running for that `{strategy_version_id,
  contract_key}` — mirrors `StrategyActivator`'s own `whereis/2`-before-
  start guard).

  Returns `{:error, reason}` if the version has no target pool or an
  unsupported `option_leg_config`.

  A monitor on the `:ibkr_live` pricing backend never fails to start
  over a failed real `trading_hub` subscribe RPC — see
  `TradingOptionsSim.Pricing.IBKRLive`'s moduledoc for why (matches
  `trading_live`'s own precedent: log and continue rather than fail
  closed). That means such a failure is otherwise invisible to an
  operator, so `activate/1` inspects every monitor it started via
  `ContractMonitor.snapshot/1` and returns
  `{:ok, pids, unsubscribed_symbols}` instead of plain `{:ok, pids}`
  whenever one or more came up without a live subscription —
  `unsubscribed_symbols` is `[]` in the common case.

  The backend comes from `pricing_opts/1`, driven by the
  `:pricing_backend` app env (default `:black_scholes`). With
  `:ibkr_live` configured, each monitor gets a real
  `occ_symbol/1` (TradingContract.OccSymbol) symbol and subscribes to
  trading_hub's option ticks, so `unsubscribed_symbols` reports the
  contracts whose subscription did not come up. Under `:black_scholes`
  every monitor prices synthetically, never subscribes, and
  `unsubscribed_symbols` is therefore always `[]` — that was the only
  behavior available before 2026-09-17, and it is why a fill recorded
  then shows `fill_basis: "model_price"`: a synthetic price has no
  bid/ask for `ContractMonitor.fill_price_for/4` to fill against.
  """
  @spec activate(StrategyVersion.t()) ::
          {:ok, [pid()], [String.t()]}
          | {:error, :no_target_pool}
          | {:error, :unsupported_leg_config}
  def activate(%StrategyVersion{target_pool_id: nil}), do: {:error, :no_target_pool}

  def activate(%StrategyVersion{} = version) do
    case activate_report(version) do
      {:ok, pids, unsubscribed_symbols, []} ->
        {:ok, pids, unsubscribed_symbols}

      {:ok, pids, unsubscribed_symbols, _transient} ->
        TradingOptionsSim.SimReactivator.retry_later(version.id)
        {:ok, pids, unsubscribed_symbols}

      error ->
        error
    end
  end

  @doc """
  `activate/1`, also returning the pool symbols skipped because the hub
  didn't answer (`{:error, :hub_unavailable}` from ContractSelector) --
  the ones worth retrying. `SimReactivator`'s retry loop uses this to
  know when it's done; a symbol skipped for a real answer
  (`:no_listed_contract`, `:no_spot`) is not in the list and is never
  retried.
  """
  @spec activate_report(StrategyVersion.t()) ::
          {:ok, [pid()], [String.t()], [String.t()]}
          | {:error, :no_target_pool}
          | {:error, :unsupported_leg_config}
  def activate_report(%StrategyVersion{target_pool_id: nil}), do: {:error, :no_target_pool}

  def activate_report(%StrategyVersion{} = version) do
    with :ok <- validate_leg_config(version.option_leg_config) do
      pool = Sim.get_target_pool!(version.target_pool_id)

      results = Enum.map(pool.target_pool_members, &start_for_resolved_member(version, &1))
      pids = Enum.filter(results, &is_pid/1)
      transient = for {:transient, symbol} <- results, do: symbol

      unsubscribed_symbols =
        pids |> Enum.reject(&ibkr_live_subscribed?/1) |> Enum.map(&monitor_symbol/1)

      {:ok, _updated} = Sim.mark_activated(version)

      {:ok, pids, unsubscribed_symbols, transient}
    end
  end

  defp ibkr_live_subscribed?(pid), do: ContractMonitor.snapshot(pid).ibkr_live_subscribed?

  defp monitor_symbol(pid), do: ContractMonitor.snapshot(pid).symbol

  @doc """
  Deactivates `version`: for every currently-open `SimRun` belonging to
  it, finds the running `ContractMonitor` (if any — a run with no
  running monitor is skipped, not an error, since that's already the
  effectively-deactivated state), flattens any open position via
  `ContractMonitor.force_close/2` (`reason: :manual` — matches
  `trading_live`'s own established convention: any operator-triggered
  close, via `StrategyStockMonitor.force_close_eod(pid, :manual)`, uses
  this exact reason regardless of whether it came from deactivate, kill,
  or kill_all; confirmed by reading that code directly rather than
  inventing a `trading_options_sim`-only name), and only once that
  synchronous call returns does it terminate the monitor's own
  `DynamicSupervisor` child — mirrors `trading_live`'s own
  `StrategyActivator.deactivate/1` sequencing (flatten, confirmed, *then*
  kill the process; never the reverse, which could kill a monitor
  mid-fill and leave a `SimRun` open with the DB never told).

  A run whose monitor never actually entered a position (still flat,
  watching) has no fill for `force_close/2` to flatten — `trading_live`
  has no equivalent case to port here (its own fill/order records only
  come into existence at the moment of a real fill, so a flat kill is a
  true no-op there with nothing to record; `SimRun` is architecturally
  different, pre-created at activation time before any entry). Left
  `"open"` forever, such a run's `SimRun.status` would keep claiming a
  monitor is running long after this function killed it — this is
  `deactivate/1`'s own decision, not a port: such a run is explicitly
  closed via `SimRun.close_without_entry_changeset/2` with
  `exit_reason: "manual_no_entry"` (never `"manual"` — that value is
  reserved for a real position that got flattened, per the fill-based
  reasons already in use: `"rule_exit"`, `"expiry"`, `"eod_flatten"`).

  Unlike `activate/1`, this never touches `lifecycle_stage` — a
  deactivated version stays at whatever stage it was (discovery,
  quarantine, test_portfolio); "activated" here means "has running
  monitors," a separate, orthogonal concept from lifecycle stage. Every
  `SimRun` reachable at all is closed either way (already-closed runs
  are `list_open_sim_runs/1`-filtered out), so re-`activate/1`ing later
  opens fresh runs rather than resuming stale ones.

  Returns `{:ok, terminated_count}` — always succeeds; there is no
  failure mode analogous to `activate/1`'s `:no_target_pool`/
  `:unsupported_leg_config`, since deactivating never needs to resolve
  a contract, only stop what's already running.
  """
  @spec deactivate(StrategyVersion.t()) :: {:ok, non_neg_integer()}
  def deactivate(%StrategyVersion{} = version) do
    open_runs = Sim.list_open_sim_runs(version)

    # Found through the registry, not rebuilt from the leg config or the
    # open runs: for atm_offset neither names the contract a monitor is
    # actually on, so the old lookup missed running monitors and left
    # them trading after "deactivate".
    terminated_count =
      version.id
      |> ContractMonitor.monitors_for_version()
      |> Enum.count(fn {_symbol, pid} -> stop_monitor(pid, open_runs) end)

    # Release this version's hold on each underlying. Reference-counted,
    # so a symbol another active strategy still needs keeps its
    # subscription -- only the last release actually unsubscribes.
    # Without this, every deactivate/reactivate cycle would leak an IBKR
    # market-data line until trading_hub itself restarted.
    release_underlyings(version)

    {:ok, _updated} = Sim.mark_deactivated(version)

    {:ok, terminated_count}
  end

  @doc """
  Moves every flat monitor whose contract has reached its expiry window
  onto a freshly resolved contract, and every flat combo whose legs have
  moved, across all active versions. Run each weekday morning by `ContractRollWorker`.

  Why it exists: a monitor keeps its contract for life. After an exit
  it opens the next run on the same contract (`ensure_open_run/1`), and
  a restart resumes the open run's contract. Nothing ever re-resolved
  the expiry, so a 45-DTE version kept trading one contract until it
  was inside its expiry window, then never entered again; after the
  expiry date its IBKR listener retried a contract IBKR no longer lists
  and logged "contract_id lookup failed: :not_found" on every retry.
  Seen 2026-11-16: two fixed-expiry VRP versions ten days past expiry,
  and six 45-DTE monitors four days from theirs.

  Returns one `{version_id, outcome}` per version it acted on; see
  `roll_expiring/1` for the outcomes.
  """
  @spec roll_expiring_contracts() :: [{String.t(), term()}]
  def roll_expiring_contracts do
    Sim.list_active_strategy_versions()
    |> Enum.map(&{&1.id, roll_expiring(&1)})
    |> Enum.reject(fn {_id, outcome} -> outcome == :none end)
  end

  @doc """
  Rolls `version`'s flat monitors that are inside their expiry window
  (`days_to_expiry <= expiry_close_dte`, 1 by default; a flat monitor
  there never enters again, see `ContractMonitor`).

  - `:none` -- nothing to roll.
  - `{:rolled, symbols, kept}` -- for each stale monitor the symbol was
    re-resolved from the leg config first, as a fresh activation would.
    Where that gave a new contract, the old monitor was stopped (its
    open no-entry run closed as `"manual_no_entry"`, a non-trade) and
    one started on the new contract: those symbols are in `symbols`.
    Where the lookup failed for a reason that may clear (no spot before
    the open, hub unavailable or unreachable), or returned the same
    contract, or the monitor entered a position while the lookup ran,
    the old monitor was left running on its old contract: those are in
    `kept` as `{symbol, reason}`. A lookup that failed for good (no
    listed contract, unsupported leg config), or an old contract already
    past its expiry date, stops the monitor as before. Before 2026-12-11 the
    monitor was stopped first, so a failed lookup left the symbol with
    no monitor at all until someone re-activated it (XLF on six
    versions and GOOGL on one, after the 13:00 UTC roll found no
    pre-market spot).
  - `{:deactivated, count}` -- the leg config pins an expiry
    (`fixed_expiry`) that is itself inside the window, so re-resolving
    would only return the dead contract again. Once every monitor is
    flat the version is deactivated, which logs it once and stops the
    retries.
  - `:waiting` -- that pinned-expiry case while some monitor still holds
    a position; `EodCloser` closes those in the expiry window, and the
    next morning's run deactivates.

  A version can roll earlier with `params["roll_at_dte"]`: a flat
  monitor whose contract is that many days or fewer from expiry is
  rolled too (see `roll_at_dte/1` for when it's honored).

  A flat `atm_offset` monitor whose strike has drifted
  `recentre_steps/0` grid steps or more from today's target is rolled
  too, onto a freshly resolved contract (see `flat_and_drifted?/2`).

  A flat combo is re-resolved on every roll, as a fresh activation would
  be, and moves when that gives another expiry (a `dte_target` config's
  contract has aged past its target) or any leg `recentre_steps/0` grid
  steps or more away (`Combo.moved?/4`). A failed lookup, even a permanent
  one, stops a combo only when its own contracts are in the expiry window
  (or, for a lookup that may clear, already expired). Until 2026-12-28 combos were
  never rolled, so one waiting on its entry rule kept its activation-day
  strikes and expiry for life.

  A monitor holding a position is never touched.

  `opts[:only]` limits the roll to those symbols (the after-open retry
  for monitors an earlier roll kept).
  """
  @spec roll_expiring(StrategyVersion.t(), keyword()) ::
          :none
          | :waiting
          | {:rolled, [String.t()], [{String.t(), term()}]}
          | {:deactivated, non_neg_integer()}
  def roll_expiring(%StrategyVersion{} = version, opts \\ []) do
    only = Keyword.get(opts, :only)
    combo? = Combo.combo?(version.option_leg_config)
    # Injectable for tests, which have no hub to resolve against.
    resolve_combo = Keyword.get(opts, :resolve_combo, &ContractSelector.resolve_combo/2)

    monitors =
      version.id
      |> ContractMonitor.monitors_for_version()
      |> Enum.map(fn {symbol, pid} -> {symbol, pid, safe_snapshot(pid)} end)

    roll_at = roll_at_dte(version)

    stale =
      Enum.filter(monitors, fn {_symbol, _pid, snap} ->
        flat_and_expiring?(snap) or flat_and_due?(snap, roll_at, version.option_leg_config) or
          flat_and_drifted?(snap, version.option_leg_config) or
          (combo? and match?(%{position_open?: false}, snap))
      end)
      # Filter the stale set, not the monitors: the pinned-expiry branch
      # below compares the two to know every monitor is flat.
      |> Enum.filter(fn {symbol, _pid, _snap} -> is_nil(only) or symbol in only end)

    cond do
      stale == [] ->
        :none

      pinned_expiry_spent?(version.option_leg_config) ->
        if length(stale) == length(monitors) do
          Logger.warning(
            "SimActivator: deactivating #{version.id} -- its fixed_expiry " <>
              "#{version.option_leg_config["fixed_expiry"]} is spent, so it can't get a tradeable contract"
          )

          {:ok, count} = deactivate(version)
          {:deactivated, count}
        else
          :waiting
        end

      true ->
        outcomes = Enum.map(stale, &roll_monitor(version, &1, resolve_combo))
        rolled = for {:rolled, symbol} <- outcomes, do: symbol
        kept = for {:kept, symbol, reason} <- outcomes, do: {symbol, reason}

        if Enum.all?(outcomes, &(&1 == :unchanged)),
          do: :none,
          else: {:rolled, rolled, kept}
    end
  end

  # Lookup failures that may clear later in the day: keep the old
  # monitor for a later roll. Anything else is an answer ("no such
  # contract", a config that can't resolve), and keeping a monitor on a
  # dying contract for it would only repeat the failed lookups every day.
  @transient_resolve_errors [:no_spot, :hub_unavailable, :hub_unreachable]

  # Resolves the new contract BEFORE stopping the old monitor, so a
  # lookup that fails leaves the symbol trading its old contract rather
  # than with no monitor at all.
  defp roll_monitor(version, {symbol, pid, snap}, resolve_combo) do
    member =
      version.target_pool_id
      |> Sim.get_target_pool!()
      |> Map.fetch!(:target_pool_members)
      |> Enum.find(&(&1.symbol == symbol))

    cond do
      is_nil(member) ->
        # The symbol left the pool: stopping the monitor is the whole job.
        stop_monitor(pid, Sim.list_open_sim_runs(version))
        :dropped

      Combo.combo?(version.option_leg_config) ->
        roll_combo_member(version, member, pid, snap, resolve_combo)

      true ->
        roll_member(version, member, pid, snap)
    end
  end

  # As roll_member/4 for a combo's legs, except that every flat combo
  # comes here, not only one that has to move: legs that needn't move are
  # :unchanged, and a failed lookup stops the monitor only when its own
  # contract is dying.
  defp roll_combo_member(version, member, pid, snap, resolve_combo) do
    case resolve_combo.(member.symbol, version.option_leg_config) do
      {:ok, %{legs: legs}} ->
        cond do
          not Combo.moved?(member.symbol, snap.legs, legs, recentre_steps()) -> :unchanged
          entered?(pid) -> keep_monitor(version, member.symbol, snap, :entered)
          true -> replace_combo(version, member, pid, snap, legs)
        end

      {:error, reason} ->
        transient? = reason in @transient_resolve_errors and not expired?(snap)

        if transient? or not flat_and_expiring?(snap) do
          keep_monitor(version, member.symbol, snap, reason)
        else
          stop_monitor(pid, Sim.list_open_sim_runs(version))

          Logger.warning(
            "SimActivator: stopped combo #{version.id} #{member.symbol} on #{snap.expiry} " <>
              "#{Combo.legs_label(snap.legs)} -- no new contracts (#{inspect(reason)})"
          )

          :dropped
        end
    end
  end

  defp replace_combo(version, member, pid, snap, legs) do
    stop_monitor(pid, Sim.list_open_sim_runs(version))

    case open_run_for_symbol(version, member.symbol) do
      # It entered while being stopped, and the close didn't complete:
      # resume that position on its own legs, as replace_monitor/5 does.
      %SimRun{entry_at: %DateTime{}} ->
        start_combo_member(version, member)
        keep_monitor(version, member.symbol, snap, :stop_incomplete)

      flat_run ->
        with {:ok, run} <-
               combo_run(version, member.symbol, Combo.primary_leg(legs), flat_run),
             pid when is_pid(pid) <- start_combo_monitor(version, member, run, legs) do
          Logger.info(
            "SimActivator: rolled combo #{version.id} #{member.symbol} off #{snap.expiry} " <>
              "#{Combo.legs_label(snap.legs)} onto #{run.expiry} #{Combo.legs_label(legs)}"
          )

          {:rolled, member.symbol}
        else
          _ -> :dropped
        end
    end
  end

  defp roll_member(version, member, pid, snap) do
    case resolve_for_symbol(member.symbol, version.option_leg_config) do
      {:ok, contract} ->
        cond do
          same_contract?(Map.put(contract, :symbol, member.symbol), snap) ->
            Logger.info(
              "SimActivator: #{version.id} #{member.symbol} resolved to its current contract; nothing to roll"
            )

            {:kept, member.symbol, :same_contract}

          entered?(pid) ->
            keep_monitor(version, member.symbol, snap, :entered)

          true ->
            replace_monitor(version, member, pid, snap, contract)
        end

      {:error, reason} ->
        if reason in @transient_resolve_errors and not expired?(snap) do
          keep_monitor(version, member.symbol, snap, reason)
        else
          stop_monitor(pid, Sim.list_open_sim_runs(version))

          Logger.warning(
            "SimActivator: stopped #{version.id} #{member.symbol} on #{snap.expiry} " <>
              "#{Decimal.to_string(snap.strike)}#{snap.right} -- no new contract (#{inspect(reason)})"
          )

          :dropped
        end
    end
  end

  # The flat check in roll_expiring/2 ran before the hub lookup, which can
  # take seconds; after the open the monitor may have entered since.
  defp entered?(pid) do
    case safe_snapshot(pid) do
      %{position_open?: false} -> false
      _ -> true
    end
  end

  defp expired?(%{expiry: expiry}) when is_binary(expiry),
    do: ContractMonitor.days_to_expiry(expiry) < 0

  defp expired?(_snap), do: false

  defp replace_monitor(version, member, pid, snap, contract) do
    stop_monitor(pid, Sim.list_open_sim_runs(version))

    # stop_monitor finds the old run through the monitor's snapshot; if
    # that call failed, the run is still open. Never open a second run
    # beside it (the 2026-09-24 orphan pattern): close it if it never
    # entered, or resume it, position and old contract, if it did.
    case open_run_for_symbol(version, member.symbol) do
      %SimRun{entry_at: nil} = run ->
        Sim.close_run_without_entry(run, "manual_no_entry")
        start_rolled(version, member, snap, contract)

      %SimRun{} = run ->
        resume_run(version, member, run)
        keep_monitor(version, member.symbol, snap, :stop_incomplete)

      nil ->
        start_rolled(version, member, snap, contract)
    end
  end

  defp start_rolled(version, member, snap, contract) do
    result = start_for_member(version, member, contract)

    Logger.info(
      "SimActivator: rolled #{version.id} #{member.symbol} off #{snap.expiry} " <>
        "#{Decimal.to_string(snap.strike)}#{snap.right}: #{inspect(roll_result(result))}"
    )

    {:rolled, member.symbol}
  end

  defp keep_monitor(version, symbol, snap, reason) do
    Logger.warning(
      "SimActivator: not rolling #{version.id} #{symbol} (#{inspect(reason)}); keeping its " <>
        "monitor on #{snap.expiry} #{Decimal.to_string(snap.strike)}#{snap.right} until a later roll"
    )

    {:kept, symbol, reason}
  end

  defp roll_result(pid) when is_pid(pid) do
    case safe_snapshot(pid) do
      %{} = snap -> "#{snap.expiry} #{Decimal.to_string(snap.strike)}#{snap.right}"
      nil -> :started
    end
  end

  defp roll_result(other), do: other

  defp flat_and_expiring?(%{position_open?: false, expiry: expiry, expiry_close_dte: cutoff})
       when is_binary(expiry) and is_integer(cutoff),
       do: ContractMonitor.days_to_expiry(expiry) <= cutoff

  defp flat_and_expiring?(_snapshot), do: false

  # params["roll_at_dte"]: roll a flat monitor earlier than the expiry
  # window, once its contract is this many days or fewer from expiry
  # (the contract-drift A/B, 2026-11-16: a 45-DTE monitor otherwise
  # trades one contract down to 1 DTE). Honored only where re-resolving
  # gives a contract further out: for dte_target configs when
  # roll_at_dte < dte_target, for fixed configs only off a contract other
  # than the pinned one. Otherwise it would roll onto the same contract
  # every morning.
  defp roll_at_dte(%StrategyVersion{params: %{"roll_at_dte" => n}, option_leg_config: config})
       when is_integer(n) and n > 0 do
    case config do
      %{"expiry_selection" => "dte_target", "dte_target" => target}
      when is_integer(target) and n < target ->
        n

      %{"fixed_expiry" => expiry} when is_binary(expiry) ->
        n

      _ ->
        nil
    end
  end

  defp roll_at_dte(_version), do: nil

  defp flat_and_due?(_snapshot, nil, _config), do: false

  defp flat_and_due?(%{expiry: expiry}, _roll_at, %{"fixed_expiry" => expiry}), do: false

  defp flat_and_due?(%{position_open?: false, expiry: expiry}, roll_at, _config)
       when is_binary(expiry),
       do: ContractMonitor.days_to_expiry(expiry) <= roll_at

  defp flat_and_due?(_snapshot, _roll_at, _config), do: false

  @doc """
  Whether a flat monitor's strike has drifted at least `recentre_steps/0`
  strike-grid steps from where an `atm_offset` config would put it today
  (`spot + strike_offset`, the grid from
  `TradingCore.Options.ContractSelection.strike_increment/2`). The spot is
  the monitor's last `run_underlying_price`; with none, it doesn't roll.

  Why (2026-11-23): a monitor kept its activation-day strike for life, so
  weeks of activations left SPY on 42 IBKR option lines and QQQ on 34,
  most held by one or two monitors, while trading_hub ran short of
  lines. Re-centring flat monitors each morning puts monitors with the
  same leg config back on one shared contract (one line), and matches
  trading_live, which picks the ATM strike at entry. Fixed-strike
  configs and monitors holding a position are never re-centred.
  """
  @spec flat_and_drifted?(map() | nil, map()) :: boolean()
  def flat_and_drifted?(
        %{position_open?: false, symbol: symbol, strike: strike} = snap,
        %{"strike_selection" => "atm_offset"} = config
      )
      when not is_nil(strike) do
    with spot when is_number(spot) and spot > 0 <- snapshot_spot(snap),
         offset when is_number(offset) <- Map.get(config, "strike_offset", 0) do
      increment = TradingCore.Options.ContractSelection.strike_increment(symbol, spot)
      drift = abs(to_float(strike) - (spot + offset))
      drift >= recentre_steps() * increment
    else
      _ -> false
    end
  end

  def flat_and_drifted?(_snapshot, _config), do: false

  @doc "Grid steps of drift before a flat monitor is re-centred (config `:recentre_steps`, default 2)."
  def recentre_steps, do: Application.get_env(:trading_options_sim, :recentre_steps, 2)

  defp snapshot_spot(%{last_snapshot: %{"run_underlying_price" => spot}}) when is_number(spot),
    do: spot

  defp snapshot_spot(_snap), do: nil

  defp to_float(%Decimal{} = d), do: Decimal.to_float(d)
  defp to_float(n) when is_number(n), do: n * 1.0

  # A config that names its expiry, rather than choosing one by DTE, and
  # whose named expiry is inside the expiry window or past it.
  defp pinned_expiry_spent?(%{"expiry_selection" => "dte_target"}), do: false

  defp pinned_expiry_spent?(%{"fixed_expiry" => expiry}) when is_binary(expiry),
    do:
      ContractMonitor.days_to_expiry(expiry) <=
        ContractMonitor.execution_defaults().expiry_close_dte

  defp pinned_expiry_spent?(_config), do: false

  defp release_underlyings(%StrategyVersion{target_pool_id: nil}), do: :ok

  defp release_underlyings(%StrategyVersion{} = version) do
    version.target_pool_id
    |> Sim.get_target_pool!()
    |> Map.fetch!(:target_pool_members)
    |> Enum.each(fn member ->
      UnderlyingSubscription.release(member.symbol)
      PolygonSubscription.release(member.symbol)
    end)
  end

  # Flattens pid's position (closing its run) and terminates it. The run
  # is matched on the monitor's OWN contract, read from its snapshot.
  defp stop_monitor(pid, open_runs) do
    run =
      case safe_snapshot(pid) do
        %{} = snap ->
          Enum.find(open_runs, &same_contract?(&1, snap))

        nil ->
          nil
      end

    if run, do: flatten_and_close(pid, run)
    stop_process(pid)
  end

  @stop_timeout_ms 15_000

  # GenServer.stop, not DynamicSupervisor.terminate_child: monitors don't
  # trap exits, so a supervisor shutdown kills them without terminate/2,
  # which is what detaches their IBKR option listeners. Until 2026-12-28
  # every roll and deactivation left its listener attached, holding a
  # trading_hub line until the node restarted. A :transient child that
  # stops with :shutdown isn't restarted.
  defp stop_process(pid) do
    GenServer.stop(pid, :shutdown, @stop_timeout_ms)
    true
  catch
    :exit, _ ->
      DynamicSupervisor.terminate_child(TradingOptionsSim.MonitorSupervisor, pid) == :ok
  end

  @doc false
  # Decimal.equal?, not ==: the same strike can carry a different scale
  # depending on where it was read from ("735.0" vs "735.00").
  def same_contract?(a, b) do
    a.symbol == b.symbol and a.expiry == b.expiry and a.right == b.right and
      Decimal.equal?(a.strike, b.strike)
  end

  defp safe_snapshot(pid) do
    ContractMonitor.snapshot(pid)
  catch
    :exit, _ -> nil
  end

  # snapshot/1 read BEFORE force_close/2 — force_close/2 flips
  # position_open? to false as a side effect of flattening, so checking
  # position_open? only after it ran could never distinguish "had a
  # position, now flattened" from "was always flat."
  defp flatten_and_close(pid, run) do
    position_was_open? = ContractMonitor.snapshot(pid).position_open?
    :ok = ContractMonitor.force_close(pid, :manual)

    unless position_was_open? do
      Sim.close_run_without_entry(run, "manual_no_entry")
    end
  catch
    # The monitor exited on its own between whereis/2 and this call (e.g.
    # it force-closed itself for DTE/EOD reasons at the same moment) —
    # nothing left to flatten or close; terminate_child/2's own caller
    # handles an already-gone pid via its {:error, :not_found} branch.
    :exit, _reason -> :ok
  end

  @doc """
  Resolves `option_leg_config` to a `%{expiry:, strike:, right:}`
  contract template — the same v1-only `"fixed_strike"`/`"fixed"`
  resolution `activate/1` itself uses, exposed publicly so
  `StrategyVersionDetailLive` can derive a member's contract identity
  without an open `SimRun` to read it from (needed to look up a
  monitor that's alive but flat — see `ContractMonitor.registry_key/2`'s
  own doc on why `SimRun`-derived contract fields alone aren't enough
  once a run has closed).
  """
  @spec resolve_contract_template(map()) ::
          {:ok, %{expiry: String.t(), strike: Decimal.t(), right: String.t()}}
          | {:error, :unsupported_leg_config}
  def resolve_contract_template(%{
        "expiry_selection" => expiry_selection,
        "fixed_expiry" => expiry,
        "strike_selection" => "fixed_strike",
        "fixed_strike" => strike,
        "right" => right
      })
      when expiry_selection in ["fixed", "leaps"] and right in ["C", "P"] do
    {:ok, %{expiry: expiry, strike: Decimal.new(to_string(strike)), right: right}}
  end

  def resolve_contract_template(_config), do: {:error, :unsupported_leg_config}

  # Resolves the contract PER MEMBER, then starts a monitor for it.
  #
  # This is the seam that makes a multi-symbol strategy possible. A
  # fixed_strike config resolves to the same literal contract for every
  # member (the pre-existing behaviour, unchanged), but an atm_offset
  # config resolves against each symbol's own spot -- so one strategy
  # over a pool of {SPY, QQQ, IWM} produces three genuinely
  # at-the-money contracts rather than one usable strike and two
  # nonsense ones.
  #
  # A member that cannot be resolved is skipped with a log line rather
  # than failing the whole activation: one symbol lacking a listing at
  # the requested expiry should not prevent the other symbols in the
  # pool from trading. Fails closed per-member, not per-strategy.
  defp start_for_resolved_member(version, member) do
    # Subscribe the UNDERLYING before resolving a contract against it.
    # ContractSelector reads spot from trading_hub, so an unsubscribed
    # symbol returns {:error, :no_spot} and the member is skipped -- which
    # is exactly what happened to QQQ across three restarts, and what made
    # XLK/XLF permanently unusable since no sibling app tracks them.
    #
    # Reference-counted (see UnderlyingSubscription): several members and
    # several strategies on one symbol share a single hub subscription,
    # released only when the last one detaches.
    ensure_underlying(member)
    ensure_polygon(member)

    if Combo.combo?(version.option_leg_config),
      do: start_combo_member(version, member),
      else: start_single_leg_member(version, member)
  end

  defp start_single_leg_member(version, member) do
    case open_run_for_symbol(version, member.symbol) do
      %SimRun{} = run ->
        resume_run(version, member, run)

      nil ->
        case running_monitor_contract(version, member.symbol) do
          %{} = contract -> start_for_member(version, member, contract)
          nil -> resolve_and_start(version, member)
        end
    end
  end

  # A monitor already trading this symbol for this version, whatever its
  # strike. Without this check, an activation landing in the instant
  # between a monitor's exit and its next entry (when the symbol has no
  # open run) re-resolved ATM and, after the underlying had moved a
  # strike, started a SECOND monitor beside the first. Both entered, and
  # the extra run was orphaned at the next restart with no monitor, so
  # EodCloser never flattened it (2026-10-02: Micro: Book Imbalance Put,
  # SPY 765 + 770 entered at 14:40:43). One monitor per version and
  # symbol: the new run goes on the running monitor's OWN contract (not a
  # freshly resolved one), so start_for_member/3 reuses that monitor via
  # update_sim_run_id instead of starting another.
  defp running_monitor_contract(version, symbol) do
    version.id
    |> ContractMonitor.monitors_for_version()
    |> Enum.find_value(fn
      {^symbol, pid} ->
        snap = ContractMonitor.snapshot(pid)
        %{expiry: snap.expiry, strike: snap.strike, right: snap.right}

      _ ->
        nil
    end)
  catch
    # The monitor exited between the registry lookup and the snapshot:
    # nothing to reuse, so resolve as usual.
    :exit, _ -> nil
  end

  # An open run means this symbol already has a contract (and possibly
  # a position) in flight, so RESUME it rather than resolving ATM again.
  #
  # Re-resolving is what orphaned runs until 2026-09-24: for an
  # atm_offset version the strike follows spot, so every restart after
  # the underlying had moved a strike picked a new contract, opened a
  # new run and monitor beside it, and left the old run open with
  # nothing watching it -- 154 of 243 open runs, 45 of them holding a
  # position that would never be exited or scored.
  #
  # With several open runs for one symbol (only possible from that old
  # bug), prefer one holding a position, then the newest.
  defp open_run_for_symbol(version, symbol) do
    version
    |> Sim.list_open_sim_runs()
    |> Enum.filter(&(&1.symbol == symbol))
    # A plain term sort on a DateTime compares struct fields, not time,
    # so order on the unix timestamp.
    |> Enum.sort_by(
      &{not is_nil(&1.entry_at), DateTime.to_unix(&1.inserted_at, :microsecond)},
      :desc
    )
    |> List.first()
  end

  defp resume_run(version, member, run) do
    start_or_find_monitor(
      version,
      run,
      {run.symbol, run.expiry, run.strike, run.right},
      member.exchange
    )
  end

  defp resolve_and_start(version, member) do
    case resolve_for_symbol(member.symbol, version.option_leg_config) do
      {:ok, contract_template} ->
        start_for_member(version, member, contract_template)

      {:error, :hub_unavailable} ->
        Logger.warning(
          "SimActivator: #{member.symbol} for version #{version.id} — trading_hub didn't " <>
            "answer the contract lookup; will retry"
        )

        {:transient, member.symbol}

      {:error, reason} ->
        Logger.warning(
          "SimActivator: skipping #{member.symbol} for version #{version.id} — " <>
            "could not resolve a listed contract (#{inspect(reason)})"
        )

        nil
    end
  end

  # A failed subscribe is logged inside UnderlyingSubscription and is
  # NOT fatal: resolution may still succeed if another app already holds
  # the symbol, and a strategy must not fail to activate because one hub
  # RPC was unlucky. The :no_spot path below is the real gate.
  defp ensure_underlying(member) do
    UnderlyingSubscription.ensure(member.symbol,
      exchange: member.exchange,
      currency: member.currency || "USD"
    )
  catch
    :exit, reason ->
      Logger.warning(
        "SimActivator: underlying subscribe for #{member.symbol} failed: #{inspect(reason)}"
      )

      {:ok, false}
  end

  # The underlying's Polygon trades/quotes/minute bars, which is where
  # volume and a sized two-sided quote come from (IBKR's prices:SYMBOL
  # carries neither). Two steps, both needed: ensure/2 asks the hub to
  # stream the symbol, watch/1 makes PolygonRelay listen and fold it
  # into PolygonFeatures -- the run_poly_* keys ContractMonitor merges
  # into every rule snapshot. Non-fatal for the same reason as
  # ensure_underlying/1: a rule on a run_poly_* key simply fails closed
  # while the data is absent, and nothing else depends on it.
  defp ensure_polygon(member) do
    PolygonRelay.watch(member.symbol)
    PolygonSubscription.ensure(member.symbol)
  catch
    :exit, reason ->
      Logger.warning(
        "SimActivator: polygon subscribe for #{member.symbol} failed: #{inspect(reason)}"
      )

      {:ok, false}
  end

  defp resolve_for_symbol(symbol, %{"strike_selection" => "atm_offset"} = config) do
    ContractSelector.resolve(symbol, config)
  end

  defp resolve_for_symbol(_symbol, config), do: resolve_contract_template(config)

  # Cheap up-front check so an unsupported config fails before a pool
  # lookup and a round of hub RPCs. atm_offset is validated per symbol
  # in ContractSelector; everything else goes through the literal
  # template resolver.
  #
  # A multi_leg combo resolves per symbol in ContractSelector.resolve_combo/3.
  defp validate_leg_config(%{"multi_leg" => _} = config) do
    if Combo.combo?(config), do: :ok, else: {:error, :unsupported_leg_config}
  end

  defp validate_leg_config(%{"strike_selection" => "atm_offset"}), do: :ok

  defp validate_leg_config(config) do
    case resolve_contract_template(config) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp start_for_member(version, member, contract_template) do
    contract_key =
      {member.symbol, contract_template.expiry, contract_template.strike, contract_template.right}

    open_runs = Sim.list_open_sim_runs(version)

    existing_run =
      Enum.find(open_runs, fn run ->
        {run.symbol, run.expiry, run.strike, run.right} == contract_key
      end)

    case existing_run do
      %SimRun{} = run ->
        start_or_find_monitor(version, run, contract_key, member.exchange)

      nil ->
        start_new_run_and_monitor(version, member, contract_key)
    end
  end

  defp start_new_run_and_monitor(version, member, {symbol, expiry, strike, right}) do
    case Sim.open_sim_run(version, %{
           symbol: symbol,
           expiry: expiry,
           strike: strike,
           right: right,
           multiplier: 100,
           direction: version.direction
         }) do
      {:ok, run} ->
        start_or_find_monitor(version, run, {symbol, expiry, strike, right}, member.exchange)

      {:error, reason} ->
        Logger.error(
          "SimActivator: failed to open sim_run for #{version.id}/#{member.symbol}: #{inspect(reason)}"
        )

        nil
    end
  end

  # The run's own position state goes to the monitor. Without it a
  # resumed monitor started flat whatever the run held, and its next
  # entry signal wrote a SECOND entry fill into the same run,
  # overwriting entry_price/entry_at: 48 runs carried 248 extra entry
  # fills (2026-09-18 to 09-24) before this was fixed.
  # Always delegates, so an already-running monitor still goes through
  # start_monitor/5's reuse branch (update_sim_run_id/2) below.
  defp start_or_find_monitor(version, %SimRun{} = run, contract_key, exchange),
    do: start_monitor(version, run, contract_key, exchange, pricing_opts(contract_key))

  # An unbuildable OCC symbol skips THIS member only, logged. Raising
  # instead would abort SimReactivator's whole boot pass and leave every
  # later version without monitors.
  defp start_monitor(version, _run, contract_key, _exchange, {:error, reason}) do
    Logger.error("SimActivator: not starting #{version.id}/#{inspect(contract_key)} -- #{reason}")

    nil
  end

  defp start_monitor(
         version,
         %SimRun{id: run_id} = run,
         contract_key,
         exchange,
         {:ok, pricing_opts}
       ) do
    case ContractMonitor.whereis(version.id, contract_key) do
      nil ->
        spec = %{
          id: {run_id, contract_key},
          start:
            {ContractMonitor, :start_link,
             [
               [
                 exchange: exchange,
                 sim_run_id: run_id,
                 contract_key: contract_key,
                 strategy_version: version,
                 direction: version.direction,
                 quantity: 1,
                 position_open?: not is_nil(run.entry_at),
                 entered_at: run.entry_at,
                 stop_loss_price: run.stop_loss_price,
                 take_profit_price: run.take_profit_price,
                 entry_price: run.entry_price
               ] ++ pricing_opts
             ]},
          restart: :transient
        }

        case DynamicSupervisor.start_child(TradingOptionsSim.MonitorSupervisor, spec) do
          {:ok, pid} ->
            pid

          {:error, reason} ->
            Logger.error(
              "SimActivator: failed to start monitor for #{version.id}/#{inspect(contract_key)}: #{inspect(reason)}"
            )

            nil
        end

      pid ->
        # Reusing an already-running monitor (this contract's own
        # long-lived process — see ContractMonitor.registry_key/2's own
        # doc on why one can outlive any single SimRun) for `run_id` —
        # update_sim_run_id/2 is the fix for a real, confirmed-live bug:
        # without this, the monitor kept writing every subsequent
        # entry/exit onto whatever run it was originally started with,
        # silently corrupting an old, already-closed run's row instead
        # of the new one SimActivator just opened (or found). See that
        # function's own doc for the full incident.
        :ok = ContractMonitor.update_sim_run_id(pid, run_id)
        pid
    end
  end

  # Selects the pricing backend for a monitor this module starts.
  #
  # `:ibkr_live` prices from trading_hub's real option ticks (and is the
  # only backend that can ever see a two-sided quote, which
  # `ContractMonitor.fill_price_for/4` needs to fill at the touch rather
  # than at a model mid). `:black_scholes` is synthetic: a flat-IV
  # theoretical price with no bid/ask at all.
  #
  # Gated on `:pricing_backend` config rather than hardcoded so this can
  # be rolled back without a code change, and so `:test` keeps using
  # `:black_scholes` (no trading_hub node exists there — see
  # `Application.hub_client_children/0`'s own test-env skip).
  #
  # `ContractMonitor.init/1` raises if `:ibkr_live` arrives without an
  # `:occ_symbol`, so the symbol is always built here, never left for
  # the caller to remember.
  # --- multi-leg combos (TradingOptionsSim.ComboMonitor) -------------------
  #
  # One ComboMonitor per version and symbol. A running one already owns
  # its run and legs, so it is reused untouched (an idempotent re-activate,
  # or SimReactivator's retry). An open run that holds a position resumes
  # on its OWN stored legs: re-resolving from today's spot would move the
  # strikes out from under the position. Otherwise the legs are resolved
  # fresh; a flat open run is reused only if it names the same primary
  # leg, else it is closed (manual_no_entry) and a new one opened.
  defp start_combo_member(version, member) do
    case ComboMonitor.whereis(version.id, member.symbol) do
      pid when is_pid(pid) ->
        pid

      nil ->
        case open_run_for_symbol(version, member.symbol) do
          %SimRun{entry_at: %DateTime{}} = run ->
            legs = Enum.map(Sim.list_sim_run_legs(run), &leg_map/1)
            start_combo_monitor(version, member, run, legs)

          flat_run ->
            resolve_and_start_combo(version, member, flat_run)
        end
    end
  end

  defp resolve_and_start_combo(version, member, flat_run) do
    case ContractSelector.resolve_combo(member.symbol, version.option_leg_config) do
      {:ok, %{legs: legs}} ->
        primary = Combo.primary_leg(legs)

        case combo_run(version, member.symbol, primary, flat_run) do
          {:ok, run} -> start_combo_monitor(version, member, run, legs)
          nil -> nil
        end

      {:error, :hub_unavailable} ->
        Logger.warning(
          "SimActivator: #{member.symbol} combo for version #{version.id} — trading_hub didn't " <>
            "answer the contract lookup; will retry"
        )

        {:transient, member.symbol}

      {:error, reason} ->
        Logger.warning(
          "SimActivator: skipping #{member.symbol} combo for version #{version.id} — " <>
            "could not resolve listed legs (#{inspect(reason)})"
        )

        nil
    end
  end

  defp combo_run(version, symbol, primary, %SimRun{} = flat_run) do
    if same_contract?(flat_run, Map.put(primary, :symbol, symbol)) do
      {:ok, flat_run}
    else
      Sim.close_run_without_entry(flat_run, "manual_no_entry")
      combo_run(version, symbol, primary, nil)
    end
  end

  defp combo_run(version, symbol, primary, nil) do
    case Sim.open_sim_run(version, %{
           symbol: symbol,
           expiry: primary.expiry,
           strike: primary.strike,
           right: primary.right,
           multiplier: 100,
           direction: version.direction,
           structure: version.option_leg_config["multi_leg"]["structure"]
         }) do
      {:ok, run} ->
        {:ok, run}

      {:error, reason} ->
        Logger.error(
          "SimActivator: failed to open combo sim_run for #{version.id}/#{symbol}: #{inspect(reason)}"
        )

        nil
    end
  end

  defp start_combo_monitor(version, member, %SimRun{} = run, legs) do
    case combo_pricing_opts(member.symbol, legs) do
      {:ok, legs, pricing} ->
        spec = %{
          id: {:combo, version.id, member.symbol},
          start:
            {ComboMonitor, :start_link,
             [
               [
                 strategy_version: version,
                 symbol: member.symbol,
                 exchange: member.exchange,
                 sim_run_id: run.id,
                 structure: version.option_leg_config["multi_leg"]["structure"],
                 legs: legs,
                 quantity: 1,
                 position_open?: not is_nil(run.entry_at),
                 entered_at: run.entry_at,
                 stop_loss_price: run.stop_loss_price,
                 take_profit_price: run.take_profit_price,
                 entry_price: run.entry_price
               ] ++ pricing
             ]},
          restart: :transient
        }

        case DynamicSupervisor.start_child(TradingOptionsSim.MonitorSupervisor, spec) do
          {:ok, pid} ->
            pid

          {:error, {:already_started, pid}} ->
            pid

          {:error, reason} ->
            Logger.error(
              "SimActivator: failed to start combo monitor for #{version.id}/#{member.symbol}: #{inspect(reason)}"
            )

            nil
        end

      {:error, reason} ->
        Logger.error(
          "SimActivator: not starting combo #{version.id}/#{member.symbol} -- #{reason}"
        )

        nil
    end
  end

  defp leg_map(%TradingOptionsSim.Sim.SimRunLeg{} = leg),
    do: Map.take(leg, [:leg_index, :expiry, :strike, :right, :side, :ratio])

  # Every leg needs its own OCC symbol under :ibkr_live (its own quote
  # listener); none under :black_scholes.
  defp combo_pricing_opts(symbol, legs) do
    case Application.get_env(:trading_options_sim, :pricing_backend, :black_scholes) do
      :ibkr_live ->
        legs
        |> Enum.reduce_while({:ok, []}, fn leg, {:ok, acc} ->
          case occ_symbol({symbol, leg.expiry, leg.strike, leg.right}) do
            {:ok, occ} -> {:cont, {:ok, [Map.put(leg, :occ_symbol, occ) | acc]}}
            :error -> {:halt, {:error, "no valid OCC symbol for a combo leg"}}
          end
        end)
        |> case do
          {:ok, legs} -> {:ok, Enum.reverse(legs), [pricing_backend: :ibkr_live]}
          error -> error
        end

      _other ->
        {:ok, legs, [pricing_backend: :black_scholes]}
    end
  end

  @doc """
  The OCC symbol for a `{symbol, expiry, strike, right}` contract key,
  built by the shared `TradingContract.OccSymbol` (v0.2.1+), which
  replaced this app's own copy.

  It must stay **byte-identical** to what trading_hub was asked for:
  these strings are subscription and Registry keys
  (`{:ibkr_live, occ_symbol}`), so any drift is silent non-delivery. So
  the Decimal strike goes in as exact thousandths, never via a float, with
  the same rounding the old builder used. Verified identical across every
  contract this app had traded plus edge cases (sub-cent strikes, 1- and
  5-letter roots) when the swap was made.
  """
  @spec occ_symbol({String.t(), String.t(), Decimal.t(), String.t()}) ::
          {:ok, String.t()} | :error
  def occ_symbol({symbol, expiry, %Decimal{} = strike, right}) do
    thousandths = strike |> Decimal.mult(1000) |> Decimal.round(0) |> Decimal.to_integer()
    TradingContract.OccSymbol.build(symbol, expiry, {:thousandths, thousandths}, right)
  end

  def occ_symbol(_key), do: :error

  # {:ok, opts}, or {:error, reason} when :ibkr_live needs an OCC symbol
  # that can't be built (a root over 6 characters, a bad date). A monitor
  # can't subscribe to option data without it, and any substitute would
  # be silent non-delivery, so the member is skipped instead.
  defp pricing_opts(contract_key) do
    case Application.get_env(:trading_options_sim, :pricing_backend, :black_scholes) do
      :ibkr_live ->
        case occ_symbol(contract_key) do
          {:ok, occ} -> {:ok, [pricing_backend: :ibkr_live, occ_symbol: occ]}
          :error -> {:error, "no valid OCC symbol for this contract"}
        end

      _other ->
        {:ok, [pricing_backend: :black_scholes]}
    end
  end
end
