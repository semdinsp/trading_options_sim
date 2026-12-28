defmodule TradingOptionsSim.HoldLimitTest do
  use ExUnit.Case, async: true

  alias TradingCore.MarketHours
  alias TradingOptionsSim.HoldLimit
  alias TradingOptionsSim.Sim.StrategyVersion

  describe "TradingCore.MarketHours.sessions_held/2, which the time stop counts by" do
    # Thursday 2026-12-24 10:00 ET; Friday the 25th is a holiday.
    @entered ~U[2026-12-24 15:00:00Z]

    test "counts US sessions whose open has passed, skipping weekends and holidays" do
      assert MarketHours.sessions_held(@entered, ~U[2026-12-24 20:59:00Z]) == 0
      assert MarketHours.sessions_held(@entered, ~U[2026-12-25 18:00:00Z]) == 0
      assert MarketHours.sessions_held(@entered, ~U[2026-12-28 14:29:00Z]) == 0
      assert MarketHours.sessions_held(@entered, ~U[2026-12-28 14:30:00Z]) == 1
      assert MarketHours.sessions_held(@entered, ~U[2026-12-29 14:30:00Z]) == 2
    end
  end

  describe "reached?/2" do
    defp state(params, overrides \\ %{}) do
      Map.merge(
        %{position_open?: true, entered_at: @entered, strategy_version: %{params: params}},
        overrides
      )
    end

    test "only from the limit on" do
      params = %{"max_hold_sessions" => 2}
      refute HoldLimit.reached?(state(params), ~U[2026-12-28 20:00:00Z])
      assert HoldLimit.reached?(state(params), ~U[2026-12-29 14:30:00Z])
    end

    test "never without a valid limit, a position or an entry time" do
      later = ~U[2027-06-01 15:00:00Z]
      refute HoldLimit.reached?(state(%{}), later)
      refute HoldLimit.reached?(state(%{"max_hold_sessions" => 0}), later)
      refute HoldLimit.reached?(state(%{"max_hold_sessions" => "2"}), later)

      params = %{"max_hold_sessions" => 2}
      refute HoldLimit.reached?(state(params, %{position_open?: false}), later)
      refute HoldLimit.reached?(state(params, %{entered_at: nil}), later)
    end
  end

  test "params validation and promotion" do
    assert StrategyVersion.params_errors(%{"max_hold_sessions" => 10}) == []

    for bad <- [0, -1, 1.5, "10"] do
      assert ["max_hold_sessions" <> _] =
               StrategyVersion.params_errors(%{"max_hold_sessions" => bad})
    end

    params = %{
      "risk_controls" => %{
        "method" => "percent_of_entry",
        "stop_loss_percent" => 30,
        "take_profit_percent" => 60
      }
    }

    alias TradingOptionsSim.Sim.PromotionExport
    assert PromotionExport.not_promotable_reasons(params) == []

    assert PromotionExport.not_promotable_reasons(Map.put(params, "max_hold_sessions", 10)) == []

    for bad <- [0, "10"] do
      assert ["max_hold_sessions" <> _] =
               PromotionExport.not_promotable_reasons(Map.put(params, "max_hold_sessions", bad))
    end
  end
end
