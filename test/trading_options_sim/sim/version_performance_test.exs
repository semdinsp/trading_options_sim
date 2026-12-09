defmodule TradingOptionsSim.Sim.VersionPerformanceTest do
  use TradingOptionsSim.DataCase, async: true

  alias TradingOptionsSim.{Repo, Sim}
  alias TradingOptionsSim.Sim.VersionPerformance

  setup do
    {:ok, strategy} = Sim.create_strategy(%{name: "Perf #{System.unique_integer([:positive])}"})

    {:ok, version} =
      Sim.create_strategy_version(strategy, %{
        version: 1,
        position_sizing: %{"method" => "fixed_qty", "qty" => 1},
        rules: %{"entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 0}}
      })

    %{version: version}
  end

  defp closed_run(version, symbol, entry_at, pnl, risk, extra \\ []) do
    {:ok, run} =
      Sim.open_sim_run(version, %{
        symbol: symbol,
        expiry: "20271231",
        strike: Decimal.new("100.00"),
        right: "P",
        multiplier: 100,
        direction: "long"
      })

    run
    |> Ecto.Changeset.change(
      [
        status: "closed",
        entry_at: entry_at,
        entry_price: Decimal.new("5.00"),
        exit_at: DateTime.add(entry_at, 600, :second),
        exit_price: Decimal.new("5.00"),
        exit_reason: "rule_exit",
        realized_pnl: Decimal.new(pnl),
        realized_pnl_net: Decimal.new(pnl),
        risk_at_entry: risk && Decimal.new(risk)
      ] ++ extra
    )
    |> Repo.update!()
  end

  test "groups by New York entry date with running totals", %{version: v} do
    # 15:00 UTC and 23:30 UTC on 12-08 are both the 12-08 New York session
    # (23:30 UTC is 18:30 ET); 15:00 UTC on 12-09 is the next one.
    closed_run(v, "SPY", ~U[2026-12-08 15:00:00.000000Z], "50", "500")
    closed_run(v, "QQQ", ~U[2026-12-08 23:30:00.000000Z], "-20", "400")
    closed_run(v, "SPY", ~U[2026-12-09 15:00:00.000000Z], "100", "500")

    assert [d1, d2] = VersionPerformance.by_session(v.id)
    assert d1.date == ~D[2026-12-08]
    assert d1.trades == 2 and d1.wins == 1
    assert_in_delta d1.net_pnl, 30.0, 1.0e-9
    assert_in_delta d1.r, 0.1 - 0.05, 1.0e-9
    assert d2.date == ~D[2026-12-09]
    assert_in_delta d2.cum_pnl, 130.0, 1.0e-9
    assert_in_delta d2.cum_r, 0.25, 1.0e-9
  end

  test "per symbol E[R], best P&L first, skipping churn, excluded and open runs", %{version: v} do
    closed_run(v, "SPY", ~U[2026-12-08 15:00:00.000000Z], "50", "500")
    closed_run(v, "SPY", ~U[2026-12-09 15:00:00.000000Z], "-25", "500")
    closed_run(v, "QQQ", ~U[2026-12-08 16:00:00.000000Z], "-40", "400")
    # No risk: counts for trades and P&L, not for R.
    closed_run(v, "QQQ", ~U[2026-12-08 17:00:00.000000Z], "10", nil)
    closed_run(v, "SPY", ~U[2026-12-08 18:00:00.000000Z], "999", "500", is_churn: true)

    closed_run(v, "SPY", ~U[2026-12-08 19:00:00.000000Z], "999", "500",
      excluded_reason: "stale_ibkr_data"
    )

    assert [spy, qqq] = VersionPerformance.by_symbol(v.id)
    assert spy.symbol == "SPY" and spy.trades == 2 and spy.sessions == 2
    assert_in_delta spy.mean_r, (0.1 - 0.05) / 2, 1.0e-9
    assert_in_delta spy.win_rate, 0.5, 1.0e-9
    assert qqq.symbol == "QQQ" and qqq.trades == 2
    assert_in_delta qqq.net_pnl, -30.0, 1.0e-9
    assert_in_delta qqq.mean_r, -0.1, 1.0e-9
  end

  test "by regime at entry, and by symbol x regime; a missing label is unknown", %{version: v} do
    stressed = [context: %{"regime_label" => "stressed|down"}]
    calm = [context: %{"regime_label" => "calm|up"}]
    closed_run(v, "SPY", ~U[2026-12-08 15:00:00.000000Z], "50", "500", stressed)
    closed_run(v, "QQQ", ~U[2026-12-08 16:00:00.000000Z], "20", "400", stressed)
    closed_run(v, "SPY", ~U[2026-12-09 15:00:00.000000Z], "-30", "500", calm)
    closed_run(v, "SPY", ~U[2026-12-09 16:00:00.000000Z], "-5", "500", context: %{})

    assert [s, u, c] = VersionPerformance.by_regime(v.id)
    assert {s.regime, s.trades} == {"stressed|down", 2}
    assert_in_delta s.net_pnl, 70.0, 1.0e-9
    assert_in_delta s.mean_r, (0.1 + 0.05) / 2, 1.0e-9
    assert {u.regime, u.trades} == {"unknown", 1}
    assert {c.regime, c.trades} == {"calm|up", 1}

    assert [
             %{symbol: "QQQ", regime: "stressed|down", trades: 1},
             %{symbol: "SPY", regime: "stressed|down", trades: 1},
             %{symbol: "SPY", regime: "unknown", trades: 1},
             %{symbol: "SPY", regime: "calm|up", trades: 1}
           ] = VersionPerformance.by_symbol_regime(v.id)
  end

  test "a version with no closed runs has no rows", %{version: v} do
    assert VersionPerformance.by_session(v.id) == []
    assert VersionPerformance.by_symbol(v.id) == []
  end
end
