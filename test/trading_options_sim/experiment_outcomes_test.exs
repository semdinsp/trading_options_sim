defmodule TradingOptionsSim.ExperimentOutcomesTest do
  use TradingOptionsSim.DataCase, async: true

  alias TradingOptionsSim.{ExperimentOutcomes, Repo, Sim}
  alias TradingOptionsSim.Sim.SimRun
  alias TrackExperiment.Schemas.AnalysisSpec

  @spec_r %AnalysisSpec{metric: "r", cost_basis: "net"}

  defp version(name \\ nil) do
    {:ok, s} =
      Sim.create_strategy(%{name: name || "Outcomes #{System.unique_integer([:positive])}"})

    {:ok, v} =
      Sim.create_strategy_version(s, %{
        version: 1,
        position_sizing: %{"method" => "fixed_qty", "qty" => 1}
      })

    v
  end

  defp run(v, entry_at, attrs \\ %{}) do
    Repo.insert!(
      struct(
        SimRun,
        Map.merge(
          %{
            strategy_version_id: v.id,
            symbol: "SPY",
            expiry: "20270115",
            strike: Decimal.new("700"),
            right: "P",
            status: "closed",
            entry_at: entry_at,
            exit_at: DateTime.add(entry_at, 600, :second),
            risk_at_entry: Decimal.new("400"),
            realized_pnl_net: Decimal.new("100"),
            exit_reason: "rule_exit"
          },
          attrs
        )
      )
    )
  end

  test "runs/3 returns countable closed runs with value = net pnl / risk" do
    v = version()
    run(v, ~U[2026-12-01 15:00:00.000000Z])
    run(v, ~U[2026-12-01 16:00:00.000000Z], %{is_churn: true})
    run(v, ~U[2026-12-01 16:10:00.000000Z], %{excluded_reason: "stale_ibkr_data"})
    run(v, ~U[2026-12-01 16:20:00.000000Z], %{status: "open", exit_at: nil})
    run(v, ~U[2026-12-01 16:30:00.000000Z], %{risk_at_entry: Decimal.new("0")})
    run(v, ~U[2026-12-01 16:40:00.000000Z], %{realized_pnl_net: nil})

    assert [r] = ExperimentOutcomes.runs([v.id], @spec_r, %{})
    assert r.version_id == v.id
    assert r.value == 0.25
    assert r.exit_reason == "rule_exit"
    assert r.entry_at == ~U[2026-12-01 15:00:00.000000Z]
    assert r.exit_at == ~U[2026-12-01 15:10:00.000000Z]
  end

  test "runs/3 bounds on compare_from/until without cutting a session edge" do
    v = version()
    # 01:00 UTC on 12-02 is still the 12-01 New York session.
    run(v, ~U[2026-12-02 01:00:00.000000Z])
    run(v, ~U[2026-11-20 15:00:00.000000Z])
    run(v, ~U[2026-12-20 15:00:00.000000Z])

    runs =
      ExperimentOutcomes.runs([v.id], @spec_r, %{
        "compare_from" => ~D[2026-12-01],
        "until" => ~D[2026-12-01]
      })

    assert [%{entry_at: ~U[2026-12-02 01:00:00.000000Z]}] = runs
  end

  test "runs/3 bounds on exit_at when the spec dates sessions by exit" do
    v = version()
    # Entered long before the window, exited inside it.
    run(v, ~U[2026-11-20 15:00:00.000000Z], %{exit_at: ~U[2026-12-01 15:00:00.000000Z]})
    # Entered inside the window, exited long after it.
    run(v, ~U[2026-12-01 15:00:00.000000Z], %{exit_at: ~U[2026-12-20 15:00:00.000000Z]})

    spec = %AnalysisSpec{metric: "r", cost_basis: "net", session_date_from: :exit}

    assert [%{exit_at: ~U[2026-12-01 15:00:00.000000Z]}] =
             ExperimentOutcomes.runs([v.id], spec, %{
               "compare_from" => ~D[2026-12-01],
               "until" => ~D[2026-12-01]
             })
  end

  test "runs/3 raises on an unsupported metric or cost basis" do
    v = version()

    assert_raise ArgumentError, ~r/supports only metric "r"/, fn ->
      ExperimentOutcomes.runs([v.id], %AnalysisSpec{metric: "pnl", cost_basis: "net"}, %{})
    end

    assert_raise ArgumentError, ~r/cost_basis/, fn ->
      ExperimentOutcomes.runs([v.id], %AnalysisSpec{metric: "r", cost_basis: "mid"}, %{})
    end
  end

  test "version_states/1 reports name, stage and flags" do
    v = version("States Strategy")

    {:ok, v} =
      v |> Ecto.Changeset.change(activated_at: DateTime.utc_now(:second)) |> Repo.update()

    gone = version()

    {:ok, _} =
      gone
      |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second), lifecycle_stage: "retired")
      |> Repo.update()

    states = ExperimentOutcomes.version_states([v.id, gone.id])

    assert states[v.id] == %{
             name: "States Strategy",
             stage: "discovery",
             active?: true,
             retired?: false,
             deleted?: false
           }

    assert %{active?: false, retired?: true, deleted?: true} = states[gone.id]
    assert ExperimentOutcomes.version_states([]) == %{}
  end
end
