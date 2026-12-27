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
    * `params["max_hold_sessions"]`: trading_live has that time stop for
      set strategies only, so an option strategy would drop it silently.
    * a multi-leg combo (`option_leg_config.multi_leg`): trading_live
      executes single-leg options only.

  `"volatility_multiple"` versions are exported: both apps size them on
  `run_premium_daily_vol` from `TradingCore.Options.Derived` at the entry
  tick (trading_core #67; trading_live #275). The one known difference is
  the IV input: this app's pricer vs IBKR's market IV.
  """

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
      case not_promotable_reasons(version.params) ++ combo_reasons(version.option_leg_config) do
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
      atr_reasons(params) ++ max_hold_reasons(params)
  end

  # trading_live has no ATR source for option stops, and TradingCore
  # .RiskControls would run an unknown method on its 5%/10% default.
  defp atr_reasons(%{"risk_controls" => %{"method" => "atr"}}),
    do: [
      "risk_controls.method \"atr\": trading_live can't size option stops from ATR yet; " <>
        "promote a percent_of_entry or volatility_multiple fork instead"
    ]

  defp atr_reasons(_params), do: []

  defp max_hold_reasons(params) do
    if TradingOptionsSim.HoldLimit.max_sessions(%{params: params}),
      do: [
        "max_hold_sessions: trading_live has no time stop for option strategies yet, " <>
          "so it would hold past the limit this version was tested with"
      ],
      else: []
  end

  # trading_live executes single-leg options only (no comboLegs in
  # tws_api), so a combo would arrive there as a malformed single leg.
  defp combo_reasons(leg_config) do
    if TradingOptionsSim.Combo.combo?(leg_config),
      do: ["option_leg_config.multi_leg: trading_live can't execute multi-leg combos yet"],
      else: []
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
