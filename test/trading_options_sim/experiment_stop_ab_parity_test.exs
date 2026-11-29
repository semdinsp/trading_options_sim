defmodule TradingOptionsSim.ExperimentStopAbParityTest do
  @moduledoc """
  Acceptance gate for the track_experiment integration: the generic
  readout (`TrackExperiment.preview/2` with the Stop-AB spec) must
  reproduce `Sim.StopSizing.stop_ab_report/1` to 1e-9.
  """
  use TradingOptionsSim.DataCase, async: false

  alias TradingOptionsSim.Repo
  alias TradingOptionsSim.Sim
  alias TradingOptionsSim.Sim.{SimRun, StopSizing}

  @tag_name "Stop-AB-2026-11-27"
  @eps 1.0e-9

  @spec_attrs %{
    metric: "r",
    cost_basis: "net",
    session_timezone: "America/New_York",
    session_date_from: :entry,
    session_aggregate: :sum,
    session_alignment: :all_arms,
    empty_session: :skip,
    level: :p90,
    distribution: :z,
    min_sessions: 10,
    decision_looks: []
  }

  defp arm_version(letter, desc) do
    {:ok, strategy} =
      Sim.create_strategy(%{name: "Parity Slope Put [Stop-AB #{letter}: #{desc}]"})

    {:ok, v} =
      Sim.create_strategy_version(strategy, %{
        version: 1,
        position_sizing: %{"method" => "fixed_qty", "qty" => 1}
      })

    Sim.add_tag_to_strategy_version_by_name(v, @tag_name)
    v
  end

  defp insert_run(version, attrs) do
    Repo.insert!(
      struct(
        SimRun,
        Map.merge(
          %{
            strategy_version_id: version.id,
            symbol: "SPY",
            expiry: "20270115",
            strike: Decimal.new("725.00"),
            right: "P",
            status: "closed",
            exit_reason: "rule_exit",
            is_churn: false
          },
          attrs
        )
      )
    )
  end

  # A run on NY session `day` entered at `hhmm` UTC with R = `r` on 500 at risk.
  defp run(version, day, r, opts \\ []) do
    entry_at = DateTime.new!(day, Keyword.get(opts, :at, ~T[15:00:00.000000]), "Etc/UTC")
    pnl = Decimal.from_float(r * 500)

    insert_run(version, %{
      entry_at: entry_at,
      exit_at: DateTime.add(entry_at, 900, :second),
      risk_at_entry: Decimal.new("500"),
      realized_pnl: pnl,
      realized_pnl_net: pnl,
      exit_reason: Keyword.get(opts, :reason, "rule_exit"),
      is_churn: Keyword.get(opts, :churn, false),
      excluded_reason: Keyword.get(opts, :excluded)
    })
  end

  defp register(arms, compare_from) do
    {:ok, exp} =
      TrackExperiment.create_experiment(%{
        slug: "stop-ab-parity-#{System.unique_integer([:positive])}-experiment",
        title: "Stop-AB parity",
        kind: "paired_ab",
        hypothesis: "parity",
        compare_from: compare_from,
        analysis_spec: @spec_attrs,
        arms:
          for {letter, v} <- arms do
            if letter == "A",
              do: %{label: "A", role: "control", strategy_version_id: v.id},
              else: %{label: letter, role: "treatment", control: "A", strategy_version_id: v.id}
          end
      })

    exp
  end

  defp close?(nil, nil), do: true
  defp close?(a, b) when is_number(a) and is_number(b), do: abs(a - b) <= @eps
  defp close?(_, _), do: false

  # Returns the parity rows; asserts every field agrees.
  defp assert_parity(exp, compare_from, until) do
    {:ok, legacy} = StopSizing.stop_ab_report(since: compare_from)
    {:ok, report} = TrackExperiment.preview(exp, until: until)

    arms = Map.new(report.arms, &{&1.label, &1})
    pairs = Map.new(report.pairs, &{arms_label(report, &1), &1})

    for row <- legacy.arms do
      arm = Map.fetch!(arms, row.arm)
      assert arm.sessions == row.n_common_sessions, "#{row.arm} sessions"
      assert close?(arm.mean_session, row.mean_session_r), "#{row.arm} mean"
      assert close?(arm.lcb, row.lcb90_session), "#{row.arm} lcb"

      if row.arm != "A" do
        pair = Map.fetch!(pairs, row.arm)
        assert pair.common_sessions == row.n_common_sessions, "#{row.arm} common"

        assert close?(pair.paired && pair.paired.mean, row.paired_vs_a_mean),
               "#{row.arm} paired mean"

        assert close?(pair.paired && pair.paired.lcb, row.paired_vs_a_lcb90),
               "#{row.arm} paired lcb"

        assert pair.decision != :insufficient == legacy.ready, "#{row.arm} ready"
      end
    end

    assert report.ready == legacy.ready
    {legacy, report}
  end

  defp arms_label(report, pair),
    do: Enum.find(report.arms, &(&1.id == pair.treatment_arm_id)).label

  test "seeded arms: preview matches stop_ab_report on every compared field" do
    arms =
      for {l, d} <- [{"A", "Control"}, {"B", "Cat"}, {"C", "Und"}, {"D", "NoTP"}],
          into: %{},
          do: {l, arm_version(l, d)}

    days = for i <- 0..13, do: Date.add(~D[2026-11-30], i)
    from = hd(days)

    for {d, i} <- Enum.with_index(days) do
      x = :math.sin(i + 1)
      run(arms["A"], d, 0.05 * x)
      run(arms["A"], d, -0.02, at: ~T[18:30:00.000000])
      run(arms["B"], d, 0.07 * x - 0.01)
      run(arms["C"], d, 0.04 * :math.cos(i))

      # D skips one session: under :all_arms it drops out for everyone.
      if i != 5, do: run(arms["D"], d, 0.06 * x + 0.003 * i)
    end

    # Not countable in either readout.
    run(arms["B"], Enum.at(days, 2), 9.0, churn: true)
    run(arms["C"], Enum.at(days, 3), -9.0, excluded: "stale_ibkr_data")
    # Before the window, and a session only B traded.
    run(arms["A"], Date.add(from, -3), 4.0)
    run(arms["B"], Date.add(from, 30), 5.0)
    # A late-evening UTC entry (still the same NY date).
    run(arms["C"], Enum.at(days, 4), 0.01, at: ~T[23:30:00.000000])

    exp = register(arms, from)
    {legacy, report} = assert_parity(exp, from, Date.add(from, 40))

    assert legacy.n_common_sessions == 13
    assert legacy.ready
    assert report.ready
  end

  test "below 10 common sessions both say not ready" do
    arms = for {l, d} <- [{"A", "Control"}, {"B", "Cat"}], into: %{}, do: {l, arm_version(l, d)}
    from = ~D[2026-11-30]

    for i <- 0..3 do
      d = Date.add(from, i)
      run(arms["A"], d, 0.01 * i)
      run(arms["B"], d, 0.02 * i - 0.01)
    end

    exp = register(arms, from)
    {legacy, report} = assert_parity(exp, from, Date.add(from, 10))
    refute legacy.ready
    refute report.ready
  end

  test "dev data dump (2026-11-27): preview matches stop_ab_report" do
    data =
      "test/fixtures/stop_ab_2026_11_27_dev_runs.json"
      |> File.read!()
      |> Jason.decode!()

    arms =
      for arm <- data["arms"], into: %{} do
        v = arm_version(arm["label"], "dev")

        for r <- arm["runs"] do
          {:ok, entry_at, _} = DateTime.from_iso8601(r["entry_at"])
          {:ok, exit_at, _} = DateTime.from_iso8601(r["exit_at"])

          insert_run(v, %{
            entry_at: entry_at,
            exit_at: exit_at,
            risk_at_entry: Decimal.new(r["risk"]),
            realized_pnl: Decimal.new(r["pnl"]),
            realized_pnl_net: Decimal.new(r["pnl"]),
            exit_reason: r["exit_reason"],
            is_churn: r["is_churn"],
            excluded_reason: r["excluded_reason"]
          })
        end

        {arm["label"], v}
      end

    from = ~D[2026-11-27]
    exp = register(arms, from)
    {legacy, _report} = assert_parity(exp, from, ~D[2026-11-29])
    assert legacy.n_common_sessions == 1
  end
end
