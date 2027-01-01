defmodule TradingOptionsSim.ExchangeSessionCacheTest do
  use TradingOptionsSim.DataCase, async: true

  alias TradingOptionsSim.ExchangeSessionCache
  alias TradingOptionsSim.Sim.{ExchangeSession, ExchangeTradingHours}

  defp exchange_fixture do
    exchange = "CACHE_TEST_#{System.unique_integer([:positive])}"

    {:ok, hours} =
      %ExchangeTradingHours{}
      |> ExchangeTradingHours.changeset(%{
        name: exchange,
        timezone: "America/New_York",
        start_time: ~T[09:30:00],
        end_time: ~T[16:00:00],
        days_of_week: [1, 2, 3, 4, 5]
      })
      |> Repo.insert()

    {:ok, _session} =
      %ExchangeSession{}
      |> ExchangeSession.changeset(%{exchange: exchange, exchange_trading_hours_id: hours.id})
      |> Repo.insert()

    exchange
  end

  test "returns a Session struct for a mapped exchange" do
    exchange = exchange_fixture()

    assert %TradingCore.MarketHours.Session{timezone: "America/New_York"} =
             ExchangeSessionCache.fetch(exchange)
  end

  test "returns nil for an unmapped exchange" do
    assert ExchangeSessionCache.fetch("NEVER_MAPPED") == nil
  end

  test "a session on the default US market closes on a holiday and at an early close" do
    exchange = "TEST_US_#{System.unique_integer([:positive])}"

    {:ok, hours} =
      %ExchangeTradingHours{}
      |> ExchangeTradingHours.changeset(%{
        name: exchange,
        timezone: "America/New_York",
        start_time: ~T[09:30:00],
        end_time: ~T[16:00:00],
        days_of_week: [1, 2, 3, 4, 5]
      })
      |> Repo.insert()

    {:ok, _} =
      %ExchangeSession{}
      |> ExchangeSession.changeset(%{exchange: exchange, exchange_trading_hours_id: hours.id})
      |> Repo.insert()

    session = ExchangeSessionCache.fetch(exchange)

    # New Year's Day 2027 is a Friday; the next session is Monday the 4th.
    refute TradingCore.MarketHours.open?(session, ~U[2027-01-01 18:00:00Z])
    assert TradingCore.MarketHours.open?(session, ~U[2027-01-04 18:00:00Z])

    # The Friday after Thanksgiving closes at 13:00 ET.
    assert TradingCore.MarketHours.open?(session, ~U[2027-11-26 17:59:00Z])
    refute TradingCore.MarketHours.open?(session, ~U[2027-11-26 18:01:00Z])
  end

  # :exchange_session_cache_enabled is false in :test (config/test.exs)
  # — fetch/1 always queries the DB directly, so a row created after a
  # previous fetch is seen immediately, with no cache to refresh.
  test "sees a freshly-inserted row immediately (cache bypassed in :test)" do
    assert ExchangeSessionCache.fetch("NOT_YET_MAPPED") == nil

    exchange_id = "NOT_YET_MAPPED"

    {:ok, hours} =
      %ExchangeTradingHours{}
      |> ExchangeTradingHours.changeset(%{
        name: "CACHE_TEST_late_#{System.unique_integer([:positive])}",
        timezone: "Etc/UTC",
        start_time: ~T[00:00:00],
        end_time: ~T[23:59:59],
        days_of_week: [1, 2, 3, 4, 5]
      })
      |> Repo.insert()

    {:ok, _session} =
      %ExchangeSession{}
      |> ExchangeSession.changeset(%{
        exchange: exchange_id,
        exchange_trading_hours_id: hours.id
      })
      |> Repo.insert()

    assert %TradingCore.MarketHours.Session{} = ExchangeSessionCache.fetch(exchange_id)
  end

  test "close_before_minutes reads the DB when the cache is disabled (:test)" do
    exchange = exchange_fixture()
    assert ExchangeSessionCache.fetch_close_before_minutes(exchange) == 11
    assert ExchangeSessionCache.fetch_close_before_minutes("NEVER_MAPPED") == nil
  end
end

defmodule TradingOptionsSim.ExchangeSessionCacheEnabledTest do
  # async: false -- flips the global :exchange_session_cache_enabled flag
  # and refreshes the app's singleton cache.
  use TradingOptionsSim.DataCase, async: false

  alias TradingOptionsSim.ExchangeSessionCache
  alias TradingOptionsSim.Sim.{ExchangeSession, ExchangeTradingHours}

  setup do
    Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), Process.whereis(ExchangeSessionCache))
    Application.put_env(:trading_options_sim, :exchange_session_cache_enabled, true)

    on_exit(fn ->
      Application.put_env(:trading_options_sim, :exchange_session_cache_enabled, false)
    end)
  end

  # The per-tick EodCloser.in_close_window?/2 path: once cached, an edit
  # in the DB isn't read until the next refresh, i.e. no per-call query.
  test "close_before_minutes is served from the cache until the next refresh" do
    exchange = "CACHE_CB_#{System.unique_integer([:positive])}"

    {:ok, hours} =
      %ExchangeTradingHours{}
      |> ExchangeTradingHours.changeset(%{
        name: exchange,
        timezone: "America/New_York",
        start_time: ~T[09:30:00],
        end_time: ~T[16:00:00],
        days_of_week: [1, 2, 3, 4, 5],
        close_before_minutes: 15
      })
      |> Repo.insert()

    {:ok, _} =
      %ExchangeSession{}
      |> ExchangeSession.changeset(%{exchange: exchange, exchange_trading_hours_id: hours.id})
      |> Repo.insert()

    :ok = ExchangeSessionCache.refresh_now()
    assert ExchangeSessionCache.fetch_close_before_minutes(exchange) == 15
    assert %TradingCore.MarketHours.Session{} = ExchangeSessionCache.fetch(exchange)

    hours |> Ecto.Changeset.change(close_before_minutes: 20) |> Repo.update!()
    assert ExchangeSessionCache.fetch_close_before_minutes(exchange) == 15

    :ok = ExchangeSessionCache.refresh_now()
    assert ExchangeSessionCache.fetch_close_before_minutes(exchange) == 20
    assert ExchangeSessionCache.fetch_close_before_minutes("NEVER_MAPPED") == nil
  end
end
