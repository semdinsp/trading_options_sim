defmodule TradingOptionsSim.ContractMonitor do
  @moduledoc """
  One GenServer per `{strategy_version_id, contract_key}` — evaluates a
  strategy version's entry/exit rules against a synthetically-priced
  option contract for exactly one underlying, and records simulated
  fills on a rule transition. See `OPTIONS_SIM_ARCHITECTURE_PLAN.md` §5.

  **Event-driven by construction, not a poll/worker loop** — reacts the
  instant a relevant tick arrives via its own local PubSub subscription
  (§4c's `PriceRelay`), the same responsiveness property
  `trading_live`'s `StrategyStockMonitor` has. See plan §5's own note on
  why this must not become a `trading_system`-style fixed-interval tick
  loop.

  NOT one monitor per strategy — matching `StrategyStockMonitor`'s
  "isolate blast radius" rationale: one contract's tick storm or a slow
  pricing lookup never delays another contract's evaluation, and a
  crash only restarts that one monitor.

  ## v1 scope

  Single-leg long/short only. Multi-leg combos (credit verticals, iron
  condors) run in `TradingOptionsSim.ComboMonitor`, which reuses this
  module's `@doc false` helpers (gating, fill pricing, commissions, risk
  levels, snapshot keys) so the two price and gate trades identically.
  Pricing defaults to synthetic
  (`TradingOptionsSim.Pricing.BlackScholes`, plan §5a v1) —
  no live options tick feed is assumed. Entry/exit rules are evaluated
  via `TradingCore.RuleEngine.evaluate/2` against a snapshot built from
  the current theoretical price/greeks plus a synthetic
  `run_current_price` key (matching the `run_` naming convention
  `TradingCore.RuleEngine`'s own moduledoc documents for caller-supplied,
  non-catalog values).

  ## v2: real IBKR quotes (opt-in, not the default)

  `:pricing_backend` (`:black_scholes` default, or `:ibkr_live`) selects
  `TradingOptionsSim.Pricing.IBKRLive` instead — see that module's own
  moduledoc for the real, confirmed-unverified risk that live greeks
  streaming may simply never arrive (an upstream `trading_hub` question,
  not a bug in this module). When `:ibkr_live` is selected, `:occ_symbol`
  (the exact string `trading_hub`'s own subscription was made with for
  this contract) is required — this module does not derive it, since
  contract-to-OCC-symbol resolution lives outside this app entirely (see
  plan §5a v2's naming note). If no real tick has arrived yet
  (`IBKRLive.latest/1` returns `{:error, :no_data}`), this monitor simply
  does not evaluate that tick — same fail-closed posture
  `TradingCore.RuleEngine` already uses for a missing signal, not a
  fallback to the synthetic pricer (mixing real and synthetic prices for
  the same contract would be worse than waiting).

  ## Fill pricing

  A fill takes the near touch of the contract's own two-sided quote
  (sell the bid, buy the ask) whenever `IBKRLive` has one, rather than
  the untradeable model mid. A forced close (`"expiry"`, `"eod_flatten"`
  -- see `@forced_exit_reasons`) crosses the full spread, since a
  deadline flatten can't be worked; a rule-triggered fill crosses only
  `:worked_spread_fraction` of it. With no usable quote (the
  Black-Scholes backend, or an IBKR contract whose quote ticks haven't
  arrived) it falls back to the model price. `fill_price_for/4` records
  which basis was used, and the slippage given up, into the persisted
  fill snapshot.

  ## Expiry handling (plan §5b)

  Tracks DTE (days to expiry, computed from `expiry`'s wire-format
  `"YYYYMMDD"` string) and force-closes with `exit_reason: "expiry"` at
  a configurable cutoff — a new lifecycle event with no stock
  equivalent, since `StrategyStockMonitor` never has to reason about a
  position's own instrument ceasing to exist.

  ## `trading_signal` integration

  On init, resolves `TradingCore.RuleEngine.signal_names/1` against
  `entry_rule`/`exit_rule` and, for each name, calls
  `TradingOptionsSim.SignalBus.request/1` (erpc's `trading_signal` via
  `SignalConnection`, ported from `StrategyStockMonitor`'s identical
  pattern) to resolve it to a canonical topic and subscribe to
  `TradingSignal.PubSub`. An incoming `{:signal, canonical_name, value}`
  broadcast is translated back to the rule tree's own name and merged
  into `last_signal_values` — carried forward into every subsequent
  price-driven evaluation's snapshot (unlike `StrategyStockMonitor`,
  which mutates one long-lived snapshot map directly, this module
  rebuilds its pricing snapshot fresh on every tick — see
  `build_snapshot/2`/`build_ibkr_live_snapshot/2` — so a received signal
  value is stashed separately and merged in at evaluation time instead).

  This app has no `trading_live`-style regime pseudo-signal concept —
  every name `signal_names/1` returns is requested from `SignalBus`
  as-is, no filtering.

  Also subscribes to this app's own local `"trading_signal:connected"`
  topic and re-subscribes on every broadcast there, same as
  `StrategyStockMonitor` — `SignalConnection` broadcasts this on every
  (re)connect, covering both "monitor started before the connection
  existed" and "connection dropped and came back."

  ## Exchange hours (plan §5c)

  `:exchange` (threaded through from `SimActivator`'s `TargetPoolMember`)
  resolves via `TradingOptionsSim.ExchangeSessionCache` to a
  `TradingCore.MarketHours.Session` at evaluation time (`session_open?/1`).
  `:exchange` is optional and predates this gate, so a `nil` exchange
  fails *open* — hours gating is additive, opt-in behavior for a member
  that specifies a real exchange, never a silent trap for one that
  doesn't. An exchange that IS set but doesn't resolve to any seeded
  session still fails closed — that's a real config mistake, not a
  member opting out. Rule evaluation
  and `last_snapshot` always update regardless of hours (same
  "observation always runs" posture `StrategyStockMonitor`'s
  `transmission_allowed?/1` uses for order transmission); only a
  triggered entry/exit transition is skipped outside session hours —
  mapped onto this app's own real action, a `SimFill`, rather than an
  IBKR order. A skipped transition is simply re-evaluated on the next
  tick, same as any other unmet rule condition — nothing is queued or
  remembered across ticks. `force_close_expiry/3` (DTE-based) and
  `TradingOptionsSim.EodCloser`'s force-close both call `submit_exit/3`
  directly, bypassing this gate — a forced flatten must go through
  regardless of hours, same as `trading_live`'s own EOD closer.
  """

  use GenServer
  require Logger

  alias TradingCore.RuleEngine
  alias TradingOptionsSim.Pricing.BlackScholes
  alias TradingOptionsSim.Pricing.IBKRLive
  alias TradingOptionsSim.Pricing.PolygonFeatures
  alias TradingOptionsSim.Sim
  alias TradingOptionsSim.SignalBus

  # How many days before expiry to force-close a still-open position,
  # to approximate avoiding assignment/exercise mechanics this simulator
  # doesn't model (plan §5b).
  @default_expiry_close_dte 1

  # Flat implied-vol assumption for v1's Black-Scholes pricer — a real
  # vol surface is explicitly out of scope (plan §5a v1). Overridable
  # per-monitor via :implied_volatility in start_link/1's opts.
  @default_implied_volatility 0.30

  @default_risk_free_rate 0.05

  # Reasons this app can never work a limit order for: a deadline close
  # goes through at whatever the book shows. These fill at the full
  # touch (sell the bid, buy the ask). Every other fill is a
  # rule-triggered transition a real desk would work, so it crosses only
  # @worked_spread_fraction of the spread.
  # stop_loss is here too: a stop is a market exit, so it crosses the
  # full spread. take_profit is a resting limit, filled like a rule exit.
  @forced_exit_reasons ~w(expiry eod_flatten stop_loss)

  # Fraction of the bid/ask spread a *worked* (rule-triggered) fill gives
  # up, measured from the mid. 0.5 would be the full touch; the default
  # models getting partially filled inside the spread. Overridable
  # per-monitor via :worked_spread_fraction in start_link/1's opts, same
  # as :implied_volatility.
  @default_worked_spread_fraction 0.25

  # A forced close (see @forced_exit_reasons) crosses the full spread:
  # 0.5 of it from mid is the touch.
  @forced_exit_spread_fraction 0.5

  # Every key this monitor can write into a rule snapshot (besides the
  # trading_signal values it merges in under their own names). The
  # contract a promoting app relies on: trading_live reads it from
  # Sim.PromotionExport to check a rule tree only references keys it
  # also supplies. ContractMonitorTest pins it against what is actually
  # written, so it cannot drift from the code.
  @pricing_keys ~w(run_current_price run_underlying_price run_delta run_gamma
                   run_theta run_vega run_implied_vol run_bid run_ask run_quote_delayed)
  @derived_keys ~w(run_spread run_spread_pct run_theta_pct run_lambda)
  # From TradingCore.Options.Derived.premium_vol_values/2; see
  # premium_vol_values/2 below.
  @vol_keys ~w(run_premium_daily_vol)
  # Session regime, same names and -1/0/1 mapping as trading_live's rules;
  # see TradingOptionsSim.RegimeCache.
  @regime_keys ~w(regime_trend_ordinal regime_vol_ordinal)
  @polygon_keys ~w(run_poly_last run_poly_spread_bps run_poly_imbalance
                   run_poly_imbalance_ema run_poly_ret_1m_bps run_poly_ret_5m_bps
                   run_poly_vwap_dev_bps run_poly_minute_volume run_poly_rel_volume)

  @doc """
  Every snapshot key a rule tree can reference that this app supplies,
  sorted. Pinned by ContractMonitorTest against what is actually
  written; see the attribute comment above.
  """
  @spec snapshot_keys() :: [String.t()]
  def snapshot_keys,
    do: Enum.sort(@pricing_keys ++ @derived_keys ++ @vol_keys ++ @regime_keys ++ @polygon_keys)

  @doc false
  def snapshot_key_groups,
    do: %{
      pricing: @pricing_keys,
      derived: @derived_keys,
      vol: @vol_keys,
      regime: @regime_keys,
      polygon: @polygon_keys
    }

  @doc """
  How this simulator prices fills and when it closes for expiry. Exported
  to trading_live so its paper fills and limit prices match: a rule fill
  at mid + `worked_spread_fraction` of the spread toward the touch, a
  forced close at `forced_exit_spread_fraction` (the touch), and a close
  once DTE <= `expiry_close_dte`. These are the defaults every monitor
  runs with; SimActivator never overrides them.
  """
  @spec execution_defaults() :: map()
  def execution_defaults do
    %{
      worked_spread_fraction: @default_worked_spread_fraction,
      forced_exit_spread_fraction: @forced_exit_spread_fraction,
      expiry_close_dte: @default_expiry_close_dte
    }
  end

  defstruct [
    :sim_run_id,
    :contract_key,
    :strategy_version,
    :symbol,
    :expiry,
    :strike,
    :right,
    :multiplier,
    :direction,
    :quantity,
    :implied_volatility,
    :risk_free_rate,
    :expiry_close_dte,
    :worked_spread_fraction,
    :entry_rule,
    :exit_rule,
    :occ_symbol,
    :exchange,
    pricing_backend: :black_scholes,
    ibkr_live_subscribed?: true,
    position_open?: false,
    # Timestamp of the entry FILL (SimFill.filled_at), not of run open
    # or of when the entry rule fired -- see min_hold_elapsed?/1.
    entered_at: nil,
    # Opt-in minimum hold in seconds. nil/absent/0 all mean NO GATE;
    # never defaulted to 0-as-configured, so every already-activated
    # version keeps today's behaviour byte-for-byte. Shared config key
    # with trading_system and trading_live: params["min_hold_seconds"].
    min_hold_seconds: nil,
    # Minutes after today's open before a new entry is allowed (0 = no
    # delay): the operator override, else params["entry_delay_minutes"],
    # else the app-wide :default_entry_delay_minutes (EntryDelay.minutes/1).
    # Updated live by {:entry_delay_minutes_updated, n}. See
    # entry_delay_elapsed?/2.
    entry_delay_minutes: 0,
    # Anti-churn, both opt-in via params and 0/absent = off. See
    # entry_confirmed?/2 and cooled_down?/2.
    entry_confirm_seconds: 0,
    reentry_cooldown_seconds: 0,
    # params["reentry_cooldown_after_loss_seconds"]: seconds, or
    # :rest_of_session, used instead of reentry_cooldown_seconds after a
    # losing exit; nil = off. Read with Map.get: a monitor started before
    # this field existed doesn't have it.
    reentry_cooldown_after_loss: nil,
    # params["skip_entry_when_exit_true"] (default on): skip an entry
    # while the version's own exit rule is already true, and how many
    # ticks it has skipped. See exit_rule_true_at_entry?/2.
    skip_entry_when_exit_true: true,
    entries_skipped_exit_true: 0,
    # When the entry rule last turned true (nil while it's false), when
    # this monitor's contract last exited, and whether that exit lost.
    entry_true_since: nil,
    last_exit_at: nil,
    last_exit_loss?: false,
    last_snapshot: %{},
    # When last_snapshot was last rebuilt, and (:ibkr_live only) the
    # hub timestamps of the option tick and bid/ask quote it was built
    # from. Display only: the version page shows their ages so a quiet
    # contract ("no new data") can be told apart from a stale one.
    evaluated_at: nil,
    option_tick_at: nil,
    quote_at: nil,
    # Set once an unpriced fill has been skipped and logged, cleared by
    # the next priced fill -- one warning per episode, not one per tick.
    unpriced_warned?: false,
    # Stop-loss / take-profit levels for the open position, set at entry
    # from params["risk_controls"] (nil when the version has none). See
    # risk_exit/2.
    stop_loss_price: nil,
    take_profit_price: nil,
    # Premium paid for the open position, and the ExitStrategy running
    # state (ratcheted_at / trailing_high_water_mark) for
    # params["exit_strategy"]. See maybe_move_stop/2.
    entry_price: nil,
    exit_state: %{},
    # Same warn-once shape for the staleness gate in evaluate_ibkr_live/2.
    stale_warned?: false,
    # :stale / :underlying_gap while IBKR's model price can't be trusted
    # for an entry (price_source/3); nil otherwise. Exits are unaffected.
    entry_blocked_reason: nil,
    # True until resume_from_db/1 has read this contract's open run and
    # last exit from the database. Nothing trades while it is set.
    resume_pending?: true,
    signal_names: [],
    canonical_names: %{},
    last_signal_values: %{}
  ]

  @type t :: %__MODULE__{}

  @type contract_key :: {String.t(), String.t(), Decimal.t(), String.t()}

  @doc """
  Builds the `{strategy_version_id, contract_key_string}` Registry key —
  `contract_key` is serialized as a stable string per plan §1
  (`"AAPL:20270115:150.00:C"`).

  Keyed by `strategy_version_id`, not `sim_run_id` — this monitor's
  identity is the (version, contract) pair it's watching, which stays
  stable across an entry/exit cycle even though the `SimRun` underneath
  it closes and (on the next activation) a new one opens. Re-keyed
  2026-09-15 from the original `{sim_run_id, contract_key}` scheme:
  once a run closed, its monitor — genuinely still alive, still
  watching for the next entry signal — became permanently
  undiscoverable by `whereis/2`, since the closed run's own id was the
  only key anything had left to look it up by. Confirmed live: this
  made `StrategyVersionDetailLive` (and `SimActivator.deactivate/1`)
  unable to tell "monitor alive but flat" apart from "never activated"
  the instant a rule-triggered exit fired — both showed as "Not
  running" even though the process was running and correctly evaluating
  ticks. `strategy_version_id` never changes for the life of a running
  monitor, so this gap can't recur.
  """
  @spec registry_key(String.t(), contract_key()) :: {String.t(), String.t()}
  def registry_key(strategy_version_id, {symbol, expiry, strike, right}) do
    {strategy_version_id, "#{symbol}:#{expiry}:#{Decimal.to_string(strike)}:#{right}"}
  end

  def start_link(opts) do
    strategy_version = Keyword.fetch!(opts, :strategy_version)
    contract_key = Keyword.fetch!(opts, :contract_key)

    GenServer.start_link(__MODULE__, opts,
      name:
        {:via, Registry,
         {TradingOptionsSim.MonitorRegistry, registry_key(strategy_version.id, contract_key)}}
    )
  end

  @doc """
  Every running monitor for `strategy_version_id`, as `{symbol, pid}`,
  whatever contract each is on.

  Use this rather than `whereis/2` whenever the contract isn't known up
  front. For an `atm_offset` version it never is: the strike is resolved
  from spot at activation, so a caller that tried to rebuild the key
  from the leg config (as `StrategyVersionDetailLive` and
  `SimActivator.deactivate/1` both did until 2026-09-24) could not find
  a monitor that was running perfectly well.
  """
  @spec monitors_for_version(String.t()) :: [{String.t(), pid()}]
  def monitors_for_version(strategy_version_id) do
    TradingOptionsSim.MonitorRegistry
    |> Registry.select([{{{strategy_version_id, :"$1"}, :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.filter(fn {contract, _pid} -> is_binary(contract) end)
    |> Enum.map(fn {contract, pid} -> {contract |> String.split(":") |> hd(), pid} end)
  end

  @doc "Looks up the running monitor for `{strategy_version_id, contract_key}`, if any."
  @spec whereis(String.t(), contract_key()) :: pid() | nil
  def whereis(strategy_version_id, contract_key) do
    case Registry.lookup(
           TradingOptionsSim.MonitorRegistry,
           registry_key(strategy_version_id, contract_key)
         ) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  end

  @doc "A dashboard-facing read of this monitor's current price/greeks/position state."
  @spec snapshot(pid()) :: map()
  def snapshot(pid) do
    GenServer.call(pid, :snapshot)
  end

  @doc """
  Synchronously flattens any open position (same fail-safe behavior as
  the async `{:force_close_eod, reason}` message `EodCloser` sends — a
  no-op if flat, or if no snapshot has been priced yet) and only then
  returns. `SimActivator.deactivate/1` calls this before terminating
  the monitor's own supervisor child, so a deliberate deactivation can
  never race "the process gets killed before its exit fill is
  recorded" the way sending `{:force_close_eod, reason}` and
  immediately calling `DynamicSupervisor.terminate_child/2` could.
  `reason` is stored as `SimRun.exit_reason` via `to_string/1` — pass
  an atom (`:manual`, matching `trading_live`'s own established
  operator-triggered-close convention) or a string.
  """
  @spec force_close(pid(), atom() | String.t()) :: :ok
  def force_close(pid, reason) do
    GenServer.call(pid, {:force_close, reason})
  end

  @doc """
  Points this monitor at a different `SimRun` — call this when reusing
  an already-running (flat) monitor for a fresh activation, before it
  can possibly submit another entry.

  Necessary because this monitor is now long-lived across activate/
  deactivate and entry/exit cycles (`whereis/2` keyed by
  `{strategy_version_id, contract_key}`, not by any one `SimRun` — see
  `registry_key/2`'s own doc), but `state.sim_run_id` was otherwise
  only ever set once, at `init/1`. Confirmed live 2026-09-15 as a real,
  serious bug: `SimActivator.start_or_find_monitor/4` reusing an
  existing monitor for a new run never told it about that new run's
  id, so every subsequent entry/exit after the monitor's very first
  cycle silently overwrote the *original* run's row with fresh
  entry/exit data — one corrupted run was found with `exit_at` earlier
  than its own `entry_at`, from two different real trade cycles
  smashed into one row. A no-op if this monitor is currently mid-
  position (`position_open?: true`) — switching run identity out from
  under an open position would orphan whatever gets submitted next;
  the caller (`SimActivator`) only ever calls this for a monitor it
  already confirmed is flat.
  """
  @spec update_sim_run_id(pid(), String.t()) :: :ok
  def update_sim_run_id(pid, sim_run_id) do
    GenServer.call(pid, {:update_sim_run_id, sim_run_id})
  end

  @impl true
  def init(opts) do
    sim_run_id = Keyword.fetch!(opts, :sim_run_id)
    {symbol, expiry, strike, right} = Keyword.fetch!(opts, :contract_key)
    strategy_version = Keyword.fetch!(opts, :strategy_version)
    direction = Keyword.get(opts, :direction, "long")
    quantity = Keyword.get(opts, :quantity, 1)
    multiplier = Keyword.get(opts, :multiplier, 100)
    pricing_backend = Keyword.get(opts, :pricing_backend, :black_scholes)
    occ_symbol = Keyword.get(opts, :occ_symbol)

    if pricing_backend == :ibkr_live and is_nil(occ_symbol) do
      raise ArgumentError, ":occ_symbol is required when :pricing_backend is :ibkr_live"
    end

    Phoenix.PubSub.subscribe(TradingOptionsSim.PubSub, "prices:#{symbol}")

    # Operator changes to the entry delay arrive here live; see
    # TradingOptionsSim.EntryDelay.
    Phoenix.PubSub.subscribe(
      TradingOptionsSim.PubSub,
      TradingOptionsSim.EntryDelay.topic(strategy_version.id)
    )

    rules = strategy_version.rules || %{}
    entry_rule = Map.get(rules, "entry")
    exit_rule = Map.get(rules, "exit")

    signal_names =
      (RuleEngine.signal_names(entry_rule) ++ RuleEngine.signal_names(exit_rule))
      |> Enum.uniq()

    Phoenix.PubSub.subscribe(TradingOptionsSim.PubSub, "trading_signal:connected")
    canonical_names = subscribe_to_signals(signal_names)

    state = %__MODULE__{
      sim_run_id: sim_run_id,
      contract_key: {symbol, expiry, strike, right},
      strategy_version: strategy_version,
      symbol: symbol,
      expiry: expiry,
      strike: strike,
      right: right,
      multiplier: multiplier,
      direction: direction,
      quantity: quantity,
      implied_volatility: Keyword.get(opts, :implied_volatility, @default_implied_volatility),
      risk_free_rate: Keyword.get(opts, :risk_free_rate, @default_risk_free_rate),
      expiry_close_dte: Keyword.get(opts, :expiry_close_dte, @default_expiry_close_dte),
      worked_spread_fraction:
        opts
        |> Keyword.get(:worked_spread_fraction, @default_worked_spread_fraction)
        |> to_string()
        |> Decimal.new(),
      entry_rule: entry_rule,
      exit_rule: exit_rule,
      occ_symbol: occ_symbol,
      exchange: Keyword.get(opts, :exchange),
      pricing_backend: pricing_backend,
      ibkr_live_subscribed?: pricing_backend != :ibkr_live,
      position_open?: Keyword.get(opts, :position_open?, false),
      # Set together with position_open? when SimActivator resumes a run
      # that already holds a position, so min_hold counts from the real
      # entry rather than from the restart.
      entered_at: Keyword.get(opts, :entered_at),
      # A resumed run brings its own levels back (SimActivator passes them
      # from the SimRun), so a restart can't drop a position's stop.
      stop_loss_price: Keyword.get(opts, :stop_loss_price),
      take_profit_price: Keyword.get(opts, :take_profit_price),
      # The persisted stop already reflects any ratchet/trail before the
      # restart; exit_state starts empty, which is safe because a moved
      # stop only ever tightens (see apply_moved_stop/4). The excursion it
      # tracks restarts too, so a resumed position's is flagged as partial
      # (see excursion_context/3).
      entry_price: Keyword.get(opts, :entry_price),
      exit_state:
        if(Keyword.get(opts, :position_open?, false), do: %{excursion_resumed: true}, else: %{}),
      min_hold_seconds: min_hold_seconds(strategy_version),
      entry_delay_minutes: TradingOptionsSim.EntryDelay.minutes(strategy_version),
      entry_confirm_seconds: param_seconds(strategy_version, "entry_confirm_seconds"),
      reentry_cooldown_seconds: param_seconds(strategy_version, "reentry_cooldown_seconds"),
      reentry_cooldown_after_loss: loss_cooldown(strategy_version),
      skip_entry_when_exit_true: skip_entry_when_exit_true?(strategy_version),
      signal_names: signal_names,
      canonical_names: canonical_names
    }

    {:ok, state, {:continue, :resume_from_db}}
  end

  # The database, not the start opts, says whether this contract holds a
  # position. The opts are fixed when SimActivator starts the monitor, so
  # a supervisor restart after a crash replays them as they were then:
  # the run the monitor held at activation (often long closed) and that
  # moment's position flag. On 2026-11-02 a crash mid-position restarted
  # 6 monitors flat, leaving their runs open with nothing to exit them;
  # EodCloser skipped them because each monitor reported flat.
  #
  # An open run with an entry resumes, with its persisted levels. With
  # none, a position flag on a run that is closed or gone is stale and is
  # dropped (the next entry opens a fresh run via ensure_open_run/1). The
  # cooldown's last exit is seeded here too.
  #
  # Runs after init/1, not in it: init/1 runs inside MonitorSupervisor,
  # which serves one start at a time, and the crash that triggers a
  # restart is often the database being unavailable. A failed read keeps
  # resume_pending? set (no trading, no forced close) and retries on a
  # timer, so an outage neither stalls the supervisor nor burns through
  # its restart limit.
  @resume_retry_ms 1_000

  defp resume_from_db(state) do
    state
    |> apply_open_run()
    |> Map.merge(seed_last_exit(state.strategy_version, state.symbol))
    |> Map.put(:resume_pending?, false)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning(
        "ContractMonitor: #{state.symbol} #{state.expiry} #{Decimal.to_string(state.strike)}#{state.right} " <>
          "could not read its open run, retrying: #{Exception.message(error)}"
      )

      Process.send_after(self(), :resume_from_db, @resume_retry_ms)
      state
  end

  defp apply_open_run(state) do
    case Sim.open_entered_run_for_contract(state.strategy_version.id, state.contract_key) do
      %Sim.SimRun{} = run ->
        %{
          state
          | sim_run_id: run.id,
            position_open?: true,
            entered_at: run.entry_at,
            entry_price: run.entry_price,
            stop_loss_price: run.stop_loss_price,
            take_profit_price: run.take_profit_price,
            exit_state: %{excursion_resumed: true}
        }
        |> Map.put(:underlying_stop, (run.context || %{})["underlying_stop_level"])

      nil ->
        if state.position_open? and not Sim.sim_run_open?(state.sim_run_id) do
          %{
            state
            | position_open?: false,
              entered_at: nil,
              entry_price: nil,
              stop_loss_price: nil,
              take_profit_price: nil,
              exit_state: %{}
          }
        else
          state
        end
    end
  end

  # Starting the shared IBKRLive listener is deliberately NOT done in
  # init/1. ContractMonitor and IBKRLive are both children of the same
  # DynamicSupervisor (TradingOptionsSim.MonitorSupervisor), and a
  # DynamicSupervisor serves one start_child/2 at a time -- so calling
  # start_child from inside ContractMonitor.init/1 deadlocks: the
  # supervisor is blocked waiting for this init to return, and this init
  # is blocked waiting for the supervisor to start IBKRLive.
  #
  # Observed live 2026-09-17 on the first restart after :ibkr_live was
  # wired up: one monitor sat in `status: :waiting` with a 56-message
  # queue, `Process.alive?` true (so supervision saw a healthy child and
  # nothing ever retried), and monitors 2..10 never started because they
  # were queued behind it on the same supervisor. The stack was exactly
  # gen.do_call -> maybe_start_ibkr_live -> init/1.
  #
  # handle_continue/2 runs immediately after init/1 returns, before any
  # other message is processed, so the listener is still attached before
  # the first tick can arrive -- but the supervisor is free by then.
  @impl true
  def handle_continue(:resume_from_db, state) do
    {:noreply, resume_from_db(state), {:continue, :start_ibkr_live}}
  end

  def handle_continue(:start_ibkr_live, %{pricing_backend: :ibkr_live} = state) do
    maybe_prewarm_atr(state)

    subscribed? =
      start_ibkr_live(
        state.occ_symbol,
        state.symbol,
        state.expiry,
        state.strike,
        state.right
      )

    {:noreply, %{state | ibkr_live_subscribed?: subscribed?}}
  end

  def handle_continue(:start_ibkr_live, state) do
    maybe_prewarm_atr(state)
    {:noreply, state}
  end

  # Every entry reads the underlying's daily ATR from trading_signal's
  # cache (an "atr" version for its levels, every version for the stop
  # ladder's underlying rungs); start the fetch now so that read hits.
  defp maybe_prewarm_atr(%{symbol: symbol}) when is_binary(symbol),
    do: TradingOptionsSim.DailyAtr.prewarm(symbol)

  defp maybe_prewarm_atr(_state), do: :ok

  @impl true
  def terminate(_reason, %{pricing_backend: :ibkr_live, occ_symbol: occ_symbol}) do
    case IBKRLive.whereis(occ_symbol) do
      nil -> :ok
      pid -> IBKRLive.detach(pid)
    end
  end

  def terminate(_reason, _state), do: :ok

  # Starts (or finds an already-running) IBKRLive listener for this
  # contract's OCC symbol when :ibkr_live is selected (a no-op in
  # :black_scholes mode, returns true — "subscribed" is meaningless
  # off this backend), and registers this monitor as depending on it
  # via IBKRLive.attach/1 — see that module's own moduledoc for the
  # real-trading_hub-subscription lifecycle this attach/detach pairing
  # drives. Multiple ContractMonitors for the same contract share one
  # listener (Registry-keyed by occ_symbol, not by this monitor's own
  # {strategy_version_id, contract_key}) — each one attach/1es on its own init/1
  # and detach/1es on its own terminate/2, so the listener's real
  # trading_hub subscription only ever drops once every monitor sharing
  # it has gone.
  #
  # Never fatal — a failed real subscribe RPC (see IBKRLive's own
  # moduledoc for why: matches trading_live's StrategyStockMonitor
  # precedent) means this returns false rather than crashing the
  # monitor; the caller (this module's own :snapshot handler, ultimately
  # SimActivator.activate/1 and the UI) is responsible for surfacing
  # that to an operator rather than leaving it a silent log line.
  #
  # Only ever called from handle_continue/2's :ibkr_live clause, never
  # from init/1 — see that callback for the DynamicSupervisor deadlock
  # this ordering avoids.
  @doc false
  def start_ibkr_live(occ_symbol, symbol, expiry, strike, right) do
    # underlying_symbol is required alongside sec_type/expiry/strike/right
    # — this is what trading_hub actually sends as the wire Contract.symbol
    # field; occ_symbol is purely trading_hub's own tracking key/PubSub
    # topic, not something TWS can resolve an OPT contract from. Confirmed
    # via trading_hub's own PR #105 (subscribe_symbol/3 now returns
    # {:error, {:sec_type_mismatch, ...}} if a bare underlying ticker is
    # reused as the tracking symbol for an option while already subscribed
    # as a stock — this field is what avoids relying on that at all).
    contract = %{
      sec_type: "OPT",
      underlying_symbol: symbol,
      expiry: expiry,
      strike: Decimal.to_float(strike),
      right: right
    }

    pid =
      case IBKRLive.whereis(occ_symbol) do
        nil ->
          case DynamicSupervisor.start_child(
                 TradingOptionsSim.MonitorSupervisor,
                 {IBKRLive, occ_symbol: occ_symbol, contract: contract}
               ) do
            {:ok, pid} -> pid
            {:error, {:already_started, pid}} -> pid
          end

        pid ->
          pid
      end

    {:ok, subscribed?: subscribed?} = IBKRLive.attach(pid)
    subscribed?
  end

  @impl true
  def handle_call(:snapshot, _from, state) do
    reply = %{
      symbol: state.symbol,
      expiry: state.expiry,
      strike: state.strike,
      right: state.right,
      direction: state.direction,
      exchange: state.exchange,
      sim_run_id: state.sim_run_id,
      position_open?: state.position_open?,
      entered_at: state.entered_at,
      min_hold_seconds: state.min_hold_seconds,
      entry_delay_minutes: state.entry_delay_minutes,
      entry_delay_active?: not entry_delay_elapsed?(state, DateTime.utc_now()),
      expiry_close_dte: state.expiry_close_dte,
      ibkr_live_subscribed?: state.ibkr_live_subscribed?,
      last_snapshot: state.last_snapshot,
      evaluated_at: state.evaluated_at,
      option_tick_at: state.option_tick_at,
      quote_at: state.quote_at,
      max_tick_age_ms: max_tick_age_ms(),
      entry_blocked_reason: Map.get(state, :entry_blocked_reason),
      entry_skips: Map.get(state, :entry_skips, %{}),
      skip_entry_when_exit_true: Map.get(state, :skip_entry_when_exit_true, true),
      entries_skipped_exit_true: Map.get(state, :entries_skipped_exit_true, 0)
    }

    {:reply, reply, state}
  end

  # Synchronous counterpart of the {:force_close_eod, reason} message
  # `EodCloser` sends, for a caller (`Sim.deactivate_strategy_version/1`)
  # that must know the flatten attempt has actually completed before it
  # goes on to terminate this process's own supervisor child — see
  # `force_close/2`'s own doc for why that ordering matters. Same
  # fail-safe logic (`do_force_close/2`), just awaited via
  # `GenServer.call/2` instead of fired via `send/2`.
  def handle_call({:force_close, reason}, _from, state) do
    {:reply, :ok, do_force_close(state, reason)}
  end

  # See update_sim_run_id/2's own doc — a no-op while a position is
  # actually open (mid-position is never a valid time to redirect which
  # run this monitor is tracking), so a caller sequencing this before a
  # potential entry doesn't need its own extra flat-check first.
  def handle_call({:update_sim_run_id, _sim_run_id}, _from, %{position_open?: true} = state) do
    Logger.warning(
      "ContractMonitor: #{state.symbol} ignored update_sim_run_id/2 while a position is open"
    )

    {:reply, :ok, state}
  end

  def handle_call({:update_sim_run_id, sim_run_id}, _from, state) do
    {:reply, :ok, %{state | sim_run_id: sim_run_id}}
  end

  # A %TradingHub.Message{type: :price} broadcast from PriceRelay — the
  # underlying's own tick, always subscribed (see init/1). In
  # :black_scholes mode this alone drives evaluation, since the pricer
  # computes the option price on-demand from it. In :ibkr_live mode this
  # is only useful for tracking spot in the snapshot; the real trigger is
  # the option contract's OWN quote/greeks tick, handled below — this
  # matches how a real options tick stream works (the underlying and its
  # option quote arrive as genuinely separate broadcasts), rather than
  # pretending an underlying tick alone tells you anything new about the
  # option's own live price.
  #
  # Recognized structurally (see IbPortfolio.Message's own moduledoc for
  # why this app has no compile-time TradingHub dependency).
  @impl true
  def handle_info(%{__struct__: TradingHub.Message, type: :price, data: data} = message, state) do
    case underlying_price(data) do
      nil ->
        {:noreply, state}

      spot ->
        case state.pricing_backend do
          :black_scholes ->
            {:noreply, evaluate_black_scholes(state, spot)}

          # Kept with its time as the second live underlying for the gap
          # check (live_underlying/4). Map.put so a hot reload doesn't
          # crash monitors whose struct predates the field.
          :ibkr_live ->
            state = Map.put(state, :ibkr_underlying, {spot, message_time(message)})
            {:noreply, evaluate_ibkr_live(state, spot)}
        end
    end
  end

  # A resolved trading_signal value — merged into last_signal_values
  # (never evaluated immediately, unlike StrategyStockMonitor: this
  # monitor's own trigger is always the next price tick, matching
  # evaluate_ibkr_live/2's identical "cache and wait for the next price
  # tick" posture for real greeks).
  def handle_info({:signal, canonical_name, value}, state) do
    name = Map.get(state.canonical_names, canonical_name, canonical_name)
    {:noreply, put_in(state.last_signal_values[name], value)}
  end

  # The value went away upstream: trading_signal clears a signal when it
  # can't be computed (warming up at the open, outside 09:30-16:00 ET,
  # non-trading days, a failed source fetch such as the Cboe gamma feed),
  # and broadcasts this once. Drop it so the key is absent from the next
  # snapshot and any rule on it fails closed, rather than trading on the
  # last value forever. Same key mapping as {:signal, ...} above.
  def handle_info({:signal_cleared, canonical_name}, state) do
    name = Map.get(state.canonical_names, canonical_name, canonical_name)
    {:noreply, %{state | last_signal_values: Map.delete(state.last_signal_values, name)}}
  end

  def handle_info(:trading_signal_connected, state) do
    canonical_names = subscribe_to_signals(state.signal_names)
    {:noreply, %{state | canonical_names: Map.merge(state.canonical_names, canonical_names)}}
  end

  # Forced end-of-day close — sent by TradingOptionsSim.EodCloser once
  # this contract's exchange is within its own configured window of
  # closing. Skips maybe_transition/2 (and therefore session_open?/1)
  # entirely — a forced close on a deadline, not a rule-triggered one,
  # same posture force_close_expiry/3 already takes for DTE-based
  # closes. Uses the monitor's own last_snapshot (the most recent priced
  # tick) rather than re-pricing — EodCloser has no spot price of its
  # own to hand back. A flat monitor (no open position, or no snapshot
  # priced yet) is a no-op; `reason` is always `:eod_flatten`.
  def handle_info(:resume_from_db, %{resume_pending?: true} = state) do
    {:noreply, resume_from_db(state)}
  end

  def handle_info(:resume_from_db, state), do: {:noreply, state}

  # EodCloser found an open run with an entry that no monitor holds (see
  # EodCloser.adopt_orphaned_runs/2). A flat monitor re-reads its open
  # run and takes it over; one holding a position ignores the request.
  def handle_info(:adopt_open_run, %{position_open?: false} = state),
    do: {:noreply, resume_from_db(%{state | resume_pending?: true})}

  def handle_info(:adopt_open_run, state), do: {:noreply, state}

  def handle_info({:force_close_eod, reason}, state) do
    {:noreply, do_force_close(state, reason)}
  end

  # An operator changed this version's entry delay (TradingOptionsSim.EntryDelay
  # broadcasts the effective value). Gates the next entry check only;
  # exits and forced closes never read it.
  def handle_info({:entry_delay_minutes_updated, minutes}, state)
      when is_integer(minutes) and minutes >= 0 do
    {:noreply, %{state | entry_delay_minutes: minutes}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # Until the open run is read, position_open? may be the stale opts flag.
  defp do_force_close(%{resume_pending?: true} = state, _reason), do: state

  defp do_force_close(%{position_open?: false} = state, reason),
    do: maybe_close_stop_ladders(state, reason)

  defp do_force_close(%{last_snapshot: snapshot} = state, _reason)
       when map_size(snapshot) == 0 do
    Logger.warning(
      "ContractMonitor: #{state.symbol} force-close skipped — no priced snapshot yet"
    )

    state
  end

  defp do_force_close(state, reason) do
    state
    |> submit_exit(state.last_snapshot, to_string(reason))
    |> maybe_close_stop_ladders(reason)
  end

  # -- Stop ladder ------------------------------------------------------------
  #
  # Every entered run carries a TradingOptionsSim.StopLadder: virtual stops
  # (premium %, underlying ATR multiples, a time stop; each with and
  # without the take-profit) fed the same ticks as the run, and kept
  # running after the real run closes on its stop or target, until the
  # rule exit or the end of the session closes them. Held in
  # state[:stop_ladders] (read with Map.get, so a monitor started before
  # the key existed works), one per run, so a re-entry runs alongside the
  # previous run's ladder. A restart or deactivation drops ladders still
  # open, so a run's ladder is complete only when every rung has a row
  # (Sim.stop_sizing/2 counts only complete ones). Never fails a tick:
  # a write error is logged and the rows are dropped.
  defp start_stop_ladder(state, run, price, action, take_profit_price, snapshot) do
    ladder =
      TradingOptionsSim.StopLadder.new(%{
        sim_run_id: run.id,
        strategy_version_id: state.strategy_version.id,
        direction: state.direction,
        right: state.right,
        entry_at: run.entry_at,
        entry_price: price,
        risk_at_entry: run.risk_at_entry,
        multiplier: state.multiplier,
        quantity: state.quantity,
        entry_commission: estimate_commission(state, price, action),
        take_profit_price: take_profit_price,
        underlying_at_entry: number_or_nil(snapshot["run_underlying_price"]),
        atr20m: ladder_atr20m(state),
        min_hold_seconds: state.min_hold_seconds
      })

    Map.put(state, :stop_ladders, [ladder | Map.get(state, :stop_ladders, [])])
  rescue
    error ->
      Logger.warning(
        "ContractMonitor: #{state.symbol} stop ladder not started: #{Exception.message(error)}"
      )

      state
  end

  defp ladder_atr20m(state) do
    case TradingOptionsSim.DailyAtr.atr(state.symbol) do
      {:ok, atr} -> TradingOptionsSim.StopLadder.atr20m(atr)
      _ -> nil
    end
  end

  defp number_or_nil(n) when is_number(n), do: n / 1
  defp number_or_nil(_n), do: nil

  defp step_stop_ladders(state, snapshot) do
    case Map.get(state, :stop_ladders, []) do
      [] ->
        state

      ladders ->
        now = DateTime.utc_now()
        tick = ladder_tick(state, snapshot)

        cond do
          not state.strategy_version.overnight_hold and closing_soon?(state) ->
            finish_stop_ladders(
              state,
              ladders,
              &TradingOptionsSim.StopLadder.close_all(&1, "eod", tick, now)
            )

          session_open?(state) ->
            finish_stop_ladders(state, ladders, &TradingOptionsSim.StopLadder.step(&1, tick, now))

          true ->
            state
        end
    end
  end

  @ladder_eod_reasons ~w(eod_flatten expiry)

  defp maybe_close_stop_ladders(state, reason) do
    ladders = Map.get(state, :stop_ladders, [])

    if ladders != [] and to_string(reason) in @ladder_eod_reasons and
         map_size(state.last_snapshot) > 0 do
      tick = ladder_tick(state, state.last_snapshot)
      now = DateTime.utc_now()

      finish_stop_ladders(
        state,
        ladders,
        &TradingOptionsSim.StopLadder.close_all(&1, "eod", tick, now)
      )
    else
      state
    end
  end

  defp finish_stop_ladders(state, ladders, fun) do
    {ladders, rows} =
      Enum.reduce(ladders, {[], []}, fn ladder, {kept, rows} ->
        {ladder, closed} = fun.(ladder)
        kept = if TradingOptionsSim.StopLadder.done?(ladder), do: kept, else: [ladder | kept]
        {kept, rows ++ closed}
      end)

    write_stop_ladder_rows(state, rows)
    Map.put(state, :stop_ladders, Enum.reverse(ladders))
  end

  defp write_stop_ladder_rows(_state, []), do: :ok

  defp write_stop_ladder_rows(state, rows) do
    Sim.insert_stop_ladder_rows(rows)

    for %{rung_kind: "premium", rung_value: nil, with_tp: false} = row <- rows,
        do: Sim.record_shadow_exit(row.sim_run_id, row)

    :ok
  rescue
    error ->
      Logger.warning(
        "ContractMonitor: #{state.symbol} #{length(rows)} stop ladder rows not written: #{Exception.message(error)}"
      )

      :ok
  end

  defp ladder_tick(state, snapshot) do
    {bid, ask} =
      case quote_from(snapshot) do
        {bid, ask} -> {bid, ask}
        nil -> {nil, nil}
      end

    %{
      mid: quote_mid(snapshot),
      bid: bid,
      ask: ask,
      premium: premium(snapshot),
      underlying: number_or_nil(snapshot["run_underlying_price"]),
      rule_exit?: RuleEngine.evaluate(state.exit_rule, snapshot) == true
    }
  end

  # See StrategyStockMonitor.subscribe_to_signals/1's identical
  # implementation/comment for why both the SignalBus.request/1 call and
  # the subsequent Phoenix.PubSub.subscribe/2 are required, and why
  # ArgumentError/:exit here are swallowed rather than crashing this
  # monitor's init/1 — TradingSignal.PubSub or SignalConnection not being
  # up yet just means "retry on the next :trading_signal_connected
  # broadcast," not a fatal error for a contract monitor that may have
  # nothing to do with live signals failing.
  @doc false
  def subscribe_to_signals(signal_names) do
    Map.new(signal_names, fn name -> {name, SignalBus.request(name)} end)
    |> Enum.reduce(%{}, fn
      {name, {:ok, topic}}, acc ->
        subscribe_once(TradingSignal.PubSub, topic)
        canonical_name = String.trim_leading(topic, "signals:")
        Map.put(acc, canonical_name, name)

      {name, {:error, reason}}, acc ->
        Logger.debug(
          "ContractMonitor: could not request signal #{name}: #{inspect(reason)} " <>
            "— will retry on next :trading_signal_connected"
        )

        acc
    end)
  catch
    :error, %ArgumentError{} ->
      Logger.debug(
        "ContractMonitor: TradingSignal.PubSub not reachable yet, will retry on next :trading_signal_connected"
      )

      %{}

    :exit, _reason ->
      Logger.debug(
        "ContractMonitor: TradingOptionsSim.SignalConnection unavailable, will retry on next :trading_signal_connected"
      )

      %{}
  end

  # Phoenix.PubSub.subscribe/2 is NOT idempotent: subscribing twice
  # delivers every broadcast twice. This runs on every
  # :trading_signal_connected, and TradingSignal.PubSub is a LOCAL server
  # here, so the first registration survives trading_signal restarting.
  # Each reconnect used to add another copy: 83 topics were held twice
  # across 75 monitors after one trading_signal restart on 2026-09-24.
  # Same fix as trading_live's PubSubOnce (its PR #238).
  defp subscribe_once(pubsub, topic) do
    unless topic in Registry.keys(pubsub, self()) do
      Phoenix.PubSub.subscribe(pubsub, topic)
    end

    :ok
  end

  @doc false
  def underlying_price(%{last: last}) when is_number(last), do: last

  def underlying_price(%{bid: bid, ask: ask}) when is_number(bid) and is_number(ask),
    do: (bid + ask) / 2

  def underlying_price(_data), do: nil

  defp evaluate_black_scholes(state, spot) do
    dte = days_to_expiry(state.expiry)

    cond do
      dte <= 0 and state.position_open? ->
        force_close_expiry(state, spot, dte)

      dte <= 0 ->
        state

      true ->
        priced = price_contract_black_scholes(state, spot, dte)
        snapshot = build_snapshot(priced, spot, signal_values(state), state.implied_volatility)

        state
        |> Map.put(:last_snapshot, snapshot)
        |> Map.put(:evaluated_at, DateTime.utc_now())
        |> maybe_transition_before_expiry(snapshot, dte)
    end
  end

  # Every underlying tick in :ibkr_live mode reads whatever the option's
  # own listener last cached (IBKRLive.latest/1) — an underlying tick
  # never blocks on the option quote arriving, it just re-checks the most
  # recent one. {:error, :no_data} (no real tick has arrived for this
  # contract yet) means this evaluation is skipped entirely — fail
  # closed, never fall back to the synthetic pricer for a contract this
  # monitor was explicitly told to price with real quotes (see this
  # module's own moduledoc on why mixing the two would be worse).
  defp evaluate_ibkr_live(state, spot) do
    dte = days_to_expiry(state.expiry)

    cond do
      dte <= 0 and state.position_open? ->
        force_close_expiry(state, spot, dte)

      dte <= 0 ->
        state

      true ->
        case IBKRLive.latest(state.occ_symbol) do
          {:error, :no_data} ->
            state

          {:ok, tick} ->
            now = DateTime.utc_now()
            state = %{state | option_tick_at: tick[:at], quote_at: quote_received_at(tick)}

            fresh? = fresh?(tick, now)
            tick = drop_stale_quote(tick, now)
            values = signal_values(state)

            live =
              live_underlying(
                tick,
                values["run_poly_last"],
                Map.get(state, :ibkr_underlying),
                now
              )

            source = price_source(tick, fresh?, live)

            cond do
              fresh? ->
                snapshot = build_ibkr_live_snapshot(tick, spot, values, source)

                %{state | stale_warned?: false, evaluated_at: now}
                |> note_price_source(source)
                |> Map.put(:last_snapshot, snapshot)
                |> maybe_transition_before_expiry(snapshot, dte)

              # A stale model with a fresh quote: exits keep running on
              # the quote mid, entries stay blocked (trading_live PR #393).
              source == {:quote_mid, :stale} and state.position_open? ->
                snapshot = build_ibkr_live_snapshot(tick, spot, values, source)

                state
                |> warn_stale(tick[:at])
                |> Map.put(:evaluated_at, now)
                |> Map.put(:last_snapshot, snapshot)
                |> maybe_transition_before_expiry(snapshot, dte)

              true ->
                warn_stale(state, tick[:at])
            end
        end
    end
  end

  # Staleness gate for the :ibkr_live backend.
  #
  # IBKRLive caches the last greeks tick and quote indefinitely. On
  # 2026-09-23 trading_hub lost its IBKR option subscriptions at ~09:57
  # ET and every monitor kept pricing from the cached values until the
  # close: 1,144 runs entered and exited against an identical book with
  # an identical underlying (SPY 770.61, QQQ 743.02), each losing
  # exactly the spread. Underlying ticks kept arriving, so nothing
  # looked stopped.
  #
  # A computation tick older than the limit skips evaluation entirely,
  # exactly like {:error, :no_data} -- a stale price is no price. A
  # stale QUOTE with a fresh tick drops only the quote, so the fill
  # falls back to the model price, as it does when no quote has arrived.
  # A tick with no :at (a pre-gate cache) counts as stale.
  #
  # The limit must sit well above the healthy gap between ticks, or it
  # suppresses trading on a quiet contract that is perfectly live. At
  # 60s it is two orders of magnitude above the multiple-per-second rate
  # of the liquid SPY/QQQ monthlies this app trades.
  #
  # Since 2026-10-09 the price comes only from IBKR's MODEL computation
  # (IBKRLive), which arrives about once a minute (worst gaps measured
  # 55-63s), so the gate measures the FEED instead: `:seen_at`, the last
  # tick of any kind for the contract. A dead feed is still caught within
  # the limit. The model price itself may then be up to a minute old, but
  # no older than @model_age_factor x the limit: if model computations
  # stop while other ticks continue, the price would otherwise never
  # refresh.
  @default_max_tick_age_ms 60_000
  @model_age_factor 3

  @doc false
  def max_tick_age_ms do
    Application.get_env(
      :trading_options_sim,
      :ibkr_live_max_tick_age_ms,
      @default_max_tick_age_ms
    )
  end

  @doc false
  def fresh?(%{at: %DateTime{} = at} = tick, now) do
    seen = Map.get(tick, :seen_at) || at

    DateTime.diff(now, seen, :millisecond) <= max_tick_age_ms() and
      DateTime.diff(now, at, :millisecond) <= @model_age_factor * max_tick_age_ms()
  end

  def fresh?(_tick, _now), do: false

  # A quote's own age (see drop_stale_quote/2): the plain limit.
  defp within_limit?(%DateTime{} = at, now),
    do: DateTime.diff(now, at, :millisecond) <= max_tick_age_ms()

  defp within_limit?(_at, _now), do: false

  @doc false
  def quote_received_at(%{quote: %{received_at: at}}), do: at
  def quote_received_at(_tick), do: nil

  @doc false
  def drop_stale_quote(%{quote: %{received_at: at}} = tick, now) do
    if within_limit?(at, now), do: tick, else: %{tick | quote: nil}
  end

  def drop_stale_quote(%{quote: %{}} = tick, _now), do: %{tick | quote: nil}
  def drop_stale_quote(tick, _now), do: tick

  # When IBKR's model price can't be trusted, mark at the quote mid.
  #
  # IBKR can keep sending model computations with fresh timestamps that
  # were computed off a frozen underlying. On 2026-11-18 the SPY Jan-15
  # 735 put's model ticks carried und_price 734.33 from about 14:52 to
  # 17:20 UTC while SPY traded near 730. opt_price sat about 1.00 under
  # the bid, and 73 sim entries that day had an und_price more than 0.3%
  # from Polygon's last trade (-$1,523 net). Timestamps can't catch
  # that, so the und_price is compared with the live underlying.
  #
  # Matches trading_live's OptionTicks.price_source/3 (its PR #393), so
  # run_current_price and what's derived from it (run_lambda,
  # run_premium_daily_vol) agree between the apps:
  #
  #   * {:quote_mid, :stale}: the model is stale (fresh?/2 false) and
  #     there is a usable quote. Exits run on the mid; entries blocked.
  #   * {:quote_mid | :model, :underlying_gap}: und_price is more than
  #     0.3% from the live underlying. Entries blocked, with or without a
  #     quote to mark at. Takes precedence over :outside_quote (trading_live
  #     PR #405).
  #   * {:quote_mid, :outside_quote}: the model price is outside
  #     [bid, ask] and the und_price agrees with the live underlying. Only
  #     the mark moves; entries are allowed, since the sim found this on
  #     72% of quoted entries on 2026-11-18.
  #   * {:model, nil}: use opt_price.
  #
  # `tick` must already have been through drop_stale_quote/2. A usable
  # quote is bid > 0 and ask >= bid. `live_underlying` comes from
  # live_underlying/4 (Polygon and IBKR); nil skips the gap test.
  @underlying_gap_pct 0.003
  @blocked_warn_interval_ms 60_000
  @ibkr_underlying_live_ms 30_000

  # The live underlying the gap test compares und_price with, from two
  # sources: Polygon's last trade (run_poly_last, absent when Polygon is
  # stale) and the IBKR underlying's last tick, live for 30 s like a
  # Polygon trade. Matches trading_live PR #408. Polygon alone failed
  # both ways on 2026-11-23 while the SPY model sat frozen at und 723.84:
  # with no Polygon price the gap test was skipped and the frozen model
  # passed, and at 11:30 Polygon still held Friday's close (689.51) and
  # blocked entries falsely.
  #
  #   * neither source live -> nil (gap test skipped);
  #   * one live -> that one;
  #   * both -> the one further from und_price, so a gap on either
  #     source blocks entries (fail closed when they disagree).
  @doc false
  def live_underlying(tick, poly_last, ibkr_underlying, now) do
    ibkr =
      case ibkr_underlying do
        {spot, %DateTime{} = at} ->
          if DateTime.diff(now, at, :millisecond) <= @ibkr_underlying_live_ms, do: num(spot)

        _ ->
          nil
      end

    und = num(Map.get(tick, :underlying_price))

    case Enum.filter([num(poly_last), ibkr], &(is_float(&1) and &1 > 0)) do
      [] -> nil
      [one] -> one
      both when is_float(und) -> Enum.max_by(both, &abs(&1 - und))
      [poly, _ibkr] -> poly
    end
  end

  # A TradingHub.Message carries its creation time; a message without
  # one counts as received now.
  defp message_time(%{timestamp: %DateTime{} = at}), do: at
  defp message_time(_message), do: DateTime.utc_now()

  @doc false
  def price_source(tick, fresh?, live_underlying) do
    quote = Map.get(tick, :quote)
    book? = usable_book?(quote)

    cond do
      book? and not fresh? -> {:quote_mid, :stale}
      true -> off_book_source(tick, quote, book?, num(live_underlying))
    end
  end

  defp off_book_source(tick, quote, book?, live) do
    price = num(Map.get(tick, :price))
    und = num(Map.get(tick, :underlying_price))

    # The gap test runs first so an underlying gap always wins: checked
    # second, a frozen model price drifting in and out of the book
    # flipped the reason between :underlying_gap (blocks entries) and
    # :outside_quote (doesn't) every few seconds. trading_live let a live
    # SPY 715P entry through on one such flip on 2026-11-23 and fixed the
    # order in its PR #405; this matches it.
    cond do
      is_float(und) and is_float(live) and live > 0 and
          abs(und - live) / live > @underlying_gap_pct ->
        {if(book?, do: :quote_mid, else: :model), :underlying_gap}

      book? and is_float(price) and (price < num(quote.bid) or price > num(quote.ask)) ->
        {:quote_mid, :outside_quote}

      true ->
        {:model, nil}
    end
  end

  defp usable_book?(%{bid: bid, ask: ask}) do
    bid = num(bid)
    ask = num(ask)
    is_float(bid) and is_float(ask) and bid > 0 and ask >= bid
  end

  defp usable_book?(_quote), do: false

  @doc false
  def mark_price(%{quote: %{bid: bid, ask: ask}}, {:quote_mid, _reason}),
    do: Float.round((num(bid) + num(ask)) / 2, 4)

  def mark_price(tick, _source), do: Map.get(tick, :price)

  # Entries are blocked on a stale model or an underlying gap, never on
  # an off-book price alone. Logged when the block starts, at most once
  # a minute per monitor: on 2026-11-19 the block switched on and off
  # often enough to log about 41k warnings (over 1,000 on one CRWV
  # monitor), because :outside_quote was then tested before the gap.
  # The gap now wins (off_book_source/4), but the limit stays for a
  # und_price that moves back and forth across the 0.3% line.
  @doc false
  def entry_blocking?({_, reason}), do: reason in [:stale, :underlying_gap]

  defp note_price_source(state, {_, reason} = source) do
    blocked = if entry_blocking?(source), do: reason

    now = System.monotonic_time(:millisecond)
    warned_at = Map.get(state, :blocked_warned_at)

    state =
      if blocked && Map.get(state, :entry_blocked_reason) != blocked &&
           (is_nil(warned_at) or now - warned_at >= @blocked_warn_interval_ms) do
        Logger.warning(
          "ContractMonitor: #{contract_label(state)} " <>
            "model price untrusted (#{blocked}); marking at the quote mid when there is one, entries blocked " <>
            "(entries skipped so far: #{inspect(Map.get(state, :entry_skips, %{}))})"
        )

        Map.put(state, :blocked_warned_at, now)
      else
        state
      end

    Map.put(state, :entry_blocked_reason, blocked)
  end

  # Counts entries the price-source block held back, without changing
  # whether anything trades. One count per entry signal (entry_true_since
  # episode), not per tick: `reason` counts episodes that were ready to
  # enter but blocked, and :entered_after_block counts how many of those
  # entered later in the same episode once the block lifted. The rest
  # were skipped outright. Read with snapshot/1 over RPC; resets when the
  # monitor restarts. Map.get/put so a hot reload doesn't crash running
  # monitors whose struct predates these fields.
  defp note_entry_skip(state, reason, snapshot) do
    if Map.get(state, :entry_skipped_since) == state.entry_true_since do
      state
    else
      Logger.info(
        "ContractMonitor: #{contract_label(state)} entry skipped (#{reason}); " <>
          "und_price #{inspect(snapshot["run_underlying_price"])}, live #{inspect(snapshot["run_poly_last"])}"
      )

      state
      |> Map.put(:entry_skipped_since, state.entry_true_since)
      |> Map.update(:entry_skips, %{reason => 1}, &Map.update(&1, reason, 1, fn n -> n + 1 end))
    end
  end

  defp note_entry_after_block(state) do
    since = Map.get(state, :entry_skipped_since)

    if since != nil and since == state.entry_true_since do
      state
      |> Map.put(:entry_skipped_since, nil)
      |> Map.update(
        :entry_skips,
        %{entered_after_block: 1},
        &Map.update(&1, :entered_after_block, 1, fn n -> n + 1 end)
      )
    else
      state
    end
  end

  defp contract_label(state),
    do: "#{state.symbol} #{state.expiry} #{Decimal.to_string(state.strike)}#{state.right}"

  defp num(n) when is_float(n), do: n
  defp num(n) when is_integer(n), do: n * 1.0
  defp num(%Decimal{} = d), do: Decimal.to_float(d)
  defp num(_other), do: nil

  defp warn_stale(%{stale_warned?: true} = state, _at), do: state

  defp warn_stale(state, at) do
    Logger.warning(
      "ContractMonitor: #{state.symbol} #{state.expiry} #{Decimal.to_string(state.strike)}#{state.right} " <>
        "IBKR option data is stale (last tick at #{inspect(at)}); no entries until it refreshes (an open position exits on a fresh quote mid)"
    )

    %{state | stale_warned?: true}
  end

  defp price_contract_black_scholes(state, spot, dte) do
    BlackScholes.compute(%{
      spot: spot,
      strike: Decimal.to_float(state.strike),
      time_to_expiry_years: dte / 365.0,
      risk_free_rate: state.risk_free_rate,
      volatility: state.implied_volatility,
      right: state.right
    })
  end

  # Caller-supplied values that sit underneath the pricing keys: the
  # latest trading_signal values plus the underlying's Polygon features
  # (run_poly_*, see PolygonFeatures). Polygon keys are absent, not
  # zero, when stale or unknown, so a rule on them fails closed.
  @doc false
  def signal_values(state) do
    Map.merge(state.last_signal_values, PolygonFeatures.snapshot(state.symbol))
  end

  # tick.underlying_price (from IBKR's own und_price field, when
  # present) is deliberately preferred over the separately-tracked spot
  # from the underlying's own stock tick when both are available — it's
  # the value IBKR itself used to compute this exact tick's greeks, so
  # it's the more internally-consistent number for run_underlying_price.
  # Falls back to the stock tick's spot only if IBKR didn't send
  # und_price on this particular computation.
  defp build_ibkr_live_snapshot(tick, spot, signal_values, source) do
    quote_values = quote_values(Map.get(tick, :quote))
    price = mark_price(tick, source)

    signal_values
    |> Map.merge(%{
      "run_current_price" => price,
      "run_underlying_price" => tick.underlying_price || spot,
      "run_delta" => tick.delta,
      "run_gamma" => tick.gamma,
      "run_theta" => tick.theta,
      "run_vega" => tick.vega,
      "run_implied_vol" => tick.implied_vol
    })
    |> Map.merge(quote_values)
    |> Map.merge(
      derived_values(
        price,
        tick.underlying_price || spot,
        tick.delta,
        tick.theta,
        Map.get(tick, :quote)
      )
    )
    |> then(&Map.merge(&1, premium_vol_values(tick.implied_vol, &1["run_lambda"])))
    |> Map.merge(regime_values())
  end

  # run_bid/run_ask only when they are a real market. IBKR sends -1.0 for
  # a closed book; that reached the snapshot raw until 2026-09-24, so a
  # rule like `run_bid lt 5` could fire on "no market". Absent instead,
  # which fails closed, matching trading_live (D2). Fills already
  # ignored it (quote_from/1), as did the derived spread keys.
  @doc false
  def quote_values(%{} = q) do
    bid = q[:bid]
    ask = q[:ask]
    real? = &(is_number(&1) and &1 > 0)
    crossed? = real?.(bid) and real?.(ask) and ask < bid

    [
      {"run_bid", (real?.(bid) and not crossed?) && bid},
      {"run_ask", (real?.(ask) and not crossed?) && ask},
      {"run_quote_delayed", q[:delayed]}
    ]
    |> Enum.reject(fn {_k, v} -> v in [nil, false] end)
    |> Map.new()
    |> then(fn m ->
      if Map.has_key?(m, "run_bid") or Map.has_key?(m, "run_ask"), do: m, else: %{}
    end)
  end

  def quote_values(_quote), do: %{}

  # Values a rule needs but can't compute itself (RuleEngine only
  # compares): run_spread, run_spread_pct, run_theta_pct, run_lambda.
  # Computed by TradingCore.Options.Derived (moved there 2026-09-24,
  # trading_core PR #52) so trading_live computes the same numbers for a
  # promoted strategy; see its moduledoc for the definitions.
  # `theta_per_day` must already be per day -- BlackScholes' per-year
  # theta is divided by 365 at its call site below.
  @doc false
  defdelegate derived_values(price, underlying, delta, theta_per_day, quote),
    to: TradingCore.Options.Derived,
    as: :values

  # signal_values (named trading_signal values, keyed by the rule tree's
  # own signal name) are merged in first so a run_-prefixed pricing key
  # of the same name always wins — matches TradingCore.RuleEngine's own
  # documented run_ precedence convention.
  defp build_snapshot(priced, spot, signal_values, implied_vol) do
    Map.merge(signal_values, %{
      "run_current_price" => priced.price,
      "run_underlying_price" => spot,
      "run_delta" => priced.delta,
      "run_gamma" => priced.gamma,
      "run_theta" => priced.theta,
      "run_vega" => priced.vega
    })
    # BlackScholes' theta is per YEAR; derived_values/5 wants per day.
    |> Map.merge(derived_values(priced.price, spot, priced.delta, priced.theta / 365, nil))
    |> then(&Map.merge(&1, premium_vol_values(implied_vol, &1["run_lambda"])))
    |> Map.merge(regime_values())
  end

  # regime_trend_ordinal / regime_vol_ordinal from the cached session
  # label; absent until trading_signal has sent one, so a rule on them
  # fails closed rather than reading a guessed 0.
  @doc false
  def regime_values,
    do: TradingOptionsSim.RegimeCache.snapshot_values(TradingOptionsSim.RegimeCache.current())

  @doc false
  # run_premium_daily_vol: the option premium's expected one-day move, as
  # a fraction of the premium (annual IV / sqrt(252) x |run_lambda|; e.g.
  # IV 13%, lambda 20 -> 0.16). It sizes a "volatility_multiple" stop
  # (risk_levels/3) and is a snapshot key rules can filter on; absent when
  # IV or lambda is missing, which fails a rule closed. Computed by
  # TradingCore.Options.Derived (moved there 2026-09-29, trading_core
  # PR #67) so trading_live computes the same number (its PR #275), which
  # is what lets PromotionExport export volatility_multiple versions.
  defdelegate premium_vol_values(implied_vol, lambda), to: TradingCore.Options.Derived

  # Inside the expiry window (dte <= expiry_close_dte, 1 by default) a
  # flat monitor opens nothing new: the position would have to be closed
  # by EodCloser the same day. An open position keeps its normal rule
  # exits; EodCloser flattens whatever is left in that day's close window
  # with exit_reason "expiry", overriding overnight_hold.
  #
  # Until 2026-09-24 expiry_close_dte was stored but never read -- both
  # checks were `dte <= 0` -- so the sim held into expiry day and closed
  # at intrinsic. trading_live closes at 1 DTE; this keeps the two
  # comparable (its OPTIONS_PROMOTION_PLAN.md, D3).
  #
  # is_integer guard: in Erlang term order every number sorts below nil,
  # so `dte <= nil` is TRUE and a nil cutoff would block entries forever.
  defp maybe_transition_before_expiry(%{position_open?: false} = state, snapshot, dte)
       when is_integer(state.expiry_close_dte) and dte <= state.expiry_close_dte,
       do: step_stop_ladders(state, snapshot)

  defp maybe_transition_before_expiry(state, snapshot, _dte),
    do: state |> step_stop_ladders(snapshot) |> maybe_transition(snapshot)

  # Remembers when the entry rule turned true; any false tick resets it,
  # so entry_confirmed?/2 measures an unbroken run of true evaluations.
  defp track_entry_rule(state, true, now),
    do: %{state | entry_true_since: state.entry_true_since || now}

  defp track_entry_rule(state, _false, _now), do: %{state | entry_true_since: nil}

  @doc """
  `true` once the entry rule has held on every tick for
  `entry_confirm_seconds` (params), or when no confirmation is set. The
  churn filter for flickering signals: a rule that is true for one tick
  and false the next never enters. Entry-side only.

  Public for unit tests.
  """
  @spec entry_confirmed?(map(), DateTime.t()) :: boolean()
  def entry_confirmed?(%{entry_confirm_seconds: secs}, _now)
      when not is_integer(secs) or secs <= 0,
      do: true

  def entry_confirmed?(%{entry_true_since: nil}, _now), do: false

  def entry_confirmed?(%{entry_confirm_seconds: secs, entry_true_since: since}, now),
    do: DateTime.diff(now, since, :second) >= secs

  @doc """
  `true` once `reentry_cooldown_seconds` (params) have passed since this
  contract's last exit, or when no cooldown is set. Stops the
  exit-then-re-enter-within-minutes churn: on 2026-10-01, 36% of closed
  trades since 09-28 re-entered within 5 minutes of the previous exit.
  `last_exit_at` is seeded from the last closed run that held a
  position, so a restart doesn't reset the cooldown, and a run the roll
  or a restart closed without an entry doesn't start one. Entry-side
  only.

  Public for unit tests.
  """
  @spec cooled_down?(map(), DateTime.t()) :: boolean()
  def cooled_down?(state, now) do
    case Map.get(state, :last_exit_at) do
      nil ->
        true

      at ->
        case cooldown_after_exit(state) do
          :rest_of_session -> et_date(at) != et_date(now)
          secs -> DateTime.diff(now, at, :second) >= secs
        end
    end
  end

  # params["reentry_cooldown_after_loss_seconds"] replaces the plain
  # cooldown after a losing exit only (realized_pnl_net < 0); a winning
  # or flat exit keeps reentry_cooldown_seconds. :rest_of_session blocks
  # until the next New York trading date.
  defp cooldown_after_exit(state) do
    base =
      case Map.get(state, :reentry_cooldown_seconds) do
        secs when is_integer(secs) and secs > 0 -> secs
        _ -> 0
      end

    case {Map.get(state, :last_exit_loss?, false), Map.get(state, :reentry_cooldown_after_loss)} do
      {true, after_loss} when not is_nil(after_loss) -> after_loss
      _ -> base
    end
  end

  defp et_date(%DateTime{} = at),
    do: at |> DateTime.shift_zone!("America/New_York") |> DateTime.to_date()

  @doc false
  def loss_cooldown(%{params: %{"reentry_cooldown_after_loss_seconds" => value}}) do
    case value do
      "rest_of_session" -> :rest_of_session
      secs when is_integer(secs) and secs >= 0 -> secs
      _ -> nil
    end
  end

  def loss_cooldown(_version), do: nil

  @doc false
  def loss?(%Decimal{} = pnl), do: Decimal.lt?(pnl, 0)
  def loss?(_pnl), do: false

  @doc false
  def param_seconds(%{params: params}, key) when is_map(params) do
    case Map.get(params, key) do
      secs when is_integer(secs) and secs > 0 -> secs
      _ -> 0
    end
  end

  def param_seconds(_version, _key), do: 0

  @doc """
  `last_exit_at` and `last_exit_loss?` for a starting monitor, from the
  last run on this contract that held a position. Empty-handed (nil,
  false) when the version has no cooldown of either kind.
  """
  def seed_last_exit(version, symbol) when is_binary(symbol) do
    if param_seconds(version, "reentry_cooldown_seconds") > 0 or loss_cooldown(version) != nil do
      case Sim.last_exited_sim_run(version, symbol) do
        %{exit_at: %DateTime{} = at} = run ->
          %{last_exit_at: at, last_exit_loss?: loss?(run.realized_pnl_net || run.realized_pnl)}

        _ ->
          %{last_exit_at: nil, last_exit_loss?: false}
      end
    else
      %{last_exit_at: nil, last_exit_loss?: false}
    end
  end

  def seed_last_exit(_version, _symbol), do: %{last_exit_at: nil, last_exit_loss?: false}

  @doc false
  def seed_last_exit_at(version, symbol) when is_binary(symbol) do
    if param_seconds(version, "reentry_cooldown_seconds") > 0 do
      case Sim.last_exited_sim_run(version, symbol) do
        %{exit_at: %DateTime{} = at} -> at
        _ -> nil
      end
    end
  end

  def seed_last_exit_at(_version, _symbol), do: nil

  defp maybe_transition(%{resume_pending?: true} = state, _snapshot), do: state

  defp maybe_transition(%{position_open?: false} = state, snapshot) do
    now = DateTime.utc_now()
    state = track_entry_rule(state, RuleEngine.evaluate(state.entry_rule, snapshot), now)

    ready? =
      state.entry_true_since != nil and session_open?(state) and
        not closing_soon?(state) and entry_delay_elapsed?(state, now) and
        entry_confirmed?(state, now) and cooled_down?(state, now)

    case {ready?, Map.get(state, :entry_blocked_reason)} do
      {true, nil} ->
        if exit_guard_blocks?(state, snapshot),
          do: note_exit_true_skip(state),
          else: state |> note_entry_after_block() |> submit_entry(snapshot)

      {true, reason} ->
        note_entry_skip(state, reason, snapshot)

      _ ->
        state
    end
  end

  defp maybe_transition(%{position_open?: true} = state, snapshot) do
    state =
      state |> track_excursion(snapshot) |> maybe_move_stop(snapshot) |> maybe_gain_lock(snapshot)

    case risk_exit(state, snapshot) do
      {nil, state} ->
        if min_hold_elapsed?(state) and RuleEngine.evaluate(state.exit_rule, snapshot) and
             session_open?(state) do
          submit_exit(state, snapshot, "rule_exit")
        else
          state
        end

      # Same session gate as a rule exit: a real stop only executes in
      # session, and outside it a model price can move on after-hours
      # underlying ticks. (Stale IBKR data is already blocked upstream.)
      {reason, state} ->
        if session_open?(state), do: submit_exit(state, snapshot, reason), else: state
    end
  end

  # The last entry gate, after every other one (including
  # entry_confirmed?/2 and the price-source block) has passed: don't
  # enter while the version's own exit rule already reads true, or the
  # position would be closed again on the next tick that clears
  # min_hold. On 2026-11-30 trading_system made ~6,200 zero-second round
  # trips this way (its PR #520; trading_live has the same guard). No
  # backoff and no state reset: the next tick re-checks, and the entry
  # goes ahead as soon as the exit rule reads false. Exits are untouched.
  @doc false
  def exit_guard_blocks?(state, snapshot) do
    Map.get(state, :skip_entry_when_exit_true, true) and
      exit_rule_true_at_entry?(state.exit_rule, snapshot)
  end

  # Keys that describe an open position. Before an entry they're either
  # absent or describe the contract rather than a position, so an exit
  # rule on them can't be judged yet; same list as trading_system and
  # trading_live.
  @position_only_keys ~w(run_current_price run_stop_loss_price run_take_profit_price)

  @doc """
  Whether a non-empty `exit_rule` evaluates true on `snapshot` with the
  position-only keys (#{Enum.join(@position_only_keys, ", ")}) dropped.
  A nil or empty exit rule is never true.
  """
  @spec exit_rule_true_at_entry?(map() | nil, map()) :: boolean()
  def exit_rule_true_at_entry?(exit_rule, snapshot)
      when is_map(exit_rule) and map_size(exit_rule) > 0 and is_map(snapshot) do
    RuleEngine.evaluate(exit_rule, Map.drop(snapshot, @position_only_keys)) == true
  end

  def exit_rule_true_at_entry?(_exit_rule, _snapshot), do: false

  @doc """
  `params["skip_entry_when_exit_true"]`: on unless set to `false`.
  """
  @spec skip_entry_when_exit_true?(map()) :: boolean()
  def skip_entry_when_exit_true?(%{params: %{"skip_entry_when_exit_true" => off}})
      when off in [false, "false"],
      do: false

  def skip_entry_when_exit_true?(_version), do: true

  # Counts every skipped tick in :entries_skipped_exit_true and logs once
  # per entry episode. Map.get/put so a hot reload doesn't crash running
  # monitors whose struct predates these fields.
  @doc false
  def note_exit_true_skip(state) do
    state =
      Map.update(state, :entries_skipped_exit_true, 1, &(&1 + 1))

    if Map.get(state, :exit_true_logged_since) == state.entry_true_since do
      state
    else
      Logger.info(
        "ContractMonitor: #{contract_label(state)} entry skipped (exit rule already true); " <>
          "skipped ticks so far: #{state.entries_skipped_exit_true}"
      )

      Map.put(state, :exit_true_logged_since, state.entry_true_since)
    end
  end

  # Stop-loss / take-profit, checked on every priced tick BEFORE the rule
  # exit, and deliberately NOT subject to min_hold_seconds: min_hold only
  # stops a rule exit firing on noise; a stop is risk control and must
  # act as soon as the price crosses. Levels and hit checks come from
  # TradingCore.RiskControls, the same code trading_system and
  # trading_live use. Checked against the option's price
  # (run_current_price), since the levels are percentages of the premium
  # paid -- or, when a tick carries a quote but no price, the quote mid,
  # the same fallback fills use, so the levels are never left unchecked.
  #
  # Returns {reason | nil, state}: the "mid_confirmed" trigger keeps when
  # a stop was first breached in exit_state.
  #
  # Two stop triggers, per params["stop_trigger"]:
  #   * "current" (the default; every version before 2026-11-27): the stop
  #     fires on the first tick premium/1 is through it.
  #   * "mid_confirmed": judged on the quote MID (premium/1 without a
  #     quote); deferred while the spread is wider than 15% of the mid
  #     (logged once per run as stop_deferred_wide_spread); and it fires
  #     only on a second breaching tick at least 2 s after the first. A
  #     tick back inside the stop resets it. For long options, where the
  #     risk is a stop fired on a wide or flickering quote.
  # Either trigger also checks an underlying stop
  # (risk_controls "underlying_atr", state[:underlying_stop]).
  defp risk_exit(state, snapshot) do
    {stop?, state} = stop_hit(state, snapshot)
    price = premium(snapshot)

    cond do
      stop? ->
        {"stop_loss", state}

      price != nil and
          TradingCore.RiskControls.hit_take_profit?(
            state.take_profit_price,
            price,
            state.direction
          ) ->
        {"take_profit", state}

      true ->
        {nil, state}
    end
  end

  @stop_confirm_ms 2_000
  @stop_max_spread_share Decimal.new("0.15")

  defp stop_hit(state, snapshot) do
    cond do
      is_nil(state.stop_loss_price) and is_nil(Map.get(state, :underlying_stop)) ->
        {false, state}

      not stop_armed?(state) ->
        {false, state}

      stop_trigger(state) == "mid_confirmed" ->
        confirmed_stop(state, snapshot)

      true ->
        {premium_stop_breached?(state, premium(snapshot)) or
           underlying_stop_breached?(state, snapshot), state}
    end
  end

  @doc false
  def confirmed_stop(state, snapshot, now \\ DateTime.utc_now()) do
    mid = quote_mid(snapshot) || premium(snapshot)

    breached? =
      premium_stop_breached?(state, mid) or underlying_stop_breached?(state, snapshot)

    breach_at = Map.get(state.exit_state, :stop_breach_at)

    cond do
      not breached? ->
        {false, %{state | exit_state: Map.delete(state.exit_state, :stop_breach_at)}}

      wide_spread?(snapshot, mid) ->
        {false, note_stop_deferred(state, snapshot, mid)}

      is_nil(breach_at) ->
        {false, %{state | exit_state: Map.put(state.exit_state, :stop_breach_at, now)}}

      DateTime.diff(now, breach_at, :millisecond) >= @stop_confirm_ms ->
        {true, state}

      true ->
        {false, state}
    end
  end

  @doc false
  def stop_trigger(%{strategy_version: %{params: %{"stop_trigger" => "mid_confirmed"}}}),
    do: "mid_confirmed"

  def stop_trigger(_state), do: "current"

  defp premium_stop_breached?(%{stop_loss_price: nil}, _price), do: false
  defp premium_stop_breached?(_state, nil), do: false

  defp premium_stop_breached?(state, price),
    do: TradingCore.RiskControls.hit_stop_loss?(state.stop_loss_price, price, state.direction)

  # risk_controls "underlying_atr": the stop is a level on the UNDERLYING,
  # set at entry; breached once the underlying is at or past it against
  # the position.
  defp underlying_stop_breached?(state, snapshot) do
    case {Map.get(state, :underlying_stop), number_or_nil(snapshot["run_underlying_price"])} do
      {level, und} when is_number(level) and is_number(und) ->
        (und - level) * underlying_sign(state.right, state.direction) <= 0

      _ ->
        false
    end
  end

  # +1 when the position gains as the underlying rises (long call, short
  # put), -1 when it gains as it falls (long put, short call).
  @doc false
  def underlying_sign(right, direction) do
    r = if right == "P", do: -1, else: 1
    d = if direction == "short", do: -1, else: 1
    r * d
  end

  defp wide_spread?(snapshot, mid) do
    case {quote_from(snapshot), mid} do
      {{bid, ask}, %Decimal{} = mid} ->
        Decimal.gt?(mid, 0) and
          Decimal.gt?(Decimal.div(Decimal.sub(ask, bid), mid), @stop_max_spread_share)

      _ ->
        false
    end
  end

  defp note_stop_deferred(state, snapshot, mid) do
    exit_state = Map.update(state.exit_state, :stop_deferrals, 1, &(&1 + 1))

    unless Map.get(state.exit_state, :stop_deferred_logged) do
      {bid, ask} = quote_from(snapshot)

      Logger.info(
        "ContractMonitor: #{state.symbol} #{state.expiry} #{Decimal.to_string(state.strike)}#{state.right} " <>
          "stop_deferred_wide_spread: #{Decimal.to_string(bid)}/#{Decimal.to_string(ask)} " <>
          "is over 15% of the mid #{Decimal.to_string(Decimal.round(mid, 4))}"
      )
    end

    %{state | exit_state: Map.put(exit_state, :stop_deferred_logged, true)}
  end

  # The option's price, on which every stop and target here is set:
  # run_current_price, unless a real quote says it can't be traded.
  #
  # A price outside the live bid/ask is stale, not a market move. At the
  # open IBKR's option price can still be the prior session's while the
  # book has already repriced for an overnight gap. On 2026-10-22 (SPY
  # -0.9% gap) a QQQ 715P showed 18.57 against a 23.64/23.88 book; the
  # entry filled on the quote at 23.82 (stop 20.25), the stale price was
  # already under the stop, and the run stopped out half a second later,
  # 21 times that morning on one entry_delay 0 version. Using the quote
  # mid then keeps stops and trailing highs on prices that could trade.
  defp premium(snapshot) do
    price = decimal_price(snapshot["run_current_price"])

    case quote_from(snapshot) do
      {bid, ask} when price != nil ->
        if Decimal.lt?(price, bid) or Decimal.gt?(price, ask),
          do: quote_mid(snapshot),
          else: price

      _ ->
        price || quote_mid(snapshot)
    end
  end

  # Ratchet / trailing stops from params["exit_strategy"], via
  # TradingCore.ExitStrategy.check/5 -- the same math and config shapes
  # trading_system and trading_live use, so a promoted version exits the
  # same way in both apps. Applied to the premium, the basis of the
  # risk_controls levels:
  #
  #   * "ratchet" (trigger_pct, lock_pct): once the premium is up
  #     trigger_pct, the stop moves to lock in lock_pct and the take
  #     profit is removed, letting the winner run.
  #   * "trailing" (trail_pct): the stop follows the best premium seen,
  #     trail_pct behind it.
  #
  # Runs before risk_exit/2 on each priced tick, so the moved stop is the
  # one checked. Like the stop itself it ignores min_hold_seconds, but it
  # only moves in session: after hours the model price drifts on
  # underlying ticks and would ratchet on prices nobody could trade.
  defp maybe_move_stop(%{entry_price: nil} = state, _snapshot), do: state

  defp maybe_move_stop(state, snapshot) do
    with %{} = config <- exit_strategy_config(state),
         true <- session_open?(state),
         %Decimal{} = price <- premium(snapshot) do
      case TradingCore.ExitStrategy.check(
             state.entry_price,
             price,
             state.direction,
             config,
             state.exit_state
           ) do
        {:ratchet, stop, updates} -> apply_moved_stop(state, stop, updates, :clear_take_profit)
        {:trail, stop, updates} -> apply_moved_stop(state, stop, updates, :keep_take_profit)
        :no_ratchet -> state
      end
    else
      _ -> state
    end
  end

  # Best and worst premium seen while the position is open (MFE / MAE),
  # on in-session ticks, kept in exit_state (reset at entry and exit)
  # rather than new struct fields, so a code reload doesn't meet running
  # monitors whose state lacks them. Written to the run's context at exit
  # (excursion_context/3).
  #
  # Excursion v2 (2026-11-26): measured on the quote MID (premium/1 when
  # there is no quote), and both extremes start AT the entry price
  # (seed_excursion/3), so MFE and MAE are never negative. v1 started them
  # at the first tick after entry and tracked premium/1: a premium that
  # never traded below entry gave a negative MAE, and one that never
  # traded above it a negative MFE (4,424 of 32,426 runs closed since
  # 2026-11-01). The underlying price at each extreme is kept too.
  defp track_excursion(%{entry_price: nil} = state, _snapshot), do: state

  defp track_excursion(state, snapshot) do
    with true <- session_open?(state),
         %Decimal{} = price <- excursion_price(snapshot) do
      und = snapshot["run_underlying_price"]
      exit_state = seed_excursion(state.exit_state, state.entry_price, und)

      exit_state =
        exit_state
        |> extreme(:best_premium, :underlying_at_mfe, price, und, state.direction)
        |> extreme(:worst_premium, :underlying_at_mae, price, und, opposite(state.direction))

      %{state | exit_state: exit_state}
    else
      _ -> state
    end
  end

  # The mid when there is a two-sided quote, else premium/1.
  defp excursion_price(snapshot), do: quote_mid(snapshot) || premium(snapshot)

  # Both extremes start at the entry price; the underlying at entry is
  # the first one seen (the entry tick, or the first after a restart).
  @doc false
  def seed_excursion(exit_state, %Decimal{} = entry, und) do
    exit_state
    |> Map.put_new(:best_premium, entry)
    |> Map.put_new(:worst_premium, entry)
    |> Map.put_new(:underlying_at_entry, und)
    |> Map.put_new(:underlying_at_mfe, und)
    |> Map.put_new(:underlying_at_mae, und)
  end

  def seed_excursion(exit_state, _entry, _und), do: exit_state

  # Replaces the extreme (and the underlying at it) only on a strictly
  # better price, so a tie keeps the first time it was reached.
  defp extreme(exit_state, key, und_key, price, und, direction) do
    if beyond?(price, Map.fetch!(exit_state, key), direction),
      do: exit_state |> Map.put(key, price) |> Map.put(und_key, und),
      else: exit_state
  end

  defp beyond?(price, current, "short"), do: Decimal.lt?(price, current)
  defp beyond?(price, current, _long), do: Decimal.gt?(price, current)

  defp opposite("short"), do: "long"
  defp opposite(_long), do: "short"

  # params["gain_lock"] (trigger_r, lock_r): once the premium has moved
  # trigger_r x R in the position's favour, the stop moves to lock in
  # lock_r x R (0 = breakeven) and the take profit stays. R is the
  # initial stop distance as a share of entry, risk_controls'
  # stop_loss_percent, so it is the same R trading_live computes from the
  # same params. Unlike exit_strategy "ratchet" it keeps the target, and
  # it can run alongside an exit_strategy: apply_moved_stop/4 only ever
  # tightens. In session only, like the ratchet.
  defp maybe_gain_lock(%{entry_price: nil} = state, _snapshot), do: state
  defp maybe_gain_lock(%{exit_state: %{gain_locked: true}} = state, _snapshot), do: state

  defp maybe_gain_lock(state, snapshot) do
    with %{"trigger_r" => trigger_r, "lock_r" => lock_r} <- gain_lock_config(state),
         stop_pct when is_number(stop_pct) <- stop_loss_percent(state),
         true <- session_open?(state),
         %Decimal{} = price <- premium(snapshot),
         {:lock, stop} <-
           gain_lock_stop(state.entry_price, price, state.direction, trigger_r, lock_r, stop_pct) do
      apply_moved_stop(state, stop, %{gain_locked: true}, :keep_take_profit)
    else
      _ -> state
    end
  end

  @doc """
  `{:lock, stop}` once `price` has moved `trigger_r` R in the position's
  favour from `entry`, else `:no_lock`. R = `stop_pct`% of `entry`; the
  stop locks `lock_r` R of gain. Public for unit tests.
  """
  @spec gain_lock_stop(Decimal.t(), Decimal.t(), String.t(), number(), number(), number()) ::
          {:lock, Decimal.t()} | :no_lock
  def gain_lock_stop(entry, price, direction, trigger_r, lock_r, stop_pct) do
    r = Decimal.mult(entry, Decimal.div(dec(stop_pct), 100))
    sign = if direction == "short", do: -1, else: 1
    trigger = Decimal.add(entry, Decimal.mult(r, dec(trigger_r * sign)))
    stop = Decimal.add(entry, Decimal.mult(r, dec(lock_r * sign)))

    reached? =
      if sign == 1,
        do: Decimal.compare(price, trigger) != :lt,
        else: Decimal.compare(price, trigger) != :gt

    if reached?, do: {:lock, stop}, else: :no_lock
  end

  defp dec(n) when is_integer(n), do: Decimal.new(n)
  defp dec(n) when is_float(n), do: Decimal.from_float(n)

  defp gain_lock_config(%{strategy_version: %{params: %{"gain_lock" => %{} = config}}}),
    do: config

  defp gain_lock_config(_state), do: nil

  defp stop_loss_percent(%{
         strategy_version: %{params: %{"risk_controls" => %{"stop_loss_percent" => pct}}}
       }),
       do: pct

  defp stop_loss_percent(_state), do: nil

  defp exit_strategy_config(%{strategy_version: %{params: %{"exit_strategy" => %{} = config}}}),
    do: config

  defp exit_strategy_config(_state), do: nil

  # The stop only ever tightens: a trail wider than the initial
  # risk_controls stop, or a recomputation after a restart (exit_state
  # starts empty, so the high-water mark restarts at entry), never loosens
  # it. Rounded to the cent, the option's price increment, so a trend
  # doesn't write a new stop on every sub-cent tick. Persisted on the
  # SimRun whenever it changes, so a restart resumes the moved stop.
  defp apply_moved_stop(state, stop, updates, take_profit) do
    stop = Decimal.round(stop, 2)

    take_profit_price =
      if take_profit == :clear_take_profit, do: nil, else: state.take_profit_price

    tighter? = tighter_stop?(stop, state.stop_loss_price, state.direction)
    stop_loss_price = if tighter?, do: stop, else: state.stop_loss_price
    exit_state = Map.merge(state.exit_state, updates)
    # Marks a moved stop as live even inside stop_arm_seconds (stop_armed?/1).
    exit_state = if tighter?, do: Map.put(exit_state, :stop_moved, true), else: exit_state
    state = %{state | exit_state: exit_state}

    if tighter? or take_profit_price != state.take_profit_price do
      Sim.update_sim_run_risk_levels(state.sim_run_id, stop_loss_price, take_profit_price)

      Logger.info(
        "ContractMonitor: #{state.symbol} #{state.expiry} #{Decimal.to_string(state.strike)}#{state.right} " <>
          "stop moved to #{Decimal.to_string(stop_loss_price)}" <>
          if(is_nil(take_profit_price), do: ", take profit removed", else: "")
      )

      %{state | stop_loss_price: stop_loss_price, take_profit_price: take_profit_price}
    else
      state
    end
  end

  defp tighter_stop?(_stop, nil, _direction), do: true
  defp tighter_stop?(stop, current, "short"), do: Decimal.lt?(stop, current)
  defp tighter_stop?(stop, current, _long), do: Decimal.gt?(stop, current)

  # Levels for a new position -- ONLY when the version sets
  # params["risk_controls"]. TradingCore.RiskControls.levels/3 falls back
  # to a 5%/10% default for a missing config, which here would silently
  # put stops on every existing strategy; a version without the key keeps
  # its purely rule-driven exits.
  #
  # Only "percent_of_entry", "volatility_multiple" and "atr" reach here:
  # StrategyVersion's changeset rejects any other method, since
  # RiskControls would silently fall back to its default for one it
  # can't resolve.
  #
  # "volatility_multiple" (sl_vol_mult / tp_vol_mult) sizes the levels
  # from the premium's own daily vol, run_premium_daily_vol at the entry
  # tick (see premium_vol_values/2). When that is missing, RiskControls
  # falls back to the config's own percents, which StrategyVersion
  # requires alongside the multiples so a fallback is never the
  # library's default. The method used, the vol, and any fallback reason
  # go into the run's context so an A/B review can see which runs were
  # really vol-sized.
  #
  # Opt-in `"round_numbers" => true` pulls the take-profit in front of a
  # round premium ($0.05 grid) via TradingCore.RoundNumbers, where resting
  # targets cluster and prices tend to turn (Osler, NY Fed SR125/SR150):
  # a target 0-2 cents above a nickel moves to 1 cent below it. The
  # buffer must be passed explicitly -- without :buffer or :daily_vol,
  # RoundNumbers only snaps to the tick. $0.02 rather than the full grid,
  # which would pull nearly every target down and act as a flat haircut.
  # Same flag name and buffer as trading_live. The stop is left alone.
  @round_number_buffer Decimal.new("0.02")

  # risk_controls "no_take_profit": true drops the target for any method,
  # leaving the stop (and the rule exit) to close the trade. Explicit, as
  # TradingCore.RiskControls puts its own default target on a config
  # without one.
  @doc false
  def risk_levels(state, price, snapshot) do
    case state do
      %{strategy_version: %{params: %{"risk_controls" => %{"no_take_profit" => true} = rc}}} ->
        # TradingCore needs a target percent to compute the stop (it
        # raises without one); give it one and discard the target.
        rc = Map.put_new(rc, "take_profit_percent", rc["stop_loss_percent"] || 100)
        state = put_in(state.strategy_version.params["risk_controls"], rc)
        {stop, _take_profit, context} = base_risk_levels(state, price, snapshot)
        {stop, nil, Map.put(context, "no_take_profit", true)}

      _ ->
        base_risk_levels(state, price, snapshot)
    end
  end

  # "underlying_atr" (underlying_atr_mult k): no premium stop; the stop is
  # the underlying k x the 20-minute ATR against the position from its
  # price at entry, the 20-minute ATR being the daily ATR(14) x
  # sqrt(20/390) (StopLadder.atr20m/1, the same as the stop ladder's
  # underlying rungs). The level goes into the run's context
  # ("underlying_stop_level") so a restart resumes it. The target is the
  # take_profit_percent of the premium. Without a daily ATR at entry the
  # stop falls back to stop_loss_percent of the premium
  # (risk_fallback_reason "no_atr").
  defp base_risk_levels(
         %{
           strategy_version: %{
             params: %{"risk_controls" => %{"method" => "underlying_atr"} = config}
           }
         } =
           state,
         price,
         snapshot
       ) do
    percent = %{
      "method" => "percent_of_entry",
      "stop_loss_percent" => config["stop_loss_percent"],
      "take_profit_percent" => config["take_profit_percent"] || config["stop_loss_percent"]
    }

    levels = TradingCore.RiskControls.resolve_levels(price, percent, state.direction, [])
    und = number_or_nil(snapshot["run_underlying_price"])
    atr20m = ladder_atr20m(state)
    mult = config["underlying_atr_mult"]

    if is_number(und) and is_number(atr20m) do
      level = und - underlying_sign(state.right, state.direction) * mult * atr20m

      {nil, levels.take_profit,
       %{
         "risk_method" => "underlying_atr",
         "underlying_atr_mult" => mult,
         "atr20m" => atr20m,
         "underlying_at_entry" => und,
         "underlying_stop_level" => level,
         "risk_fallback_reason" => nil
       }}
    else
      {levels.stop_loss, levels.take_profit,
       %{"risk_method" => "percent_of_entry", "risk_fallback_reason" => "no_atr"}}
    end
  end

  defp base_risk_levels(
         %{strategy_version: %{params: %{"risk_controls" => %{"method" => "atr"} = config}}} =
           state,
         price,
         snapshot
       ) do
    {daily_vol, atr} = atr_premium_vol(state, price, snapshot)

    resolved =
      TradingCore.RiskControls.resolve_levels(
        price,
        atr_as_vol_config(config),
        state.direction,
        daily_vol: daily_vol
      )

    resolved =
      if resolved.fallback_reason == :no_daily_vol,
        do: %{resolved | fallback_reason: :no_atr},
        else: resolved

    take_profit =
      if config["round_numbers"] == true and resolved.take_profit,
        do: round_number_take_profit(resolved.take_profit, price, state.direction),
        else: resolved.take_profit

    context = %{
      "risk_method" =>
        if(resolved.method == "volatility_multiple", do: "atr", else: resolved.method),
      "atr" => atr && Decimal.to_float(atr),
      "atr_premium_daily_vol" => daily_vol && Decimal.to_float(daily_vol),
      "risk_fallback_reason" => resolved.fallback_reason && to_string(resolved.fallback_reason)
    }

    {resolved.stop_loss, take_profit, context}
  end

  defp base_risk_levels(
         %{strategy_version: %{params: %{"risk_controls" => %{} = config}}} = state,
         price,
         snapshot
       ) do
    resolved =
      TradingCore.RiskControls.resolve_levels(price, config, state.direction,
        daily_vol: snapshot["run_premium_daily_vol"]
      )

    take_profit =
      if config["round_numbers"] == true and resolved.take_profit,
        do: round_number_take_profit(resolved.take_profit, price, state.direction),
        else: resolved.take_profit

    {resolved.stop_loss, take_profit, risk_context(config, resolved)}
  end

  defp base_risk_levels(_state, _price, _snapshot), do: {nil, nil, %{}}

  # "atr" (sl_atr_mult / tp_atr_mult): the stop sits k daily ATRs of the
  # UNDERLYING away, carried into premium by the entry delta -- a k-ATR
  # move in the stock moves the option about k * ATR * |delta|. As a
  # fraction of the premium that is ATR * |delta| / premium, which is
  # exactly the daily_vol volatility_multiple already sizes from, so the
  # levels reuse TradingCore.RiskControls unchanged (trading_system's
  # "atr" reuses the same math without the delta, since a share moves
  # one-for-one). The ATR is the underlying's daily ATR(14) from
  # trading_signal (TradingOptionsSim.DailyAtr). No ATR, no delta (a
  # combo has no single one), or a zero price falls back to the config's
  # own percents with fallback_reason "no_atr".
  defp atr_premium_vol(state, price, snapshot) do
    with {:ok, atr} <- TradingOptionsSim.DailyAtr.atr(state.symbol),
         delta when is_number(delta) and delta != 0 <- snapshot["run_delta"],
         true <- Decimal.compare(price, 0) == :gt do
      vol = atr |> Decimal.mult(Decimal.from_float(abs(delta) / 1)) |> Decimal.div(price)
      {vol, atr}
    else
      _ -> {nil, nil}
    end
  end

  defp atr_as_vol_config(config) do
    config
    |> Map.put("method", "volatility_multiple")
    |> Map.put("sl_vol_mult", config["sl_atr_mult"])
    |> Map.put("tp_vol_mult", config["tp_atr_mult"])
  end

  defp risk_context(%{"method" => "volatility_multiple"}, resolved) do
    %{
      "risk_method" => resolved.method,
      "premium_daily_vol" => resolved.daily_vol && Decimal.to_float(resolved.daily_vol),
      "risk_fallback_reason" => resolved.fallback_reason && to_string(resolved.fallback_reason)
    }
  end

  defp risk_context(_config, _resolved), do: %{}

  @doc false
  # The round_numbers take-profit adjustment; see the comment above
  # risk_levels/2. Public so the buffer is tested on exact premiums.
  def round_number_take_profit(take_profit, entry_price, direction) do
    TradingCore.RoundNumbers.adjust(take_profit, :take_profit, direction,
      instrument: :option,
      price: entry_price,
      entry: entry_price,
      tick_size: Decimal.new("0.01"),
      buffer: @round_number_buffer
    )
  end

  defp decimal_price(price) when is_float(price), do: Decimal.from_float(price)
  defp decimal_price(price) when is_integer(price), do: Decimal.new(price)
  defp decimal_price(%Decimal{} = price), do: price
  defp decimal_price(_price), do: nil

  defp quote_mid(snapshot) do
    case quote_from(snapshot) do
      {bid, ask} -> bid |> Decimal.add(ask) |> Decimal.div(2)
      nil -> nil
    end
  end

  # No new entries inside EodCloser's flatten window. Until 2026-09-24 a
  # monitor flattened there re-entered on its next tick and was flattened
  # again a minute later, over and over until the close -- a round trip
  # of spread and fees each time, on every strategy, every day. Asked of
  # EodCloser itself so the two use one definition of the window.
  # overnight_hold versions are exempt: EodCloser doesn't flatten them,
  # so a late entry held overnight is intended. Exits are unaffected.
  #
  # Also true once today's session has ended. in_close_window?/2 measures
  # to the NEXT close, which jumps to tomorrow's the instant today's
  # passes -- so on its own it reads "not closing soon" right after the
  # close. On 2026-09-30 five QQQ monitors entered at 20:00:00.038 UTC,
  # the closing tick, 11 minutes after their EOD flatten, and held
  # overnight. Checking today's session directly closes that gap.
  @doc false
  def closing_soon?(%{strategy_version: %{overnight_hold: true}}), do: false

  def closing_soon?(%{exchange: exchange}) do
    now = DateTime.utc_now()

    TradingOptionsSim.EodCloser.in_close_window?(exchange, now) or
      closed_for_today?(exchange, now)
  end

  defp closed_for_today?(nil, _now), do: false

  defp closed_for_today?(exchange, now) do
    case TradingOptionsSim.ExchangeSessionCache.fetch(exchange) do
      nil -> false
      session -> TradingCore.MarketHours.closed_for_today?(session, now)
    end
  end

  @doc """
  `true` once `entry_delay_minutes` have passed since today's open on
  this monitor's exchange, or when there is no delay. Gates new entries
  only: exits, stops and forced closes are never delayed, since a
  position already open is exactly what should not sit exposed through
  the volatile first minutes. Ported from
  `TradingLive.StrategyStockMonitor.entry_delay_elapsed?/1`.

  A nil exchange has no session to measure from and is not delayed
  (same fail-open rule as `session_open?/1`); a mapped-but-missing
  session blocks (fail closed, as trading_live does).

  Public for unit tests.
  """
  @spec entry_delay_elapsed?(map(), DateTime.t()) :: boolean()
  def entry_delay_elapsed?(%{entry_delay_minutes: minutes}, _now)
      when not is_integer(minutes) or minutes <= 0,
      do: true

  def entry_delay_elapsed?(%{exchange: nil}, _now), do: true

  def entry_delay_elapsed?(%{exchange: exchange, entry_delay_minutes: minutes}, now) do
    with %TradingCore.MarketHours.Session{} = session <-
           TradingOptionsSim.ExchangeSessionCache.fetch(exchange),
         %DateTime{} = open <- TradingCore.MarketHours.today_open(session, now) do
      DateTime.compare(now, DateTime.add(open, minutes * 60, :second)) != :lt
    else
      _ -> false
    end
  end

  @doc """
  `true` when the rule-based exit is allowed to fire.

  Suppresses ONLY the `rules["exit"]` path for `min_hold_seconds` after
  the entry FILL. Every forced close continues to fire during the
  window: `force_close_expiry/3` (DTE-based) and `do_force_close/2`
  (`EodCloser`, and the operator's `force_close/2`) call `submit_exit/3`
  directly and never reach `maybe_transition/2`, which is the only
  place this gate is consulted.

  That separation is STRUCTURAL, not an exemption list. A list of
  "unless expiry, unless EOD, unless ..." rots the first time someone
  adds a new close path; ordering does not. The forced closes already
  bypass `session_open?/1` for the same reason, so this gate inherits a
  separation the module had already established rather than inventing
  one. Ported from `TradingLive.StrategyStockMonitor.min_hold_elapsed?/1`
  (branch `claude/min-hold-seconds-exit-guard`) -- same config key,
  same `nil`/`0` semantics, same fail-open rule -- so a version
  promoted between the apps behaves identically.

  ## Expiry is the close this must never delay

  In the equities apps the worst case for a wrongly-suppressed exit is
  one delayed exit against a stop that still fires. Here a stop exists
  only when the version sets `params["risk_controls"]` (see
  `risk_levels/2`; written at entry in `record_entry/5`). A version
  without one has no backstop, so the cost of a wrongly suppressed exit
  is bounded only by the premium.

  Worse, `force_close_expiry/3` exists specifically to flatten before
  assignment mechanics this simulator does not model. A gate in front
  of it could carry a position into expiry -- not a delayed exit, but
  an outcome the sim cannot price at all. Hence the sabotage test in
  `contract_monitor_test.exs`: move this gate above the forced closes
  and that test must go red.

  ## Fail open on every ambiguous branch

  No position, no known entry time, or an unexpected shape all return
  `true` (allow the exit). A gate that cannot prove its precondition
  must not silently suppress an exit for a position it knows nothing
  about. The equities apps justify this by noting the harms are not
  comparable; that argument is weaker here for the reason above, so it
  is re-derived rather than inherited: a wrongly allowed exit costs one
  early exit, while a wrongly suppressed one leaves a decaying position
  with nothing underneath to catch it. Failing open is still correct,
  but because it is the safer default for an unprovable precondition,
  not because a stop will clean up afterwards.

  ## Why the gate exists

  `trading_system` measured 60,057 closed runs held under one minute at
  -$30.10/trade NET, with cost drag only ~10% of the gross loss -- those
  trades lose BEFORE costs, so the signals have no edge at that horizon.
  87% of closes were rule exits firing seconds after entry, because
  entry and exit conditions are near-mirror images and noise
  round-trips the position. Observed independently in this app before
  either figure was shared: `SPY VWAP Reversion Call` (entry z < -1.5,
  exit z > -0.5) round-tripped 5 times in ~2 minutes on cent-level
  moves, with commission exceeding P&L on every close.

  This roster is where the gate binds hardest: 30 of 31 versions here
  have an exit rule, against ~27% in `trading_system`.
  """
  @spec min_hold_elapsed?(t() | map()) :: boolean()
  def min_hold_elapsed?(%{min_hold_seconds: nil}), do: true
  def min_hold_elapsed?(%{min_hold_seconds: 0}), do: true

  # Flat, or open with no recorded entry fill time -- fail OPEN.
  def min_hold_elapsed?(%{position_open?: false}), do: true
  def min_hold_elapsed?(%{entered_at: nil}), do: true

  def min_hold_elapsed?(%{min_hold_seconds: seconds, entered_at: %DateTime{} = entered_at})
      when is_integer(seconds) and seconds > 0 do
    hold_ends_at = DateTime.add(entered_at, seconds, :second)
    DateTime.compare(DateTime.utc_now(), hold_ends_at) != :lt
  end

  def min_hold_elapsed?(_state), do: true

  @doc """
  Whether the stop-loss is live yet. Opt-in `params["stop_arm_seconds"]`
  keeps the stop from firing for that long after entry, so a fill's own
  spread or a first noisy tick can't stop it out at once. Off by default:
  a stop is risk control, and an unarmed stop also ignores a real
  collapse. Only the initial stop is held: once a ratchet or trailing
  stop has moved it, it's live at once. The take-profit is never
  delayed. Read from the version at
  check time rather than kept in the struct, so a code reload doesn't
  meet running monitors whose state lacks a new key.
  """
  def stop_armed?(%{exit_state: %{stop_moved: true}}), do: true

  def stop_armed?(%{strategy_version: version, entered_at: %DateTime{} = entered_at}) do
    case param_seconds(version, "stop_arm_seconds") do
      0 -> true
      secs -> DateTime.diff(DateTime.utc_now(), entered_at, :second) >= secs
    end
  end

  def stop_armed?(_state), do: true

  # params["min_hold_seconds"] on the strategy version. Anything that is
  # not a positive integer -- absent, nil, 0, a string, a float -- means
  # no gate, so a malformed value can never silently suppress an exit.
  @doc false
  def min_hold_seconds(%{params: params}) when is_map(params) do
    case Map.get(params, "min_hold_seconds") do
      seconds when is_integer(seconds) and seconds > 0 -> seconds
      _absent_or_invalid -> nil
    end
  end

  def min_hold_seconds(_version), do: nil

  # "Observation always runs, the resulting action is what's gated" —
  # same split TradingLive.StrategyStockMonitor's transmission_allowed?/1
  # applies to order transmission, mapped onto this app's own real action
  # (a SimFill, not an order). Rule evaluation above and last_snapshot
  # both already ran unconditionally by the time this is checked; a rule
  # match outside session hours is simply not acted on this tick — it's
  # re-evaluated fresh on the next one, same as any other unmet
  # condition. See OPTIONS_SIM_ARCHITECTURE_PLAN.md §5c.
  #
  # `:exchange` is an optional TargetPoolMember field that predates this
  # gate — every member that existed before exchange-hours support (and
  # any created since through the REST/MCP surface, which still doesn't
  # require it) has `exchange: nil`. Treating that as fail-closed would
  # silently stop every such member from ever filling again, with no
  # error and no way to tell "no signal yet" apart from "gate broken."
  # nil therefore fails OPEN — exchange-hours gating is opt-in, additive
  # behavior for a member that specifies a real exchange, never a
  # silent trap for one that doesn't.
  #
  # An exchange that IS set but doesn't resolve to any seeded
  # ExchangeSession (a real config mistake — e.g. a typo'd exchange
  # code, or one this app genuinely doesn't have hours data for yet)
  # still fails closed: unlike the nil case, this is a member that
  # explicitly opted into hours gating, so silently ignoring the
  # mismatch and filling anyway would hide a real configuration bug
  # rather than surface it.
  # trading_hours_policy is checked first, same precedence
  # trading_live's own transmission_allowed?/1 uses (confirmed by
  # reading that function directly) — "unrestricted" bypasses exchange-
  # hours checking entirely regardless of :exchange, and "extended_only"
  # fails closed regardless of :exchange, before the nil-exchange
  # fail-open/unresolvable-exchange fail-closed rules below ever apply.
  # "regular_and_extended" falls through to the same check as
  # "regular_hours_only" — see trading_hours_policies/0's own doc for
  # why (no real extended-hours session data exists in this app either,
  # matching trading_live's own honestly-a-no-op state for that value).
  #
  # state.strategy_version is loaded once at init/1 and never refreshed
  # — a policy change made via the UI while this monitor is already
  # running only takes effect on its next reactivation, same documented
  # behavior trading_live's own dropdown has (that app's own comment:
  # takes effect on next reactivation, not live-applied mid-session —
  # unlike overnight_hold, which trading_live DOES apply live via
  # PubSub; this app's own overnight_hold is read fresh per EodCloser
  # tick instead, so it doesn't need that same live-apply mechanism).
  @doc false
  def session_open?(%{strategy_version: %{trading_hours_policy: "unrestricted"}}), do: true
  def session_open?(%{strategy_version: %{trading_hours_policy: "extended_only"}}), do: false

  def session_open?(%{exchange: nil}), do: true

  def session_open?(%{exchange: exchange}) do
    case TradingOptionsSim.ExchangeSessionCache.fetch(exchange) do
      nil -> false
      session -> TradingCore.MarketHours.open?(session, DateTime.utc_now())
    end
  end

  # Confirmed live 2026-09-15 as a real, serious bug distinct from the
  # earlier sim_run_id-staleness one this same run_id field already has
  # a fix for (see update_sim_run_id/2's own doc): that fix only covers
  # SimActivator's own "reuse an already-running monitor for a NEW
  # activation" path. It does nothing for a monitor that goes flat and
  # re-enters entirely on its own, driven purely by rule oscillation,
  # with no activate/1 call in between — state.sim_run_id was never
  # updated in that path at all, so every entry after the monitor's
  # very first one kept calling record_entry_fill/3 on the SAME
  # already-closed run row. entry_changeset/2 never touches `status`,
  # so this silently "resurrected" the row's entry_at/entry_price on
  # each cycle while its dozens of SimFill rows just kept accumulating
  # underneath it — one version was found with 51 fills (26 entry/25
  # exit) attached to a single SimRun row after ~3 minutes of a fast-
  # oscillating signal, its own total_run_commission summing every one
  # of them ($54.40 for what looked like a single one-contract trade in
  # the UI). Fixed by opening a genuinely new SimRun here whenever the
  # run this monitor was last pointed at is already closed — the
  # correct general fix, since SimActivator's own reactivation is just
  # one specific way a monitor can find itself flat with a stale
  # sim_run_id; a purely-internal flat cycle is another.
  defp ensure_open_run(state) do
    run = Sim.get_sim_run!(state.sim_run_id)

    if run.status == "closed" do
      {:ok, new_run} =
        Sim.open_sim_run(state.strategy_version, %{
          symbol: state.symbol,
          expiry: state.expiry,
          strike: state.strike,
          right: state.right,
          multiplier: state.multiplier,
          direction: state.direction
        })

      {new_run, %{state | sim_run_id: new_run.id}}
    else
      {run, state}
    end
  end

  defp submit_entry(state, snapshot) do
    action = if state.direction == "short", do: "sell", else: "buy"

    case fill_price_for(state, snapshot, action, "entry") do
      {:ok, price, fill_basis} ->
        # Once per entry: for "atr" this is a remote lookup.
        levels = risk_levels(state, price, snapshot)

        case level_through_mark(state, price, levels, snapshot) do
          nil -> record_entry(state, snapshot, action, price, fill_basis, levels)
          {kind, level, mark} -> skip_level_through_mark(state, price, kind, level, mark)
        end

      :no_price ->
        skip_unpriced(state, "entry")
    end
  end

  # No entry whose stop or target the option's own price is already
  # through, or within a quarter of the level's distance of.
  #
  # Both levels are set off the fill, which crosses part of the spread,
  # but checked against premium/1 (the option price, or the mid). When
  # the spread is wide relative to the level's distance, that price
  # already sits through it at the moment of entry, so the run exits on
  # the next tick and, with the quote unchanged and no cooldown,
  # re-enters straight away. 2026-11-04: an XLV 185C on a 5.90/6.90 book
  # filled at 6.65 with a 10% stop at 5.985 while its price was 5.98; it
  # entered and stopped 23 times within 15 seconds (-$1,952), and an XLU
  # call 22 times. A target can loop the same way (a last print near the
  # ask over a tight target), booking a loss as a "take_profit".
  #
  # The price must be at least a quarter of the way from the level back
  # to the fill, not just a tick clear of it: otherwise prints
  # alternating around the level let it in and stop it out over and
  # over. A quarter, not half: on the 2026-11-04 replay it caught 50 of
  # the 54 loop entries and no other trade (half blocked 6 more). Delaying the stop (stop_arm_seconds) only slows
  # such a loop when the quote is frozen; refusing the entry ends it.
  # The entry is retried on every tick, so it goes ahead once the book
  # tightens.
  @entry_guard_margin Decimal.new("0.25")

  @doc false
  def level_through_mark(state, price, levels, snapshot) do
    mark = premium(snapshot)

    case entry_guard_hit(state.direction, price, levels, mark) do
      nil -> nil
      {kind, level} -> {kind, level, mark}
    end
  end

  @doc """
  The entry guard shared with `ComboMonitor`: `{kind, level}` when `mark`
  (the price the levels will be checked on) is through the stop or the
  take-profit a fill at `price` would set, or less than a quarter of the
  way from that level back to `price`; nil otherwise. A combo passes its
  net credit as `price` and its net leg price as `mark`, direction
  "short".
  """
  def entry_guard_hit(_direction, _price, _levels, nil), do: nil

  def entry_guard_hit(direction, price, {stop, take_profit, _context}, mark) do
    guard_level = fn level ->
      Decimal.add(level, Decimal.mult(Decimal.sub(price, level), @entry_guard_margin))
    end

    cond do
      stop != nil and TradingCore.RiskControls.hit_stop_loss?(guard_level.(stop), mark, direction) ->
        {"stop", stop}

      take_profit != nil and
          TradingCore.RiskControls.hit_take_profit?(guard_level.(take_profit), mark, direction) ->
        {"take-profit", take_profit}

      true ->
        nil
    end
  end

  # Logged once per blocked spell, then at most every 10 minutes while
  # it lasts: the check repeats on every tick while the book stays wide.
  # The key is cleared on a successful entry. The process dictionary
  # (one process per contract) rather than a struct field, so a code
  # reload doesn't meet running monitors whose state lacks the key.
  @level_through_mark_log_every_s 600
  @level_through_mark_key :level_through_mark_logged_at

  defp skip_level_through_mark(state, price, kind, level, mark) do
    log_entry_guard_skip(
      "ContractMonitor: #{state.symbol} #{state.expiry} #{Decimal.to_string(state.strike)}#{state.right}",
      price,
      kind,
      level,
      mark
    )

    state
  end

  @doc false
  def log_entry_guard_skip(label, price, kind, level, mark) do
    now = System.monotonic_time(:second)
    last = Process.get(@level_through_mark_key)

    if last == nil or now - last >= @level_through_mark_log_every_s do
      Process.put(@level_through_mark_key, now)

      Logger.warning(
        "#{label} entry skipped -- the price #{Decimal.to_string(mark)} is too close to the #{kind} " <>
          "#{Decimal.to_string(level)} a fill at #{Decimal.to_string(price)} would set (spread too wide " <>
          "for the #{kind}); retrying on each tick"
      )
    end

    :ok
  end

  @doc false
  def clear_entry_guard_log, do: Process.delete(@level_through_mark_key)

  # The shared market_context stamp (TradingCore.MarketContext v1),
  # built once per fill from local caches only (no remote call) and
  # written into the fill's pricing_snapshot and the run's entry/exit
  # snapshot. Recording only: nothing reads it to decide a trade.
  #
  # It must never cost a fill. It is built before the fill is written,
  # so a raise here (a corrupted cache row, a payload shape nobody
  # anticipated) would crash the monitor at the moment of entry or exit
  # and lose the trade. Any failure is logged and the fill is written
  # without a stamp (nil), the same "omit rather than guess" rule the
  # stamp applies to its own values.
  @doc false
  def market_context do
    TradingCore.MarketContext.build(
      TradingOptionsSim.RegimeCache.current(),
      TradingOptionsSim.MarketContextSignals.values(),
      DateTime.utc_now()
    )
  rescue
    error ->
      Logger.warning("ContractMonitor: market_context not stamped: #{Exception.message(error)}")
      nil
  catch
    kind, reason ->
      Logger.warning("ContractMonitor: market_context not stamped: #{inspect({kind, reason})}")
      nil
  end

  @doc false
  def stamp(snapshot, nil), do: snapshot
  def stamp(snapshot, context), do: Map.put(snapshot, "market_context", context)

  defp record_entry(state, snapshot, action, price, fill_basis, levels) do
    context = market_context()
    now = DateTime.utc_now()
    {stop_loss_price, take_profit_price, risk_context} = levels

    {run, state} = ensure_open_run(state)

    case Sim.record_entry_fill(
           run,
           %{
             action: action,
             quantity: state.quantity,
             fill_price: price,
             filled_at: now,
             commission: estimate_commission(state, price, action),
             pricing_snapshot: stamp(jsonify_snapshot(Map.merge(snapshot, fill_basis)), context)
           },
           %{
             entry_at: now,
             entry_price: price,
             stop_loss_price: stop_loss_price,
             take_profit_price: take_profit_price,
             risk_at_entry: risk_at_entry(state, price, snapshot),
             entry_snapshot: stamp(jsonify_snapshot(Map.merge(snapshot, fill_basis)), context),
             context:
               entry_context(state)
               |> Map.merge(risk_context)
               |> Map.put("risk_basis", Sim.r_denominator(state.direction))
               |> Map.put("initial_stop_loss_price", decimal_string(stop_loss_price))
               |> Map.put("initial_take_profit_price", decimal_string(take_profit_price))
               |> Map.put("underlying_at_entry", snapshot["run_underlying_price"])
           }
         ) do
      {:ok, {_fill, run}} ->
        clear_entry_guard_log()

        Logger.info(
          "ContractMonitor: #{state.symbol} #{state.expiry} #{Decimal.to_string(state.strike)}#{state.right} entered at #{Decimal.to_string(price)}"
        )

        Sim.maybe_mark_prior_run_as_churn(state.strategy_version.id, run)

        %{
          state
          | position_open?: true,
            entered_at: now,
            unpriced_warned?: false,
            stop_loss_price: stop_loss_price,
            take_profit_price: take_profit_price,
            entry_price: price,
            exit_state: seed_excursion(%{}, price, snapshot["run_underlying_price"])
        }
        |> Map.put(:underlying_stop, risk_context["underlying_stop_level"])
        |> start_stop_ladder(run, price, action, take_profit_price, snapshot)

      {:error, reason} ->
        Logger.error("ContractMonitor: #{state.symbol} entry fill failed: #{inspect(reason)}")
        state
    end
  end

  defp decimal_string(%Decimal{} = d), do: Decimal.to_string(d)
  defp decimal_string(nil), do: nil

  # MFE / MAE as percent of the entry premium, in the position's favour
  # and against it, both >= 0 (excursion v2, see track_excursion/2): a
  # long that went up 5% and down 3% has mfe_pct 5, mae_pct 3. Measured
  # from the monitor's own entry price, falling back to the run's;
  # nothing is written when neither is usable, since this must never
  # fail an exit. "excursion_from" is "restart" when the monitor was
  # resumed mid-trade, since the extremes before the restart were not
  # kept. With the underlying at entry, at the MAE, at the MFE and at exit.
  @excursion_version 2

  defp excursion_context(state, run, snapshot) do
    case state.entry_price || run.entry_price do
      %Decimal{} = entry ->
        if Decimal.gt?(entry, 0) do
          exit_state =
            seed_excursion(state.exit_state, entry, snapshot["run_underlying_price"])

          excursion(state, entry, exit_state, snapshot)
        else
          %{}
        end

      _ ->
        %{}
    end
  end

  @doc false
  def excursion(state, entry, exit_state, snapshot) do
    sign = if state.direction == "short", do: -1, else: 1
    best = exit_state.best_premium
    worst = exit_state.worst_premium

    pct = fn price ->
      Decimal.to_float(Decimal.div(Decimal.sub(price, entry), entry)) * 100 * sign
    end

    %{
      "mfe_pct" => Float.round(max(pct.(best), 0.0), 4),
      "mae_pct" => Float.round(max(-pct.(worst), 0.0), 4),
      "best_premium" => Decimal.to_string(best),
      "worst_premium" => Decimal.to_string(worst),
      "excursion_version" => @excursion_version,
      "underlying_at_entry" => exit_state[:underlying_at_entry],
      "underlying_at_mfe" => exit_state[:underlying_at_mfe],
      "underlying_at_mae" => exit_state[:underlying_at_mae],
      "underlying_at_exit" => snapshot["run_underlying_price"],
      "excursion_from" => if(exit_state[:excursion_resumed], do: "restart", else: "entry")
    }
  end

  # Which stop a "stop_loss" exit hit. The exit_reason stays "stop_loss"
  # (fill pricing and CandidateGates treat every stop alike), and this
  # says whether it was the stop set at entry or one moved by
  # params["exit_strategy"] ("trailing" / "ratchet"). Judged against the
  # initial level saved at entry, so it survives a restart. "unknown" for
  # runs entered before that level was recorded.
  defp stop_context(state, run, "stop_loss") do
    context = run.context || %{}

    kind =
      cond do
        is_number(Map.get(state, :underlying_stop)) ->
          "underlying"

        not Map.has_key?(context, "initial_stop_loss_price") ->
          "unknown"

        same_level?(state.stop_loss_price, context["initial_stop_loss_price"]) ->
          "initial"

        Map.get(state.exit_state, :gain_locked) ->
          "gain_lock"

        true ->
          case {exit_strategy_config(state), gain_lock_config(state)} do
            {%{"method" => method}, _} when method in ["trailing", "ratchet"] -> method
            {_, %{}} -> "gain_lock"
            _ -> "moved"
          end
      end

    %{"stop_kind" => kind}
  end

  defp stop_context(_state, _run, _exit_reason), do: %{}

  defp same_level?(nil, nil), do: true

  defp same_level?(%Decimal{} = level, initial) when is_binary(initial),
    do: Decimal.equal?(level, Decimal.new(initial))

  defp same_level?(_level, _initial), do: false

  # A short's R denominator is its Reg-T margin, not the premium it
  # collected; see Sim.compute_short_risk_at_entry/6.
  defp risk_at_entry(%{direction: "short"} = state, price, snapshot) do
    Sim.compute_short_risk_at_entry(
      price,
      state.strike,
      state.right,
      positive_decimal(snapshot["run_underlying_price"]),
      state.multiplier,
      state.quantity
    )
  end

  defp risk_at_entry(state, price, _snapshot),
    do: Sim.compute_risk_at_entry(price, state.multiplier, state.quantity)

  defp positive_decimal(%Decimal{} = d), do: if(Decimal.gt?(d, 0), do: d)
  defp positive_decimal(n) when is_number(n) and n > 0, do: Decimal.from_float(n * 1.0)
  defp positive_decimal(_missing), do: nil

  defp submit_exit(state, snapshot, exit_reason) do
    action = if state.direction == "short", do: "buy", else: "sell"

    case fill_price_for(state, snapshot, action, exit_reason) do
      {:ok, price, fill_basis} ->
        record_exit(state, snapshot, action, exit_reason, price, fill_basis)

      :no_price ->
        skip_unpriced(state, exit_reason)
    end
  end

  defp record_exit(state, snapshot, action, exit_reason, price, fill_basis) do
    context = market_context()
    now = DateTime.utc_now()

    run = Sim.get_sim_run!(state.sim_run_id)
    realized_pnl = realized_pnl(run, price, state)
    exit_commission = estimate_commission(state, price, action)

    # The entry fill's own commission is already persisted; this exit
    # fill's isn't inserted until record_exit_fill/3 below, so
    # total_run_commission/1's sum here is entry-only until we add
    # exit_commission ourselves — matching trading_system's own
    # close_run/3, which sums both legs only after both orders exist.
    realized_pnl_net =
      case Sim.total_run_commission(run) do
        nil ->
          nil

        entry_commission ->
          Decimal.sub(realized_pnl, Decimal.add(entry_commission, exit_commission))
      end

    case Sim.record_exit_fill(
           run,
           %{
             action: action,
             quantity: state.quantity,
             fill_price: price,
             filled_at: now,
             commission: exit_commission,
             pricing_snapshot: stamp(jsonify_snapshot(Map.merge(snapshot, fill_basis)), context)
           },
           %{
             exit_at: now,
             exit_price: price,
             exit_reason: exit_reason,
             realized_pnl: realized_pnl,
             realized_pnl_net: realized_pnl_net,
             exit_snapshot: stamp(jsonify_snapshot(Map.merge(snapshot, fill_basis)), context),
             context:
               (run.context || %{})
               |> Map.merge(excursion_context(state, run, snapshot))
               |> Map.merge(stop_context(state, run, exit_reason))
           }
         ) do
      {:ok, {_fill, _run}} ->
        Logger.info(
          "ContractMonitor: #{state.symbol} #{state.expiry} #{Decimal.to_string(state.strike)}#{state.right} exited at #{Decimal.to_string(price)} (#{exit_reason})"
        )

        %{
          state
          | position_open?: false,
            entered_at: nil,
            last_exit_at: DateTime.utc_now(),
            entry_true_since: nil,
            unpriced_warned?: false,
            stop_loss_price: nil,
            take_profit_price: nil,
            entry_price: nil,
            exit_state: %{}
        }
        |> Map.put(:last_exit_loss?, loss?(realized_pnl_net || realized_pnl))
        |> Map.put(:underlying_stop, nil)

      {:error, reason} ->
        Logger.error("ContractMonitor: #{state.symbol} exit fill failed: #{inspect(reason)}")
        state
    end
  end

  # Chooses this fill's price and records how it was arrived at.
  #
  # With a real two-sided quote, fills against the book: the full touch
  # for a forced close (see @forced_exit_reasons), otherwise mid plus
  # @worked_spread_fraction of the spread in the direction that hurts.
  # Without one — the BlackScholes backend, or an IBKR contract whose
  # quote ticks haven't arrived — falls back to the model price, which
  # is the pre-existing behavior for every fill in this app.
  #
  # The returned map is merged into the persisted entry/exit snapshot,
  # so `SimFill.pricing_snapshot`'s documented "slippage applied" is a
  # real recorded number rather than an implicit zero.
  #
  # fill_slippage measures from the QUOTE MID, not the model price. It
  # measured from the model price until 2026-09-21, which silently
  # summed execution cost with pricer error -- and for options, where a
  # flat-IV model routinely disagrees with the book, the error term
  # dominated. The symptom was an inversion no execution assumption can
  # produce: a configured fraction of 0.5 realized 0.374 while 0.25
  # realized 0.392, over 8,239 fills. Keep the two quantities separate.
  #
  # Returns :no_price when there is neither a usable quote nor a model
  # price -- an IBKR option tick can arrive carrying only greeks or an
  # underlying price, typically in the first seconds after the open.
  # Never fabricate a fill from nothing: the caller skips the transition
  # and the next tick re-evaluates it.
  defp fill_price_for(state, snapshot, action, reason) do
    model_price = fill_price(snapshot["run_current_price"])

    case quote_from(snapshot) do
      nil when is_nil(model_price) ->
        :no_price

      nil ->
        # No quote to cross, so no execution cost and no mid to diverge
        # from. nil rather than "0" for the divergence: absent is not the
        # same as measured-and-zero, and conflating them is how the old
        # fill_slippage hid its own defect.
        {:ok, model_price,
         %{
           "fill_basis" => "model_price",
           "fill_slippage" => "0",
           "model_mid_divergence" => nil
         }}

      {bid, ask} ->
        fraction = spread_fraction(state, reason)
        price = touch_price(bid, ask, action, fraction) |> Decimal.round(2)
        mid = bid |> Decimal.add(ask) |> Decimal.div(2)

        {:ok, price,
         %{
           "fill_basis" => "quote",
           "fill_bid" => Decimal.to_string(bid),
           "fill_ask" => Decimal.to_string(ask),
           "fill_spread_fraction" => Decimal.to_string(fraction),
           # Execution cost: how far this fill crossed from the QUOTE MID.
           # Divided by (ask - bid) this is the realized spread fraction,
           # directly comparable to the configured one above and to an
           # externally measured effective/quoted spread ratio.
           "fill_slippage" => mid |> Decimal.sub(price) |> Decimal.abs() |> Decimal.to_string(),
           # Pricer error: how far the model price sat from the mid. A
           # separate quantity that used to be folded into fill_slippage
           # (see this function's own doc) and is worth keeping -- it is
           # a direct read on how wrong the flat-IV assumption is against
           # a real book, which nothing else in this app measures.
           "model_mid_divergence" => divergence(model_price, mid)
         }}
    end
  end

  # nil when there is no model price to compare: absent, not zero.
  defp divergence(nil, _mid), do: nil

  defp divergence(model_price, mid),
    do: model_price |> Decimal.sub(mid) |> Decimal.abs() |> Decimal.to_string()

  # Leaves state untouched apart from the warn-once flag: the position
  # stays as it was, and the next priced tick retries the transition.
  # Covers forced closes too -- EodCloser re-sends every tick, and the
  # expiry path always carries an intrinsic price.
  defp skip_unpriced(%{unpriced_warned?: true} = state, _reason), do: state

  defp skip_unpriced(state, reason) do
    Logger.warning(
      "ContractMonitor: #{state.symbol} #{state.expiry} #{Decimal.to_string(state.strike)}#{state.right} " <>
        "#{reason} skipped -- no option price or quote yet; retrying on the next tick"
    )

    %{state | unpriced_warned?: true}
  end

  @doc false
  def spread_fraction(state, reason) do
    if reason in @forced_exit_reasons do
      Decimal.new(to_string(@forced_exit_spread_fraction))
    else
      state.worked_spread_fraction
    end
  end

  # Mid, moved `fraction` of the way across the spread against the
  # trader: a buy pays up toward the ask, a sell gives up toward the
  # bid. At fraction 0.5 this is exactly the touch.
  @doc false
  def touch_price(bid, ask, action, fraction) do
    mid = bid |> Decimal.add(ask) |> Decimal.div(2)
    concession = ask |> Decimal.sub(bid) |> Decimal.mult(fraction)

    if action == "buy",
      do: Decimal.add(mid, concession),
      else: Decimal.sub(mid, concession)
  end

  # A quote is only usable if both sides are present and actually
  # crossed the right way. A zero/negative bid, or an inverted book
  # (crossed or locked quotes do occur, especially around the open and
  # at expiry), would produce a nonsense fill — fall back to the model
  # price rather than inventing one, matching this module's existing
  # "never fabricate a price" posture.
  defp quote_from(snapshot) do
    with bid when is_number(bid) <- snapshot["run_bid"],
         ask when is_number(ask) <- snapshot["run_ask"],
         true <- bid > 0 and ask > bid do
      {to_decimal(bid), to_decimal(ask)}
    else
      _ -> nil
    end
  end

  defp to_decimal(value) when is_float(value), do: Decimal.from_float(value)
  defp to_decimal(value) when is_integer(value), do: Decimal.new(value)

  # BlackScholes.compute/1 returns a raw float — round to cent precision
  # rather than storing floating-point noise (e.g. 5.1999999999999998) as
  # a fill price. Decimal.from_float/1 itself is exact (preserves every
  # digit of the float's own decimal representation); the precision loss
  # this guards against is upstream, in the float arithmetic itself.
  @doc false
  def fill_price(price) when is_float(price) do
    price |> Decimal.from_float() |> Decimal.round(2)
  end

  # "run_current_price" is usually a plain float (BlackScholes.compute/1's
  # own return shape, or IBKRLive's tick.price), but a rule tree can
  # reference a run_-prefixed key that a trading_signal broadcast
  # happens to shadow with its own Decimal value (see build_snapshot/3's
  # own doc on run_-prefix precedence) — confirmed live 2026-09-15: a
  # signal-derived Decimal reaching here crashed this GenServer outright
  # with a FunctionClauseError, since only the is_float/1 clause existed.
  def fill_price(%Decimal{} = price), do: Decimal.round(price, 2)
  def fill_price(price) when is_integer(price), do: price |> Decimal.new() |> Decimal.round(2)

  # nil: no price on this tick. Crashed the monitor with a
  # FunctionClauseError until 2026-09-23 -- 78 crashes in the first two
  # seconds after that day's open, when entry rules fired against IBKR
  # option ticks that had not yet carried a price.
  def fill_price(nil), do: nil

  # entry_snapshot/exit_snapshot are DB `:map` columns Ecto persists via
  # Jason — but this same snapshot map is also handed to
  # TradingCore.RuleEngine.evaluate/2 for live rule evaluation, whose own
  # type spec explicitly allows `Decimal.t() | number()` values (that's
  # correct and expected there, not a bug to "fix" upstream). Jason has
  # no built-in Decimal encoder (deriving one is a library-wide decision
  # this app doesn't own), so a Decimal value survives evaluation just
  # fine but crashes Ecto's insert/update with
  # Protocol.UndefinedError — confirmed live 2026-09-15: a
  # trading_signal-sourced Decimal in the snapshot crashed submit_entry/2
  # with exactly this error. Converted to a plain string here, at the
  # point of persistence only — the in-memory snapshot RuleEngine
  # actually evaluates against is never touched.
  @doc false
  def jsonify_snapshot(snapshot) do
    Map.new(snapshot, fn
      {key, %Decimal{} = value} -> {key, Decimal.to_string(value)}
      {key, value} -> {key, value}
    end)
  end

  defp realized_pnl(run, exit_price, state) do
    entry_price = run.entry_price || Decimal.new(0)

    diff =
      if state.direction == "short",
        do: Decimal.sub(entry_price, exit_price),
        else: Decimal.sub(exit_price, entry_price)

    diff |> Decimal.mult(state.quantity) |> Decimal.mult(state.multiplier)
  end

  # Estimated per-fill commission via TradingCore.Costs.IBKR.option_cost/5
  # (Fixed plan, IBKR's published options schedule — see that module's
  # own moduledoc for its unverified-against-real-fills caveats: no ORF,
  # no :tiered support, no percentage-of-notional cap). `notional` is
  # this fill's actual trade value (fill_price × multiplier × quantity),
  # matching order_cost/4's stock analog (`value = fill_price × shares`)
  # rather than a strike-based notional — the fill price is what this
  # contract actually traded at, so it's the more accurate of
  # option_cost/5's own two documented notional choices.
  @doc false
  def estimate_commission(state, fill_price, action) do
    side = if action == "sell", do: :sell, else: :buy
    notional = fill_price |> Decimal.mult(state.multiplier) |> Decimal.mult(state.quantity)
    TradingCore.Costs.IBKR.option_cost(Decimal.new(state.quantity), notional, side)
  end

  # Exploratory context captured once, at entry, for later per-regime /
  # per-DTE-bucket performance rollups — see the `add_context_to_sim_runs`
  # migration's own comment for why this is a free-form map rather than
  # dedicated columns. `regime_label` is `nil` whenever
  # SignalConnection.current_regime/0 fails (trading_signal unreachable,
  # not yet connected) — a real, distinct "unknown" state, never guessed
  # at or defaulted to a fake label, same fail-closed posture this
  # module already uses for a missing rule-tree signal.
  defp entry_context(state) do
    %{
      "regime_label" => regime_label(),
      "dte_at_entry" => days_to_expiry(state.expiry),
      "implied_volatility" => state.implied_volatility
    }
  end

  @doc false
  def regime_label do
    case TradingOptionsSim.SignalConnection.current_regime() do
      {:ok, %{label: label}} -> label
      {:error, _reason} -> nil
    end
  end

  defp force_close_expiry(state, spot, dte) do
    intrinsic = BlackScholes.price_at_expiry(spot, Decimal.to_float(state.strike), state.right)
    snapshot = %{"run_current_price" => intrinsic, "run_underlying_price" => spot, "dte" => dte}
    submit_exit(state, snapshot, "expiry")
  end

  @doc """
  Trading days' calendar distance from today to `expiry` ("YYYYMMDD"),
  counted on the **US/Eastern** date. UTC flips at 8pm ET, so a UTC count
  said "1 DTE" for the last four hours of the day before -- and disagreed
  with trading_live, which counts on the ET trading date.
  """
  @spec days_to_expiry(String.t(), Date.t()) :: integer()
  def days_to_expiry(expiry, today \\ et_today()) when is_binary(expiry) do
    <<y::binary-size(4), m::binary-size(2), d::binary-size(2)>> = expiry
    expiry_date = Date.new!(String.to_integer(y), String.to_integer(m), String.to_integer(d))
    Date.diff(expiry_date, today)
  end

  defp et_today, do: DateTime.now!("America/New_York") |> DateTime.to_date()
end
