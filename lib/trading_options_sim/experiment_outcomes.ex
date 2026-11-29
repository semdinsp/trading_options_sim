defmodule TradingOptionsSim.ExperimentOutcomes do
  @moduledoc """
  `TrackExperiment.Outcomes` adapter: where an experiment arm's results
  come from in this app.

  A countable run is the same population `Sim.StopSizing` scores: a
  closed `sim_runs` row with `realized_pnl_net`, a non-zero
  `risk_at_entry`, `entry_at` and `exit_at`, that is not churn and not
  excluded.

  `opts["compare_from"]` / `opts["until"]` (inclusive `Date`s, either
  may be nil) bound the query on the timestamp the spec dates sessions
  from (`entry_at` or `exit_at`), widened by a day on each side in UTC so
  no timezone's session date is cut off. The library then applies the
  exact window on its own session dates, so the adapter never has to
  agree with it on a timezone.

  Supported metrics: `"r"` on cost basis `"net"`
  (`realized_pnl_net / risk_at_entry`). `supports?/1` tells the library
  so, and `TrackExperiment.start/2` refuses any other spec; `runs/3`
  still raises on one as a backstop.
  """

  @behaviour TrackExperiment.Outcomes

  import Ecto.Query

  alias TradingOptionsSim.Repo
  alias TradingOptionsSim.Sim.{SimRun, StrategyVersion}

  @impl true
  def runs([], _spec, _opts), do: []

  def runs(version_ids, spec, opts) do
    value = value_fun!(spec)
    field = date_field(spec)

    SimRun
    |> where([r], r.strategy_version_id in ^version_ids and r.status == "closed")
    |> where([r], not is_nil(r.realized_pnl_net) and not is_nil(r.risk_at_entry))
    |> where([r], r.risk_at_entry != 0 and not is_nil(r.entry_at) and not is_nil(r.exit_at))
    |> where([r], not r.is_churn and is_nil(r.excluded_reason))
    |> bound_from(field, opts["compare_from"])
    |> bound_until(field, opts["until"])
    |> select([r], %{
      version_id: r.strategy_version_id,
      entry_at: r.entry_at,
      exit_at: r.exit_at,
      exit_reason: r.exit_reason,
      pnl: r.realized_pnl_net,
      risk: r.risk_at_entry
    })
    |> Repo.all()
    |> Enum.map(fn run ->
      run
      |> Map.put(:value, value.(run))
      |> Map.drop([:pnl, :risk])
    end)
  end

  @impl true
  def supports?(%{metric: "r", cost_basis: "net"}), do: :ok

  def supports?(%{metric: metric, cost_basis: basis}),
    do: {:error, unsupported(metric, basis)}

  @impl true
  def version_states([]), do: %{}

  def version_states(version_ids) do
    from(v in StrategyVersion,
      join: s in assoc(v, :strategy),
      where: v.id in ^version_ids,
      select: {v.id, s.name, v.lifecycle_stage, v.activated_at, v.deactivated_at, v.deleted_at}
    )
    |> Repo.all()
    |> Map.new(fn {id, name, stage, act, deact, deleted} ->
      {id,
       %{
         name: name,
         stage: stage,
         active?: not is_nil(act) and is_nil(deact),
         retired?: stage == "retired",
         deleted?: not is_nil(deleted)
       }}
    end)
  end

  # -- metric --------------------------------------------------------------

  defp value_fun!(%{metric: "r", cost_basis: "net"}),
    do: fn %{pnl: pnl, risk: risk} -> Decimal.to_float(Decimal.div(pnl, risk)) end

  defp value_fun!(%{metric: metric, cost_basis: basis}),
    do:
      raise(
        ArgumentError,
        "TradingOptionsSim.ExperimentOutcomes " <>
          unsupported(metric, basis) <>
          " (backstop: TrackExperiment.start/2 checks supports?/1 first)"
      )

  defp unsupported(metric, basis),
    do:
      "supports only metric \"r\" on cost_basis \"net\"; " <>
        "got metric #{inspect(metric)}, cost_basis #{inspect(basis)}"

  # -- window ----------------------------------------------------------------

  defp date_field(%{session_date_from: :exit}), do: :exit_at
  defp date_field(_spec), do: :entry_at

  defp bound_from(query, _field, nil), do: query

  defp bound_from(query, field, %Date{} = date) do
    at = DateTime.new!(Date.add(date, -1), ~T[00:00:00], "Etc/UTC")
    where(query, [r], field(r, ^field) >= ^at)
  end

  defp bound_until(query, _field, nil), do: query

  defp bound_until(query, field, %Date{} = date) do
    at = DateTime.new!(Date.add(date, 2), ~T[00:00:00], "Etc/UTC")
    where(query, [r], field(r, ^field) < ^at)
  end
end
