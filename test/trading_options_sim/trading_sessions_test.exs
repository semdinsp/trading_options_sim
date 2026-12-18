defmodule TradingOptionsSim.TradingSessionsTest do
  use ExUnit.Case, async: true

  alias TradingCore.MarketHours.Session
  alias TradingOptionsSim.TradingSessions

  @session %Session{
    name: "NYSE",
    timezone: "America/New_York",
    start_time: ~T[09:30:00],
    end_time: ~T[16:00:00]
  }

  # December 2026: Mon 14, Thu 24, Fri 18 and 25 (Christmas), Sat 19, Sun 20.
  defp et(date, time),
    do: DateTime.new!(date, time, "America/New_York") |> DateTime.shift_zone!("Etc/UTC")

  defp open?(policy, date, time, opts \\ []),
    do: TradingSessions.window_open?(policy, @session, et(date, time), opts)

  test "regular_hours is the exchange session" do
    assert open?("regular_hours", ~D[2026-12-14], ~T[10:00:00])
    refute open?("regular_hours", ~D[2026-12-14], ~T[17:00:00])
    refute open?("regular_hours", ~D[2026-12-14], ~T[08:00:00])
    refute open?("regular_hours", ~D[2026-12-19], ~T[12:00:00])
  end

  test "extended_23_5 runs Sunday 21:00 to Friday 20:00 with the overnight pause" do
    assert open?("extended_23_5", ~D[2026-12-14], ~T[05:00:00])
    assert open?("extended_23_5", ~D[2026-12-14], ~T[17:00:00])
    assert open?("extended_23_5", ~D[2026-12-14], ~T[22:00:00])
    assert open?("extended_23_5", ~D[2026-12-15], ~T[02:00:00])
    refute open?("extended_23_5", ~D[2026-12-15], ~T[03:55:00])
    assert open?("extended_23_5", ~D[2026-12-18], ~T[19:59:00])
    refute open?("extended_23_5", ~D[2026-12-18], ~T[20:00:00])
    refute open?("extended_23_5", ~D[2026-12-19], ~T[12:00:00])
    refute open?("extended_23_5", ~D[2026-12-20], ~T[20:30:00])
    assert open?("extended_23_5", ~D[2026-12-20], ~T[21:30:00])
  end

  test "extended_23_5 is closed when the trade date is a holiday" do
    refute open?("extended_23_5", ~D[2026-12-25], ~T[06:00:00])
    # After 20:00 on the 24th the trade date is Christmas.
    refute open?("extended_23_5", ~D[2026-12-24], ~T[21:00:00])
  end

  test "trading_24_7 adds the weekend and keeps the pause and holidays" do
    assert open?("trading_24_7", ~D[2026-12-19], ~T[12:00:00])
    assert open?("trading_24_7", ~D[2026-12-20], ~T[20:30:00])
    assert open?("trading_24_7", ~D[2026-12-18], ~T[20:00:00])
    refute open?("trading_24_7", ~D[2026-12-15], ~T[03:55:00])
    refute open?("trading_24_7", ~D[2026-12-25], ~T[12:00:00])
    # The weekend after Christmas trades for Monday the 28th.
    assert open?("trading_24_7", ~D[2026-12-26], ~T[12:00:00])
  end

  test "options and non-US sessions keep the regular session" do
    refute open?("trading_24_7", ~D[2026-12-14], ~T[17:00:00], option?: true)
    assert open?("trading_24_7", ~D[2026-12-14], ~T[10:00:00], option?: true)

    lse = %Session{
      @session
      | name: "LSE",
        market: "LSE",
        timezone: "Europe/London",
        start_time: ~T[08:00:00],
        end_time: ~T[16:30:00]
    }

    refute TradingSessions.window_open?("trading_24_7", lse, et(~D[2026-12-19], ~T[12:00:00]))
  end

  test "normalize/1 maps the old names and labels follow IBKR's ticket" do
    assert TradingSessions.normalize("regular_hours_only") == "regular_hours"
    assert TradingSessions.normalize("regular_and_extended") == "extended_23_5"
    assert TradingSessions.normalize("extended_only") == "regular_hours"
    assert TradingSessions.normalize("unrestricted") == "trading_24_7"
    assert TradingSessions.normalize("trading_24_7") == "trading_24_7"
    assert TradingSessions.normalize("bogus") == nil
    assert TradingSessions.normalize(nil) == nil

    assert Enum.map(TradingSessions.policies(), &TradingSessions.label/1) ==
             ["Regular Hours", "Extended (23/5)", "24/7 Trading"]
  end
end
