defmodule TradingOptionsSim.Sim.PromotionExport do
  @moduledoc """
  Everything trading_live needs to promote one strategy version, in one
  stable payload: `GET /api/v1/versions/:id/promotion_export`.

  Shape agreed with trading_live in its `OPTIONS_PROMOTION_PLAN.md`
  ("Cross-app contract"). **Changing a field is a contract change**: bump
  `schema_version` and tell trading_live, rather than editing in place.

  * `rules`, `params`, `option_leg_config`, `position_sizing` -- copied
    byte-for-byte into the live strategy.
  * `entry_delay_minutes` / `entry_delay_source` -- the EFFECTIVE entry
    delay after precedence (operator override, else
    `params["entry_delay_minutes"]`, else the app default) and which of
    `"override"`, `"version"`, `"default"` supplied it
    (`TradingOptionsSim.EntryDelay.effective/1`), for trading_live's
    `LiveStrategySettings.entry_delay_minutes`. Added 2026-10-08 as an
    ADDITIVE field without bumping `schema_version`: trading_live accepts
    only `schema_version: 1` and ignores keys it doesn't read, so a bump
    would have refused every promotion until it shipped its side.
  * `target_pool.members[].ib_conid` -- the UNDERLYING's conid when
    known, never an option's; the option contract is resolved daily.
  * `execution` -- `ContractMonitor.execution_defaults/0`, so live limit
    prices and expiry closes match how this simulator fills.
  * `snapshot_keys` -- `ContractMonitor.snapshot_keys/0`, the keys this
    app writes, so trading_live's capability check is driven by the
    source rather than a copied list.
  * `session_evidence` -- the version's per-session record, oldest first:
    `[%{"date", "n", "r_mid", "r_net", "r_touch"}]`, each R summed over
    that UTC exit date's closes. `r_mid` is before costs (mid-to-mid),
    `r_net` the published R (worked fills plus commission), `r_touch`
    every fill at the touch plus commission (`Sim.session_evidence/1`).
    Asked for by trading_live 2026-10-22 so a promotion carries its
    quarantine evidence. Additive, like `entry_delay_minutes`: no
    `schema_version` bump.
  * `content_hash` -- SHA-256 (lowercase hex) of the canonical JSON of
    `%{"option_leg_config", "params", "rules"}`: object keys sorted at
    every depth, no whitespace. Map ordering can't change it; any change
    to the three fields does. Lets trading_live spot a re-promotion of
    changed rules.

    **Compare the hashes this endpoint returns; don't recompute them.**
    The encoding is Jason's: raw UTF-8 and Jason's number format. That
    matches Python's `json.dumps(d, sort_keys=True, separators=(",", ":"))`
    only for ASCII strings and integers or plain decimals. Python escapes
    non-ASCII as backslash-u escapes and writes `1e-05` where Jason writes
    `1.0e-5`. The golden-value test pins the ASCII case, the one current
    rule trees use.

  **Refused (`{:error, {:not_promotable, reasons}}`, HTTP 422)** when the
  version's stop config would behave differently in trading_live:

    * no `params["risk_controls"]` -- this app then runs with no stop,
      while the live apps fall back to a 5%/10%-of-entry default, which
      on a premium is a very tight stop. Fork the version with an
      explicit `risk_controls` and promote the fork.
    * a `risk_controls` or `exit_strategy` this app can't run
      (`StrategyVersion.params_errors/1`).
    * an `"atr"` risk_controls method: trading_live has no ATR source
      for option stops yet, so it would run the 5%/10% default.
    * a multi-leg combo (`option_leg_config.multi_leg`) other than a
      `long_straddle`: credit spreads and iron condors need native IBKR
      combo orders, which trading_live can't send.
    * a `long_straddle` trading_live would refuse (`combo_reasons/1`,
      matching its `Straddles.check_export/1`): a direction other than
      `"long"`, a stop sized from delta (`"atr"`, `"underlying_atr"`,
      `"volatility_multiple"`), or a leg setting it doesn't use.

  Long straddles are exported since trading_live PR #472 (2026-12-28),
  which runs them on paper only. It warns that it ignores `exit_strategy`
  and that rules on `run_premium_daily_vol` never fire for a straddle.

  `params["max_hold_sessions"]` is exported unchanged: trading_live runs
  that time stop on option strategies since its PR #470 (2026-12-28), and
  like `StrategyVersion.params_errors/1` takes only a positive integer.

  Single-leg `"volatility_multiple"` versions are exported: both apps size them on
  `run_premium_daily_vol` from `TradingCore.Options.Derived` at the entry
  tick (trading_core #67; trading_live #275). The one known difference is
  the IV input: this app's pricer vs IBKR's market IV.
  """

  alias TradingOptionsSim.Combo
  alias TradingOptionsSim.ContractMonitor
  alias TradingOptionsSim.Repo
  alias TradingOptionsSim.Sim.StrategyVersion

  @schema_version 1

  @spec build(String.t()) ::
          {:ok, map()} | {:error, :not_found} | {:error, {:not_promotable, [String.t()]}}
  def build(version_id) do
    # A malformed id is "not found", not a cast crash (500).
    with {:ok, uuid} <- Ecto.UUID.cast(version_id),
         %StrategyVersion{} = version <- Repo.get(StrategyVersion, uuid) do
      case not_promotable_reasons(version.params) ++ combo_reasons(version) do
        [] ->
          {:ok,
           version |> Repo.preload([:strategy, target_pool: :target_pool_members]) |> to_payload()}

        reasons ->
          {:error, {:not_promotable, reasons}}
      end
    else
      _ -> {:error, :not_found}
    end
  end

  @doc "Why a version with these `params` can't be exported; see the moduledoc."
  @spec not_promotable_reasons(map() | nil) :: [String.t()]
  def not_promotable_reasons(params) do
    missing =
      if is_map(params) and Map.has_key?(params, "risk_controls"),
        do: [],
        else: [
          "params.risk_controls is missing: this version runs with no stop here, " <>
            "but live would apply its default; fork it with an explicit risk_controls"
        ]

    missing ++
      StrategyVersion.params_errors(params) ++
      atr_reasons(params)
  end

  # trading_live has no ATR source for option stops, and TradingCore
  # .RiskControls would run an unknown method on its 5%/10% default.
  defp atr_reasons(%{"risk_controls" => %{"method" => "atr"}}),
    do: [
      "risk_controls.method \"atr\": trading_live can't size option stops from ATR yet; " <>
        "promote a percent_of_entry fork instead (or volatility_multiple, single-leg only)"
    ]

  defp atr_reasons(_params), do: []

  # Stops sized from delta; a straddle's net delta is near zero. "atr" is
  # refused for every version by atr_reasons/1.
  @straddle_refused_stops ~w(underlying_atr volatility_multiple)

  @straddle_config_keys ~w(multi_leg expiry_selection dte_target strike_selection strike_offset right)

  @doc """
  Why trading_live would refuse a version's `multi_leg` config: empty for a
  single-leg version and for a `long_straddle` it can run.
  """
  @spec combo_reasons(map()) :: [String.t()]
  def combo_reasons(%{option_leg_config: config} = version) do
    cond do
      not Combo.combo?(config) ->
        []

      config["multi_leg"]["structure"] == "long_straddle" ->
        Combo.config_errors(config, version.direction) ++
          straddle_stop_reasons(version.params) ++ straddle_config_reasons(config)

      true ->
        [
          "option_leg_config.multi_leg: trading_live runs long_straddle only, not " <>
            inspect(config["multi_leg"]["structure"])
        ]
    end
  end

  defp straddle_stop_reasons(%{"risk_controls" => %{"method" => method}})
       when method in @straddle_refused_stops,
       do: [
         "risk_controls.method #{inspect(method)}: it is sized from delta, and a straddle's " <>
           "net delta is near zero; promote a percent_of_entry fork instead"
       ]

  defp straddle_stop_reasons(_params), do: []

  # Combo.config_errors/2 already refuses short_offset and width.
  defp straddle_config_reasons(config) do
    unused =
      for({key, value} <- config, key not in @straddle_config_keys, value != nil, do: key) ++
        for(key <- ~w(right strike_offset), config[key] not in [nil, 0, 0.0], do: key) ++
        for key <- Map.keys(config["multi_leg"]) -- ~w(structure short_offset width),
            do: "multi_leg.#{key}"

    strike_selection = config["strike_selection"]

    for(
      key <- unused,
      do: "option_leg_config.#{key} does not apply to a long_straddle in trading_live"
    ) ++
      if strike_selection in [nil, "atm_offset"],
        do: [],
        else: [
          "option_leg_config.strike_selection #{inspect(strike_selection)}: trading_live buys " <>
            "a straddle at the listed strike nearest spot"
        ]
  end

  defp to_payload(v) do
    %{
      "schema_version" => @schema_version,
      "strategy_version_id" => v.id,
      "strategy_id" => v.strategy_id,
      "strategy_name" => v.strategy && v.strategy.name,
      "version" => v.version,
      "lifecycle_stage" => v.lifecycle_stage,
      "rules" => v.rules,
      "position_sizing" => v.position_sizing,
      "params" => v.params,
      "direction" => v.direction,
      "option_leg_config" => v.option_leg_config,
      "trading_hours_policy" => v.trading_hours_policy,
      "overnight_hold" => v.overnight_hold,
      "entry_delay_minutes" => elem(TradingOptionsSim.EntryDelay.effective(v), 0),
      "entry_delay_source" =>
        v |> TradingOptionsSim.EntryDelay.effective() |> elem(1) |> to_string(),
      "lineage" => %{
        "parent_version_id" => v.parent_version_id,
        "generation" => v.generation,
        "source" => v.source
      },
      "target_pool" => target_pool(v.target_pool),
      "execution" =>
        Map.new(ContractMonitor.execution_defaults(), fn {k, val} -> {to_string(k), val} end),
      "snapshot_keys" => ContractMonitor.snapshot_keys(),
      "content_hash" => content_hash(v),
      "session_evidence" => session_evidence(v.id)
    }
  end

  # One row per UTC exit date, oldest first, with that session's summed R
  # before costs (mid), as simulated (net) and at the touch.
  defp session_evidence(version_id) do
    for e <- TradingOptionsSim.Sim.session_evidence(version_id) do
      %{
        "date" => Date.to_iso8601(e.date),
        "n" => e.n,
        "r_mid" => e.r_mid,
        "r_net" => e.r_net,
        "r_touch" => e.r_touch
      }
    end
  end

  defp target_pool(nil), do: nil

  defp target_pool(pool) do
    %{
      "id" => pool.id,
      "name" => pool.name,
      "members" =>
        pool.target_pool_members
        |> Enum.sort_by(& &1.symbol)
        |> Enum.map(fn m ->
          %{
            "symbol" => m.symbol,
            "exchange" => m.exchange,
            "currency" => m.currency,
            "ib_conid" => m.ib_conid
          }
        end)
    }
  end

  @doc "See the moduledoc. Public so the hash can be reproduced and tested."
  @spec content_hash(StrategyVersion.t() | map()) :: String.t()
  def content_hash(%{rules: rules, params: params, option_leg_config: leg}) do
    %{"option_leg_config" => leg || %{}, "params" => params || %{}, "rules" => rules || %{}}
    |> canonical()
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  # Maps become Jason.OrderedObject with keys sorted, recursively, so the
  # encoding is independent of map iteration order.
  defp canonical(%{} = map) when not is_struct(map) do
    map
    |> Enum.map(fn {k, v} -> {to_string(k), canonical(v)} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Jason.OrderedObject.new()
  end

  defp canonical(list) when is_list(list), do: Enum.map(list, &canonical/1)
  defp canonical(other), do: other
end
