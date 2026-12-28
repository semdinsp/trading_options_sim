defmodule TradingOptionsSim.Sim.StrategyVersion do
  @moduledoc """
  An immutable strategy version — reused shape from
  `TradingSystem.Trading.StrategyVersion`, adapted for options (see
  `OPTIONS_SIM_ARCHITECTURE_PLAN.md` §2). `params`/`rules`/
  `usage_conditions`/`position_sizing`/`option_leg_config` are never
  mutated in place once created — tweaking a strategy means calling
  `changeset/2` again with a new `version` number, not updating an
  existing row.

  **Three lifecycle stages, not `trading_system`'s five**:
  `discovery -> quarantine -> test_portfolio`, plus terminal `retired`.
  No `live` stage — this app never places a real order (see plan §7).
  `test_portfolio` is this app's terminal "proven, ready to hand off"
  stage; going live is a link to `trading_live` (or an options-capable
  equivalent), not a stage advance — mirrors how `trading_system` treats
  a `trading_live` link as a marker rather than a `lifecycle_stage`
  change.

  **Link direction, corrected 2026-09-13** (see
  `OPTIONS_SIM_ARCHITECTURE_PLAN.md` §4): the link is written by the
  *pulling* app (`trading_live`) calling this app's own
  `link_live_strategy`/`unlink_live_strategy` API, the same way
  `trading_live` itself calls `trading_system`'s `link_trading_live`/
  `unlink_trading_live` after building its own local record —
  mirroring `TradingSystem.Trading.StrategyVersion`'s own
  `trading_live_active`/`trading_live_strategy_id`/
  `trading_live_linked_at`/`trading_live_unlinked_at` fields exactly.
  `live_strategy_active` is a comparison-visibility label only — it
  never gates whether this app's own lifecycle logic picks a version
  up, same as `trading_system`'s `trading_live_active`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias TradingCore.RuleEngine
  alias TradingCore.TradingSessions

  @primary_key {:id, UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id

  @directions ~w(long short)
  @lifecycle_stages ~w(discovery quarantine test_portfolio retired)
  @retired_reasons ~w(manual failed_quarantine abandoned lifecycle_review)
  @sources ~w(native promoted_from_trading_system)

  # IBKR's three trading sessions, the same values trading_live stores as
  # after_hours_policy (see TradingCore.TradingSessions). Options
  # trade only in the regular session, so ContractMonitor.session_open?/1
  # gates every value on it; the setting is recorded and exported so
  # trading_live copies it at promotion.
  @trading_hours_policies TradingSessions.policies()

  @option_rights ~w(C P either)
  # Same rule as @strike_selections: resolvable values only. "fixed" and
  # "leaps" both resolve via resolve_contract_template/1 (which treats
  # them identically -- "leaps" is documentation, not behaviour) and
  # "dte_target" via ContractSelector.
  @expiry_selections ~w(fixed dte_target leaps)
  # Every value here MUST have a resolver, because this validation is
  # the only thing standing between a saved version and a silent
  # non-activation.
  #
  #   fixed_strike -> SimActivator.resolve_contract_template/1
  #   atm_offset   -> TradingOptionsSim.ContractSelector.resolve/2
  #
  # fixed_delta and pct_otm were accepted here until 2026-09-20 and had
  # no resolver on either path: a version using one saved cleanly, then
  # failed at activation with :unsupported_leg_config. Nothing in the
  # catalog used them (checked: all 31 versions were fixed_strike), so
  # they are removed rather than left as a trap. Re-add a value here in
  # the SAME change that gives it a resolver, never before.
  @strike_selections ~w(fixed_strike atm_offset)

  schema "strategy_versions" do
    field :version, :integer
    field :params, :map, default: %{}
    field :rules, :map, default: %{}
    field :usage_conditions, :map, default: %{}
    field :position_sizing, :map
    field :direction, :string, default: "long"

    field :option_leg_config, :map, default: %{}

    field :lifecycle_stage, :string, default: "discovery"
    field :quarantine_started_at, :utc_datetime
    # When the version last entered test_portfolio (set by
    # Sim.promote_strategy_version/2). Not `promoted_at`, which is the
    # trading_system-import timestamp below and is never set here.
    field :test_portfolio_at, :utc_datetime
    field :quarantine_trading_days, :integer, default: 0
    field :quarantine_last_counted_date, :date
    field :retired_reason, :string

    # Durable activation record — see this field's own migration for why
    # "activated" can't be derived from "has an open SimRun" alone (a
    # flat-but-active version has no open run at all). `activated_at` is
    # set when a version goes inactive -> active and kept unchanged by a
    # re-activation of an already-active version (e.g. SimReactivator on
    # boot — see Sim.mark_activated/1 for why); `deactivated_at` is set on
    # deactivate/1; `not is_nil(activated_at) and is_nil(deactivated_at)`
    # is "currently active." Mirrors trading_live's own
    # LiveStrategySettings.deactivated_at convention.
    field :activated_at, :utc_datetime
    field :deactivated_at, :utc_datetime

    field :live_strategy_app, :string
    field :live_strategy_id, :binary_id
    field :live_strategy_active, :boolean, default: false
    field :live_linked_at, :utc_datetime_usec
    field :live_unlinked_at, :utc_datetime

    field :generation, :integer, default: 0

    field :source, :string, default: "native"
    field :source_trading_system_version_id, :binary_id
    field :promoted_at, :utc_datetime
    field :promoted_snapshot, :map

    field :notes, :string
    field :rating, :integer
    field :deleted_at, :utc_datetime

    # Operator-adjustable trading-hours/overnight settings — see
    # trading_hours_policies/0's own doc for the value set, and
    # ContractMonitor.session_open?/1 / EodCloser for enforcement.
    field :trading_hours_policy, :string, default: "regular_hours"
    field :overnight_hold, :boolean, default: false

    # Operator override for the entry delay in minutes, changeable on a
    # running strategy (the version's params are frozen). nil = no
    # override. Precedence and live update: TradingOptionsSim.EntryDelay.
    field :entry_delay_minutes, :integer

    belongs_to :strategy, TradingOptionsSim.Sim.Strategy
    belongs_to :parent_version, __MODULE__, foreign_key: :parent_version_id
    belongs_to :target_pool, TradingOptionsSim.Sim.TargetPool

    many_to_many :tags, TradingOptionsSim.Sim.Tag,
      join_through: TradingOptionsSim.Sim.StrategyVersionTag,
      on_replace: :delete

    # Preload-only association for Sim.list_active_strategy_versions/0's
    # "which contracts does this version currently have a monitor
    # running for" view — not used for casting/changesets, only ever
    # queried through with a :where-scoped preload.
    has_many :sim_runs, TradingOptionsSim.Sim.SimRun

    timestamps(type: :utc_datetime)
  end

  @doc "The full set of valid `lifecycle_stage` values, in stage order."
  @spec lifecycle_stages() :: [String.t()]
  def lifecycle_stages, do: @lifecycle_stages

  @doc "The full set of valid `direction` values."
  @spec directions() :: [String.t()]
  def directions, do: @directions

  @doc "The full set of valid `retired_reason` values."
  @spec retired_reasons() :: [String.t()]
  def retired_reasons, do: @retired_reasons

  @doc "The full set of valid `trading_hours_policy` values, in dropdown order."
  @spec trading_hours_policies() :: [String.t()]
  def trading_hours_policies, do: @trading_hours_policies

  @doc "Human-readable label for one `trading_hours_policy` value — the dropdown's own option text."
  @spec trading_hours_policy_label(String.t()) :: String.t()
  def trading_hours_policy_label(policy), do: TradingSessions.label(policy)

  @doc """
  Builds a new strategy version. Never mutated in place once created —
  tweaking a strategy means calling this again with a new `version`
  number. `parent_version_id`/`generation` are lineage, set together by
  a future `fork_strategy_version/2` for a forked version.
  """
  def changeset(strategy_version, attrs) do
    strategy_version
    |> cast(attrs, [
      :strategy_id,
      :version,
      :params,
      :rules,
      :usage_conditions,
      :position_sizing,
      :direction,
      :option_leg_config,
      :parent_version_id,
      :generation,
      :target_pool_id,
      :source,
      :source_trading_system_version_id,
      :promoted_at,
      :promoted_snapshot
    ])
    |> validate_required([:strategy_id, :version, :position_sizing])
    |> validate_inclusion(:direction, @directions)
    |> validate_inclusion(:source, @sources)
    |> validate_number(:generation, greater_than_or_equal_to: 0)
    |> validate_option_leg_config()
    |> validate_params()
    |> validate_rules()
    |> unique_constraint([:strategy_id, :version])
    |> foreign_key_constraint(:parent_version_id)
    |> foreign_key_constraint(:target_pool_id)
    |> foreign_key_constraint(:strategy_id)
  end

  @doc """
  Same "deliberate exception, no lifecycle-stage guard" shape as
  `trading_system`'s `rating_changeset/2` — an operator judgment applied
  after a version exists, not part of its trading logic.
  """
  def rating_changeset(strategy_version, attrs) do
    strategy_version
    |> cast(attrs, [:rating])
    |> validate_number(:rating, greater_than_or_equal_to: 1, less_than_or_equal_to: 5)
  end

  @doc """
  Same deliberate-exception shape as `rating_changeset/2` — notes are
  revisable commentary. `notes` is a `:string` column (`varchar(255)`
  in Postgres — see this schema's own migration); without this length
  validation, exceeding it raises an unhandled `Postgrex.Error`
  (`string_data_right_truncation`) instead of failing the changeset,
  turning a normal validation case into a 500.
  """
  def notes_changeset(strategy_version, attrs) do
    strategy_version
    |> cast(attrs, [:notes])

    # No max: notes carry a structured caveat block (see
    # TradingOptionsSim.Sim.Caveat), and the old 255 was an accident of
    # `add :notes, :string` rather than a deliberate ceiling. The column
    # is :text as of 20260919120000.
  end

  @doc """
  Same deliberate-exception shape as `rating_changeset/2` —
  `trading_hours_policy`/`overnight_hold` are operator-adjustable
  settings, not part of a version's immutable trading logic, so
  changing them doesn't require a new `version` number the way
  `rules`/`option_leg_config` would. Named `operational_changeset/2`
  to match `trading_live`'s own identical-purpose changeset
  (`LiveStrategySettings.operational_changeset/2`, confirmed by
  reading that schema directly).
  """
  def operational_changeset(strategy_version, attrs) do
    strategy_version
    |> cast(attrs, [:trading_hours_policy, :overnight_hold, :entry_delay_minutes])
    |> normalize_trading_hours_policy()
    |> validate_inclusion(:trading_hours_policy, @trading_hours_policies)
    |> validate_number(:entry_delay_minutes, greater_than_or_equal_to: 0)
    |> check_constraint(:entry_delay_minutes, name: :entry_delay_minutes_non_negative)
  end

  # An old name (regular_hours_only, regular_and_extended, extended_only,
  # unrestricted) is still accepted from API callers and stored as its
  # new one; anything unknown is left as given so validation rejects it.
  defp normalize_trading_hours_policy(changeset) do
    case get_change(changeset, :trading_hours_policy) do
      nil ->
        changeset

      policy ->
        case TradingSessions.normalize(policy) do
          nil -> changeset
          new -> put_change(changeset, :trading_hours_policy, new)
        end
    end
  end

  @doc """
  Records an activation or deactivation — see `activated_at`'s own doc
  for why this is a durable field, not derived from `SimRun` state.
  Deliberately separate from `lifecycle_stage_changeset/2`: activation
  is orthogonal to lifecycle stage (a version at any stage can be
  activated/deactivated — see `SimActivator`'s own moduledoc).
  """
  def activation_changeset(strategy_version, attrs) do
    cast(strategy_version, attrs, [:activated_at, :deactivated_at])
  end

  @doc """
  The lifecycle-stage transition changeset — see this module's own
  moduledoc for the three-stage state machine and
  `TradingOptionsSim.Sim.promote_strategy_version/2`/
  `downgrade_strategy_version/3` for the only callers. Deliberately
  separate from `changeset/2`'s cast list, same reasoning as
  `trading_system`'s own `lifecycle_stage_changeset/2`.
  """
  def lifecycle_stage_changeset(strategy_version, attrs) do
    strategy_version
    |> cast(attrs, [
      :lifecycle_stage,
      :quarantine_started_at,
      :test_portfolio_at,
      :quarantine_trading_days,
      :quarantine_last_counted_date,
      :retired_reason
    ])
    |> validate_inclusion(:lifecycle_stage, @lifecycle_stages)
    |> validate_number(:quarantine_trading_days, greater_than_or_equal_to: 0)
    |> validate_inclusion(:retired_reason, @retired_reasons)
  end

  @doc """
  Records a link to a `live_strategy_app`'s own strategy record —
  `lifecycle_stage` stays `test_portfolio`, same "marker, not a stage
  advance" pattern `trading_system.promote_strategy_version(version,
  "live")` uses for `trading_live_linked_at`. Called by
  `Sim.link_live_strategy/3`, which the pulling app's own promotion flow
  invokes after it has already built its local record — see plan §4.
  """
  def link_live_strategy_changeset(strategy_version, attrs) do
    cast(strategy_version, attrs, [
      :live_strategy_app,
      :live_strategy_id,
      :live_strategy_active,
      :live_linked_at
    ])
  end

  @doc """
  Unlinks from `live_strategy_app` — called when that app kills/deletes/
  unpromotes the strategy it was linked to. Sets `live_strategy_active:
  false` and `live_unlinked_at`; **deliberately leaves
  `live_strategy_app`/`live_strategy_id`/`live_linked_at` alone** so the
  version's link history stays visible, mirroring
  `TradingSystem.Trading.StrategyVersion.trading_live_link_changeset/2`'s
  own doc for why unlinking never erases history.
  """
  def unlink_live_strategy_changeset(strategy_version, attrs) do
    cast(strategy_version, attrs, [:live_strategy_active, :live_unlinked_at])
  end

  @doc """
  Undoes a live retirement when the same live record links again: active
  link, no `live_unlinked_at`, back in `test_portfolio`. Only
  `Sim.link_live_strategy/3` calls it, after checking the version is one
  that unlinking demoted.
  """
  def relink_live_strategy_changeset(strategy_version) do
    change(strategy_version,
      lifecycle_stage: "test_portfolio",
      live_strategy_active: true,
      live_unlinked_at: nil
    )
  end

  @doc """
  The stop / exit configs this app can actually run, as errors on
  `:params` (empty when valid). Public so the promotion export applies
  the same rules.

    * `"risk_controls"`: `"method" => "percent_of_entry"` with positive
      `"stop_loss_percent"` and `"take_profit_percent"` (percent of the
      premium), or `"volatility_multiple"` with positive `"sl_vol_mult"`
      and `"tp_vol_mult"` (multiples of the premium's daily vol, see
      `ContractMonitor.premium_vol_values/2`) AND the two percents, used
      when that vol is unavailable, or `"atr"` with positive
      `"sl_atr_mult"` and `"tp_atr_mult"` (multiples of the underlying's
      daily ATR, carried into premium by the entry delta) AND the two
      percents, the fallback when there is no ATR. Optional boolean
      `"round_numbers"` for any. Any other method is rejected rather than run:
      `TradingCore.RiskControls` falls back to its 5%/10% default for a
      method it can't resolve.
    * `"exit_strategy"`: `"ratchet"` with positive `"trigger_pct"` and a
      `"lock_pct"` from 0 up to `trigger_pct`, or `"trailing"` with a
      `"trail_pct"` between 0 and 100 (exclusive). The shapes
      `TradingCore.ExitStrategy` and trading_live accept.
    * `"entry_delay_minutes"`: a non-negative integer — no new entry
      until that many minutes after today's open, so the market can
      settle. Overrides the app-wide `:default_entry_delay_minutes`.
      Exits are never delayed. See `ContractMonitor.entry_delay_elapsed?/2`.
    * `"entry_confirm_seconds"`: a non-negative integer — the entry rule
      must hold on every tick for that long before entering. See
      `ContractMonitor.entry_confirmed?/2`.
    * `"reentry_cooldown_seconds"`: a non-negative integer — no new entry
      on a contract until that long after its last exit. See
      `ContractMonitor.cooled_down?/2`.
    * `"stop_arm_seconds"`: a non-negative integer — the stop-loss can't
      fire until that long after entry (the take-profit is never
      delayed). Single-leg versions only: `ComboMonitor` ignores it.
      See `ContractMonitor.stop_armed?/1`.
    * `"reentry_cooldown_after_loss_seconds"`: a non-negative integer or
      `"rest_of_session"` — used instead of `reentry_cooldown_seconds`
      after a losing exit (net P&L below 0); a winning exit keeps the
      plain cooldown. Single-leg versions only: `ComboMonitor` ignores it.
      See `ContractMonitor.cooled_down?/2`.
    * `"max_hold_sessions"`: a positive integer, the time stop. See
      `TradingOptionsSim.HoldLimit`.
    * `"stop_trigger"`: `"current"` (the default) or `"mid_confirmed"`:
      the stop is judged on the quote mid, deferred while the spread is
      over 15% of the mid, and fires on a second breaching tick at least
      2 s after the first. See `ContractMonitor.risk_exit/2`.
    * `risk_controls` `"no_take_profit": true` (any method) drops the
      target; `take_profit_percent` is then not required.
    * `risk_controls` `"underlying_atr"` with positive
      `"underlying_atr_mult"` k and `"stop_loss_percent"` (the fallback
      without an ATR): no premium stop; the stop is the underlying k x
      the 20-minute ATR (daily ATR(14) x sqrt(20/390)) against the
      position. Single-leg versions only.
    * `"gain_lock"`: `%{"trigger_r" => t, "lock_r" => l}` with `t > 0` and
      `0 <= l < t`. Once the premium has moved `t` R in the position's
      favour, the stop moves to lock in `l` R (0 = breakeven), and the
      take profit stays. R is `risk_controls`' `stop_loss_percent` of the
      entry premium, so `risk_controls` is required. Single-leg versions
      only. See `ContractMonitor.gain_lock_stop/6`.
  """
  @spec params_errors(map() | nil) :: [String.t()]
  def params_errors(params) when is_map(params) do
    risk_controls_errors(Map.get(params, "risk_controls", :absent)) ++
      exit_strategy_errors(Map.get(params, "exit_strategy", :absent)) ++
      entry_delay_errors(Map.get(params, "entry_delay_minutes", :absent)) ++
      seconds_errors("entry_confirm_seconds", Map.get(params, "entry_confirm_seconds", :absent)) ++
      seconds_errors(
        "reentry_cooldown_seconds",
        Map.get(params, "reentry_cooldown_seconds", :absent)
      ) ++
      seconds_errors("stop_arm_seconds", Map.get(params, "stop_arm_seconds", :absent)) ++
      max_hold_errors(Map.get(params, "max_hold_sessions")) ++
      loss_cooldown_errors(Map.get(params, "reentry_cooldown_after_loss_seconds", :absent)) ++
      stop_trigger_errors(Map.get(params, "stop_trigger", :absent)) ++
      gain_lock_errors(Map.get(params, "gain_lock", :absent), Map.get(params, "risk_controls"))
  end

  def params_errors(_params), do: []

  defp seconds_errors(_key, :absent), do: []
  defp seconds_errors(_key, secs) when is_integer(secs) and secs >= 0, do: []
  defp seconds_errors(key, _), do: ["#{key} must be a non-negative integer"]

  # TradingOptionsSim.HoldLimit; nil is unlimited, as in trading_pairs.
  defp max_hold_errors(nil), do: []
  defp max_hold_errors(n) when is_integer(n) and n > 0, do: []
  defp max_hold_errors(_), do: ["max_hold_sessions must be a positive integer"]

  defp stop_trigger_errors(:absent), do: []
  defp stop_trigger_errors(trigger) when trigger in ["current", "mid_confirmed"], do: []

  defp stop_trigger_errors(_),
    do: ["stop_trigger must be \"current\" or \"mid_confirmed\""]

  # Used instead of reentry_cooldown_seconds after a losing exit only:
  # seconds, or "rest_of_session" (until the next New York trading date).
  defp loss_cooldown_errors(:absent), do: []
  defp loss_cooldown_errors("rest_of_session"), do: []
  defp loss_cooldown_errors(secs) when is_integer(secs) and secs >= 0, do: []

  defp loss_cooldown_errors(_),
    do: [
      "reentry_cooldown_after_loss_seconds must be a non-negative integer or \"rest_of_session\""
    ]

  # R is risk_controls' stop_loss_percent of the entry premium, so a gain
  # lock needs risk_controls (every method carries stop_loss_percent).
  defp gain_lock_errors(:absent, _risk_controls), do: []

  defp gain_lock_errors(%{"trigger_r" => trigger, "lock_r" => lock}, risk_controls)
       when is_number(trigger) and is_number(lock) and trigger > 0 and lock >= 0 and
              lock < trigger do
    case risk_controls do
      %{"stop_loss_percent" => pct} when is_number(pct) and pct > 0 -> []
      _ -> ["gain_lock needs risk_controls with a stop_loss_percent (R is that stop distance)"]
    end
  end

  defp gain_lock_errors(_config, _risk_controls),
    do: ["gain_lock needs trigger_r > 0 and 0 <= lock_r < trigger_r"]

  defp entry_delay_errors(:absent), do: []
  defp entry_delay_errors(minutes) when is_integer(minutes) and minutes >= 0, do: []
  defp entry_delay_errors(_), do: ["entry_delay_minutes must be a non-negative integer"]

  defp risk_controls_errors(:absent), do: []

  defp risk_controls_errors(%{"method" => "percent_of_entry"} = config),
    do: levels_config_errors(config, ["stop_loss_percent" | take_profit_key(config)])

  # "underlying_atr": the stop is underlying_atr_mult x the 20-minute ATR
  # of the underlying against the position (no premium stop);
  # stop_loss_percent is the fallback when there is no ATR at entry.
  # Single-leg versions only.
  defp risk_controls_errors(%{"method" => "underlying_atr"} = config),
    do:
      levels_config_errors(config, [
        "underlying_atr_mult",
        "stop_loss_percent" | take_profit_key(config)
      ])

  # The percents are required too: they are the fallback when the entry
  # tick has no premium vol, and without them RiskControls would use its
  # own default.
  defp risk_controls_errors(%{"method" => "volatility_multiple"} = config),
    do:
      levels_config_errors(config, [
        "sl_vol_mult",
        "tp_vol_mult",
        "stop_loss_percent",
        "take_profit_percent"
      ])

  # "atr": multiples of the underlying's daily ATR, carried into premium by
  # the entry delta (ContractMonitor.risk_levels/3). Same key names as
  # trading_system's "atr". The percents are the fallback when there is no
  # ATR or delta at entry.
  defp risk_controls_errors(%{"method" => "atr"} = config),
    do:
      levels_config_errors(config, [
        "sl_atr_mult",
        "tp_atr_mult",
        "stop_loss_percent",
        "take_profit_percent"
      ])

  defp risk_controls_errors(%{"method" => method}),
    do: [
      "risk_controls.method #{inspect(method)} is not supported; " <>
        "use percent_of_entry, volatility_multiple, atr or underlying_atr"
    ]

  defp risk_controls_errors(_config),
    do: ["risk_controls must be a map with a \"method\""]

  defp levels_config_errors(config, keys) do
    Enum.flat_map(keys, fn key ->
      if positive?(config[key]), do: [], else: ["risk_controls.#{key} must be a positive number"]
    end) ++
      if(Map.get(config, "round_numbers", false) in [true, false],
        do: [],
        else: ["risk_controls.round_numbers must be true or false"]
      ) ++
      if(Map.get(config, "no_take_profit", false) in [true, false],
        do: [],
        else: ["risk_controls.no_take_profit must be true or false"]
      )
  end

  # "no_take_profit": true drops the target, so take_profit_percent isn't
  # required (for percent_of_entry and underlying_atr).
  defp take_profit_key(%{"no_take_profit" => true}), do: []
  defp take_profit_key(_config), do: ["take_profit_percent"]

  defp exit_strategy_errors(:absent), do: []

  defp exit_strategy_errors(%{
         "method" => "ratchet",
         "trigger_pct" => trigger,
         "lock_pct" => lock
       })
       when is_number(trigger) and is_number(lock) and trigger > 0 and lock >= 0 and
              lock <= trigger,
       do: []

  defp exit_strategy_errors(%{"method" => "ratchet"}),
    do: ["exit_strategy ratchet needs trigger_pct > 0 and 0 <= lock_pct <= trigger_pct"]

  defp exit_strategy_errors(%{"method" => "trailing", "trail_pct" => trail})
       when is_number(trail) and trail > 0 and trail < 100,
       do: []

  defp exit_strategy_errors(%{"method" => "trailing"}),
    do: ["exit_strategy trailing needs 0 < trail_pct < 100"]

  defp exit_strategy_errors(_config),
    do: ["exit_strategy.method must be \"ratchet\" or \"trailing\""]

  defp positive?(n), do: is_number(n) and n > 0

  # ContractMonitor never supplies `prev_` values, so a transition op
  # (crosses_above/crosses_below/sign_flip/changed) evaluates as unknown on
  # every tick and never fires, on either side. Rejected everywhere.
  @rule_validation_opts [
    entry: [allow_transition_ops: false],
    exit: [allow_transition_ops: false]
  ]

  @doc """
  Errors for a `rules` map (`%{"entry" => node, "exit" => node}`), `[]`
  when valid, as messages like `"exit.all[1].op: unknown op (supported:
  ...)"`. Delegates to `TradingCore.RuleEngine.validate_rules/2`, which
  accepts exactly what the engine evaluates and nothing it would silently
  treat as unknown (unknown ops, non-numeric values, `"any": []`,
  malformed nodes). Before trading_core v0.4.5 an unknown op such as
  trading_system's `ne` exit was stored without complaint and never fired.
  This app also rejects transition ops (see `@rule_validation_opts`).

  Public so callers that build rules outside a changeset can check them
  first.
  """
  @spec rules_errors(map() | nil) :: [String.t()]
  def rules_errors(nil), do: []

  def rules_errors(rules) when is_map(rules),
    do: rules |> RuleEngine.validate_rules(@rule_validation_opts) |> RuleEngine.format_errors()

  def rules_errors(other), do: ["rules must be a map, got #{inspect(other)}"]

  defp validate_rules(changeset) do
    changeset
    |> get_field(:rules)
    |> rules_errors()
    |> Enum.reduce(changeset, &add_error(&2, :rules, &1))
  end

  defp validate_params(changeset) do
    changeset
    |> get_field(:params)
    |> params_errors()
    |> Enum.reduce(changeset, &add_error(&2, :params, &1))
  end

  defp validate_option_leg_config(changeset) do
    case get_field(changeset, :option_leg_config) do
      nil ->
        changeset

      config when config == %{} ->
        changeset

      config ->
        changeset
        |> validate_leg_config_field(config, "right", @option_rights)
        |> validate_leg_config_field(config, "expiry_selection", @expiry_selections)
        |> validate_leg_config_field(config, "strike_selection", @strike_selections)
        |> validate_combo(config)
    end
  end

  # A multi_leg combo (TradingOptionsSim.Combo) has its own config
  # shape, and its structure fixes the direction.
  defp validate_combo(changeset, config) do
    if TradingOptionsSim.Combo.combo?(config) or Map.has_key?(config, "multi_leg") do
      config
      |> Map.put_new("multi_leg", %{})
      |> TradingOptionsSim.Combo.config_errors(get_field(changeset, :direction))
      |> then(fn errors ->
        if errors == [] and not TradingOptionsSim.Combo.combo?(config),
          do: ["multi_leg must be a map with a structure"],
          else: errors
      end)
      |> Enum.reduce(changeset, &add_error(&2, :option_leg_config, &1))
      |> validate_combo_stop(config)
    else
      changeset
    end
  end

  # ComboMonitor checks stops on the combo's net price only, so an
  # underlying stop would never fire. "atr" carries the underlying's ATR
  # into premium by delta, and an at-the-money straddle's net delta is
  # about zero, which would put the stop on top of the entry.
  defp validate_combo_stop(changeset, config) do
    method = get_in(get_field(changeset, :params) || %{}, ["risk_controls", "method"])
    structure = get_in(config, ["multi_leg", "structure"])

    cond do
      method == "underlying_atr" ->
        add_error(changeset, :params, "risk_controls \"underlying_atr\" doesn't work on combos")

      method == "atr" and structure == "long_straddle" ->
        add_error(
          changeset,
          :params,
          "risk_controls \"atr\" doesn't work on a long_straddle (its net delta is near zero)"
        )

      true ->
        changeset
    end
  end

  defp validate_leg_config_field(changeset, config, key, allowed) do
    case Map.get(config, key) do
      nil ->
        changeset

      value ->
        if value in allowed do
          changeset
        else
          add_error(
            changeset,
            :option_leg_config,
            "#{key} must be one of #{Enum.join(allowed, ", ")}, got #{inspect(value)}"
          )
        end
    end
  end
end
