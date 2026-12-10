defmodule TradingOptionsSim.Sim.SignalUsage do
  @moduledoc """
  The `signal_usage_report` payload (schema_version 1) that trading_signal
  collects once a day for its `/signals/usage` page. The contract is
  trading_signal's `SIGNAL_USAGE.md`; trading_signal owns every
  attribution rule, this module only reports facts.

  One entry per non-deleted `StrategyVersion` (retired included), sorted by
  version id, with:

    * `signal_refs`: every `"signal"`/`"value_signal"` leaf in the entry and
      exit rules (`TradingCore.RuleEngine.signal_names/1`), deduplicated.
      Names here are already in the contract's forms (bare slug,
      `definition:<uuid>`); pseudo-signals (`regime_*_ordinal`, `run_*`) are
      left in, trading_signal ignores them.
    * `trades`: everything here is simulated, so it all goes under
      `"paper"`. One closed trade is one closed, entered `SimRun` that is
      not churn and has no `excluded_reason` (the same population every
      scored readout in this app uses). A run closed without ever entering
      (a roll or restart closing a flat run) held no position, so it is not
      a trade. Runs with a nil `realized_pnl_net` count only in
      `closed_without_pnl`.

  Currency: `SimRun` has no currency column. Every pool member trades US
  listed options (USD, or nil meaning the USD default), so all trades are
  reported under `"USD"`.

  Aggregated in one grouped SQL query; no run rows are loaded.
  """

  import Ecto.Query

  alias TradingCore.RuleEngine
  alias TradingOptionsSim.Repo
  alias TradingOptionsSim.Sim.{SimRun, StrategyVersion}

  @app "trading_options_sim"
  @schema_version 1
  @currency "USD"

  @doc "Builds the report map (string keys, JSON-ready)."
  @spec report() :: map()
  def report do
    trades = trades_by_version()

    strategies =
      from(v in StrategyVersion,
        join: s in assoc(v, :strategy),
        where: is_nil(v.deleted_at),
        order_by: v.id,
        select: %{
          id: v.id,
          strategy_id: v.strategy_id,
          strategy_name: s.name,
          version: v.version,
          lifecycle_stage: v.lifecycle_stage,
          activated_at: v.activated_at,
          deactivated_at: v.deactivated_at,
          rules: v.rules
        }
      )
      |> Repo.all()
      |> Enum.map(&entry(&1, Map.get(trades, &1.id)))

    %{
      "app" => @app,
      "schema_version" => @schema_version,
      "generated_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "strategies" => strategies
    }
  end

  defp entry(v, bucket) do
    %{
      "strategy_id" => v.strategy_id,
      "strategy_name" => v.strategy_name,
      "version_id" => v.id,
      "version" => to_string(v.version),
      "lifecycle_stage" => v.lifecycle_stage,
      "active" => active?(v),
      "signal_refs" => signal_refs(v.rules),
      "trades" => if(bucket, do: %{"paper" => %{@currency => bucket}}, else: %{}),
      "source_app" => nil,
      "source_version_id" => nil
    }
  end

  # Same rule as Sim.list_active_strategy_versions/0.
  defp active?(v) do
    not is_nil(v.activated_at) and is_nil(v.deactivated_at) and v.lifecycle_stage != "retired"
  end

  defp signal_refs(rules) when is_map(rules) do
    (RuleEngine.signal_names(rules["entry"]) ++ RuleEngine.signal_names(rules["exit"]))
    |> Enum.uniq()
  end

  defp signal_refs(_rules), do: []

  defp trades_by_version do
    from(r in SimRun,
      where:
        r.status == "closed" and not is_nil(r.entry_at) and not r.is_churn and
          is_nil(r.excluded_reason),
      group_by: r.strategy_version_id,
      select:
        {r.strategy_version_id,
         %{
           closed: filter(count(r.id), not is_nil(r.realized_pnl_net)),
           wins: filter(count(r.id), r.realized_pnl_net > 0),
           pnl_net: sum(r.realized_pnl_net),
           pnl_gross: filter(sum(r.realized_pnl), not is_nil(r.realized_pnl_net)),
           closed_without_pnl: filter(count(r.id), is_nil(r.realized_pnl_net))
         }}
    )
    |> Repo.all()
    |> Map.new(fn {id, b} ->
      {id,
       %{
         "closed" => b.closed,
         "wins" => b.wins,
         "pnl_net" => money(b.pnl_net),
         "pnl_gross" => money(b.pnl_gross),
         "closed_without_pnl" => b.closed_without_pnl
       }}
    end)
  end

  defp money(nil), do: "0"
  defp money(%Decimal{} = d), do: Decimal.to_string(d, :normal)
end
