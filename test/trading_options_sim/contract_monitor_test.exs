defmodule TradingOptionsSim.ContractMonitorTest do
  use TradingOptionsSim.DataCase, async: false

  import ExUnit.CaptureLog

  alias TradingOptionsSim.ContractMonitor
  alias TradingOptionsSim.Sim
  alias TradingOptionsSim.SignalBus.Test, as: SignalBusTest

  # async: false — every monitor in this test subscribes to the same
  # real TradingOptionsSim.PubSub server; broadcasting a price for
  # "AAPL" from one test could otherwise reach a monitor left running
  # from a concurrently-running test using the same symbol.

  defp version_fixture(rules, params \\ %{}) do
    {:ok, strategy} = Sim.create_strategy(%{name: "Test Strategy"})

    {:ok, version} =
      Sim.create_strategy_version(strategy, %{
        version: 1,
        position_sizing: %{"method" => "fixed_qty", "qty" => 1},
        rules: rules,
        params: params
      })

    version
  end

  # Far-dated expiry so days_to_expiry/1 never hits the force-close path
  # during a normal test run.
  defp contract_key(symbol) do
    {symbol, "20271231", Decimal.new("150.00"), "C"}
  end

  # An always-open session (every day of the week, 00:00-23:59) so
  # session_open?/1 never blocks a fill on wall-clock timing during a
  # test run — every existing entry/exit test in this file predates
  # exchange-hours gating and asserts on rule-triggered transitions
  # firing immediately, which this fixture preserves. A test that
  # specifically wants to exercise the closed-session path builds its
  # own narrower session instead (see "exchange hours" describe block).
  defp always_open_exchange_fixture do
    exchange = "TEST_ALWAYS_OPEN_#{System.unique_integer([:positive])}"

    {:ok, hours} =
      %TradingOptionsSim.Sim.ExchangeTradingHours{}
      |> TradingOptionsSim.Sim.ExchangeTradingHours.changeset(%{
        name: exchange,
        timezone: "Etc/UTC",
        start_time: ~T[00:00:00],
        end_time: ~T[23:59:59],
        enabled: true,
        days_of_week: [1, 2, 3, 4, 5, 6, 7],
        # Not "US_EQUITIES" (the default): that market's holiday calendar
        # would close this session whenever the suite runs on a holiday.
        market: "TEST",
        # The default of 11 would block entries from 23:49 UTC.
        close_before_minutes: 0
      })
      |> TradingOptionsSim.Repo.insert()

    {:ok, _session} =
      %TradingOptionsSim.Sim.ExchangeSession{}
      |> TradingOptionsSim.Sim.ExchangeSession.changeset(%{
        exchange: exchange,
        exchange_trading_hours_id: hours.id
      })
      |> TradingOptionsSim.Repo.insert()

    exchange
  end

  defp start_monitor(version, contract_key, opts \\ []) do
    {symbol, expiry, strike, right} = contract_key

    {:ok, run} =
      Sim.open_sim_run(version, %{
        symbol: symbol,
        expiry: expiry,
        strike: strike,
        right: right,
        multiplier: 100,
        direction: Keyword.get(opts, :direction, "long")
      })

    start_opts =
      Keyword.merge(
        [
          sim_run_id: run.id,
          contract_key: contract_key,
          strategy_version: version,
          direction: Keyword.get(opts, :direction, "long"),
          quantity: 1,
          exchange: always_open_exchange_fixture()
        ],
        opts
      )

    # Unique child id per monitor: start_supervised/1 defaults the id to
    # the module, so a test starting more than one ContractMonitor would
    # otherwise collide with {:already_started, pid}.
    child_spec = %{
      id: {ContractMonitor, System.unique_integer([:positive])},
      start: {ContractMonitor, :start_link, [start_opts]},
      restart: :transient
    }

    {:ok, pid} = start_supervised(child_spec)
    {pid, run}
  end

  defp broadcast_underlying_price(symbol, last) do
    message =
      %{type: :price, symbol: symbol, source: :ibkr, data: %{last: last}}
      |> Map.put(:__struct__, TradingHub.Message)

    Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:#{symbol}", message)
  end

  # Deterministic replacement for `Process.sleep/1` after a broadcast.
  #
  # PubSub delivery is asynchronous, so a test that broadcasts and then
  # sleeps is betting that the monitor finishes its work inside the
  # chosen interval. At 50ms that bet is usually safe and occasionally
  # not: under full-suite load these tests failed roughly one run in
  # three, a DIFFERENT test each time across four files, which reads
  # like cross-test interference but is really 55 independent races.
  #
  # A GenServer.call cannot be served until every message already in the
  # monitor's mailbox has been handled, so this returns exactly when the
  # broadcast has been processed -- no sooner, and no arbitrary wait
  # afterwards. Slow machines get correctness, fast ones get speed.
  defp sync(pid) when is_pid(pid) do
    _ = ContractMonitor.snapshot(pid)
    :ok
  end

  # For the handful of tests that broadcast before they hold a pid, or
  # whose monitor may have stopped: resolve through the registry, and
  # fall back to a short sleep only when there is genuinely nothing to
  # synchronise against.
  defp sync(symbol) when is_binary(symbol) do
    case Registry.select(
           TradingOptionsSim.MonitorRegistry,
           [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}]
         )
         |> Enum.find(fn {key, _pid} -> match?({_, {^symbol, _, _, _}}, key) end) do
      {_key, pid} -> sync(pid)
      nil -> Process.sleep(50)
    end
  end

  describe "registry_key/2 and whereis/2" do
    test "a started monitor can be looked up via whereis/2" do
      version = version_fixture(%{})
      key = contract_key("REGKEY1")
      {pid, _run} = start_monitor(version, key)

      assert ContractMonitor.whereis(version.id, key) == pid
    end
  end

  describe "entry rule transition" do
    test "opens a position and records an entry fill when the entry rule is satisfied" do
      # Entry rule: enter whenever the underlying price is above 100 —
      # trivially satisfied by any positive tick, so the first price
      # broadcast should trigger entry.
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      symbol = "ENTRYTEST1"
      key = contract_key(symbol)
      {pid, run} = start_monitor(version, key)

      broadcast_underlying_price(symbol, 150.0)

      # Give the async handle_info a moment to process and write.
      Process.sleep(50)

      snapshot = ContractMonitor.snapshot(pid)
      assert snapshot.position_open? == true

      fills = Sim.list_sim_fills(run)
      assert length(fills) == 1
      assert hd(fills).kind == "entry"
    end

    test "does not enter when the entry rule is not satisfied" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 1000}
        })

      symbol = "ENTRYTEST2"
      key = contract_key(symbol)
      {pid, run} = start_monitor(version, key)

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      snapshot = ContractMonitor.snapshot(pid)
      assert snapshot.position_open? == false
      assert Sim.list_sim_fills(run) == []
    end
  end

  describe "Polygon underlying features (run_poly_*)" do
    defp polygon_quote(symbol, bid_size, ask_size) do
      :ok = TradingOptionsSim.PolygonRelay.watch(symbol)

      msg =
        %{
          type: :price,
          source: :polygon,
          symbol: symbol,
          data: %{
            bid: Decimal.new("149.99"),
            ask: Decimal.new("150.01"),
            bid_size: bid_size && Decimal.new(bid_size),
            ask_size: ask_size && Decimal.new(ask_size)
          },
          metadata: %{source: "polygon.io", data_type: :ws_quote}
        }
        |> Map.put(:__struct__, TradingHub.Message)

      Phoenix.PubSub.broadcast(
        TradingHub.PubSub,
        TradingContract.Topics.prices_polygon(symbol),
        msg
      )

      # Drain the relay so the ETS write has landed.
      _ = TradingOptionsSim.PolygonRelay.watching()
    end

    defp imbalance_rule do
      %{"entry" => %{"signal" => "run_poly_imbalance", "op" => "gt", "value" => 0.3}}
    end

    test "an entry rule on a Polygon feature fires on the next underlying tick" do
      symbol = "POLYMON1"
      {pid, run} = start_monitor(version_fixture(imbalance_rule()), contract_key(symbol))

      polygon_quote(symbol, "400", "100")
      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open? == true
      [fill] = Sim.list_sim_fills(run)
      assert_in_delta fill.pricing_snapshot["run_poly_imbalance"], 0.6, 1.0e-9
    end

    test "does not enter when the Polygon feature is below threshold" do
      symbol = "POLYMON2"
      {pid, run} = start_monitor(version_fixture(imbalance_rule()), contract_key(symbol))

      polygon_quote(symbol, "100", "100")
      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      refute ContractMonitor.snapshot(pid).position_open?
      assert Sim.list_sim_fills(run) == []
    end

    # Unknown sizes must fail closed, not read as a 0.0 imbalance.
    test "does not enter when the quote carries no sizes" do
      symbol = "POLYMON3"

      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_poly_imbalance", "op" => "lt", "value" => 0.3}
        })

      {pid, run} = start_monitor(version, contract_key(symbol))

      polygon_quote(symbol, nil, nil)
      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      refute ContractMonitor.snapshot(pid).position_open?
      assert Sim.list_sim_fills(run) == []
    end
  end

  describe "exit rule transition" do
    test "closes an open position and records an exit fill when the exit rule is satisfied" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
          "exit" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 140}
        })

      symbol = "EXITTEST1"
      key = contract_key(symbol)
      {pid, run} = start_monitor(version, key)

      # First tick enters (satisfies entry, not yet exit).
      broadcast_underlying_price(symbol, 130.0)
      sync(pid)
      assert ContractMonitor.snapshot(pid).position_open? == true

      # Second tick satisfies exit.
      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      snapshot = ContractMonitor.snapshot(pid)
      assert snapshot.position_open? == false

      fills = Sim.list_sim_fills(run)
      assert length(fills) == 2
      assert Enum.map(fills, & &1.kind) == ["entry", "exit"]

      closed_run = Sim.get_sim_run!(run.id)
      assert closed_run.status == "closed"
      assert closed_run.exit_reason == "rule_exit"
    end

    test "re-entering after a natural exit (no reactivation) opens a NEW SimRun, not the closed one" do
      # Confirmed live 2026-09-15 as a real, serious bug distinct from
      # the earlier sim_run_id-staleness one (that fix only covers
      # SimActivator's own "reuse an already-running monitor for a NEW
      # activation" path — see update_sim_run_id/2's own doc). A
      # monitor that goes flat and re-enters entirely on its own, with
      # no activate/1 call in between, had no mechanism to open a fresh
      # SimRun at all: every entry after the very first one kept
      # writing onto the SAME already-closed run row (entry_changeset/2
      # never touches `status`), silently accumulating dozens of
      # SimFill rows under one run whose own total_run_commission then
      # summed every one of them. One real version was found with 51
      # fills (26 entry/25 exit) on a single SimRun after ~3 minutes of
      # a fast-oscillating signal.
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
          "exit" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 140}
        })

      symbol = "EXITTEST3"
      key = contract_key(symbol)
      {pid, first_run} = start_monitor(version, key)

      # Cycle 1: enter, then exit.
      broadcast_underlying_price(symbol, 130.0)
      sync(pid)
      broadcast_underlying_price(symbol, 150.0)
      sync(pid)
      assert Sim.get_sim_run!(first_run.id).status == "closed"

      # Cycle 2: re-enter on the SAME monitor — no SimActivator.activate/1
      # call anywhere in this test, purely rule-driven oscillation.
      broadcast_underlying_price(symbol, 130.0)
      sync(pid)
      assert ContractMonitor.snapshot(pid).position_open? == true

      # The first run must be untouched — still closed, still exactly 2
      # fills (its own entry+exit), not resurrected by the second entry.
      reloaded_first_run = Sim.get_sim_run!(first_run.id)
      assert reloaded_first_run.status == "closed"
      assert length(Sim.list_sim_fills(reloaded_first_run)) == 2

      # A genuinely new, second SimRun must now be open.
      [second_run] = Sim.list_open_sim_runs(version)
      assert second_run.id != first_run.id
      assert length(Sim.list_sim_fills(second_run)) == 1

      # Cycle 3: exit again, so total_run_commission on the FIRST run
      # only reflects its own 2 fills, never the second run's.
      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      first_fills = Sim.list_sim_fills(Sim.get_sim_run!(first_run.id))
      second_fills = Sim.list_sim_fills(Sim.get_sim_run!(second_run.id))
      assert length(first_fills) == 2
      assert length(second_fills) == 2
      refute Sim.get_sim_run!(first_run.id).id == Sim.get_sim_run!(second_run.id).id
    end

    test "the monitor stays discoverable via whereis/2 after its run closes" do
      # Confirmed live 2026-09-15: whereis/2 used to be keyed by
      # {sim_run_id, contract_key} — once a run closed, its still-alive,
      # still-watching monitor became permanently undiscoverable by
      # anything that only had the (now-closed) run's own id to look it
      # up by. Re-keyed by {strategy_version_id, contract_key} (see
      # ContractMonitor.registry_key/2's own doc) precisely so this
      # stays true.
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
          "exit" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 140}
        })

      symbol = "EXITTEST2"
      key = contract_key(symbol)
      {pid, run} = start_monitor(version, key)

      broadcast_underlying_price(symbol, 130.0)
      sync(pid)
      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      assert Sim.get_sim_run!(run.id).status == "closed"
      assert Process.alive?(pid)
      assert ContractMonitor.whereis(version.id, key) == pid
    end
  end

  describe "commission tracking" do
    test "estimates and stores commission on both the entry and exit fill" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
          "exit" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 140}
        })

      symbol = "COMMISSIONTEST1"
      key = contract_key(symbol)
      {pid, run} = start_monitor(version, key)

      broadcast_underlying_price(symbol, 130.0)
      sync(pid)
      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      [entry_fill, exit_fill] = Sim.list_sim_fills(run)

      refute is_nil(entry_fill.commission)
      refute is_nil(exit_fill.commission)
      assert Decimal.compare(entry_fill.commission, Decimal.new(0)) == :gt
      assert Decimal.compare(exit_fill.commission, Decimal.new(0)) == :gt
    end

    test "sets realized_pnl_net to realized_pnl minus the summed entry+exit commission" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
          "exit" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 140}
        })

      symbol = "COMMISSIONTEST2"
      key = contract_key(symbol)
      {pid, run} = start_monitor(version, key)

      broadcast_underlying_price(symbol, 130.0)
      sync(pid)
      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      closed_run = Sim.get_sim_run!(run.id)
      [entry_fill, exit_fill] = Sim.list_sim_fills(closed_run)
      total_commission = Decimal.add(entry_fill.commission, exit_fill.commission)

      refute is_nil(closed_run.realized_pnl_net)

      assert Decimal.equal?(
               closed_run.realized_pnl_net,
               Decimal.sub(closed_run.realized_pnl, total_commission)
             )

      assert Decimal.equal?(Sim.total_run_commission(closed_run), total_commission)
    end
  end

  describe "risk_at_entry" do
    test "is entry_price * multiplier * quantity" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      symbol = "RISKTEST1"
      key = contract_key(symbol)
      {pid, run} = start_monitor(version, key)

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      entered_run = Sim.get_sim_run!(run.id)
      refute is_nil(entered_run.risk_at_entry)
      assert Decimal.equal?(entered_run.risk_at_entry, Decimal.mult(entered_run.entry_price, 100))
      assert entered_run.context["risk_basis"] == "premium_at_risk"
    end

    test "is the Reg-T margin, at the entry tick's spot, for a short" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      symbol = "RISKTEST2"
      key = contract_key(symbol)
      {pid, run} = start_monitor(version, key, direction: "short")

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      entered_run = Sim.get_sim_run!(run.id)

      expected =
        Sim.compute_short_risk_at_entry(
          entered_run.entry_price,
          entered_run.strike,
          entered_run.right,
          Decimal.from_float(150.0),
          100,
          1
        )

      assert Decimal.equal?(entered_run.risk_at_entry, expected)
      assert Decimal.gt?(entered_run.risk_at_entry, Decimal.mult(entered_run.entry_price, 100))
      assert entered_run.context["risk_basis"] == "reg_t_margin"
    end
  end

  describe "context tracking" do
    test "captures dte_at_entry and implied_volatility (and a nil regime_label when trading_signal is unreachable)" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      symbol = "CONTEXTTEST1"
      key = contract_key(symbol)
      {pid, run} = start_monitor(version, key)

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      entered_run = Sim.get_sim_run!(run.id)

      # No real trading_signal node is reachable in the test env, so
      # current_regime/0 fails and regime_label stays nil — the real,
      # fail-closed "unknown" state, not a guessed default.
      assert entered_run.context["regime_label"] == nil
      assert is_integer(entered_run.context["dte_at_entry"])
      assert entered_run.context["dte_at_entry"] > 0
      assert entered_run.context["implied_volatility"] == 0.30
    end
  end

  describe "short direction" do
    test "records buy/sell actions in the opposite order for a short position" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      symbol = "SHORTTEST1"
      key = contract_key(symbol)
      {pid, run} = start_monitor(version, key, direction: "short")

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      fills = Sim.list_sim_fills(run)
      assert length(fills) == 1
      assert hd(fills).action == "sell"
    end
  end

  describe "exchange hours" do
    defp closed_exchange_fixture do
      exchange = "TEST_ALWAYS_CLOSED_#{System.unique_integer([:positive])}"

      {:ok, hours} =
        %TradingOptionsSim.Sim.ExchangeTradingHours{}
        |> TradingOptionsSim.Sim.ExchangeTradingHours.changeset(%{
          name: exchange,
          timezone: "Etc/UTC",
          start_time: ~T[00:00:00],
          end_time: ~T[23:59:59],
          enabled: false,
          days_of_week: [1, 2, 3, 4, 5, 6, 7],
          # Not "US_EQUITIES" (the default): that market's holiday calendar
          # would close this session whenever the suite runs on a holiday.
          market: "TEST",
          # The default of 11 would block entries from 23:49 UTC.
          close_before_minutes: 0
        })
        |> TradingOptionsSim.Repo.insert()

      {:ok, _session} =
        %TradingOptionsSim.Sim.ExchangeSession{}
        |> TradingOptionsSim.Sim.ExchangeSession.changeset(%{
          exchange: exchange,
          exchange_trading_hours_id: hours.id
        })
        |> TradingOptionsSim.Repo.insert()

      exchange
    end

    test "does not record a fill when the exchange session is closed" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      symbol = "HOURSTEST1"
      key = contract_key(symbol)
      {pid, run} = start_monitor(version, key, exchange: closed_exchange_fixture())

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open? == false
      assert Sim.list_sim_fills(run) == []
    end

    test "\"trading_24_7\" still gates an option on the regular exchange session" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      {:ok, version} =
        Sim.update_trading_hours_settings(version, %{trading_hours_policy: "trading_24_7"})

      symbol = "HOURSTEST3"
      key = contract_key(symbol)

      {pid, run} = start_monitor(version, key, exchange: closed_exchange_fixture())

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open? == false
      assert Sim.list_sim_fills(run) == []
    end

    test "\"extended_23_5\" trades in the regular exchange session" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      {:ok, version} =
        Sim.update_trading_hours_settings(version, %{trading_hours_policy: "extended_23_5"})

      symbol = "HOURSTEST4"
      key = contract_key(symbol)

      {pid, run} = start_monitor(version, key, exchange: always_open_exchange_fixture())

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open? == true
      assert length(Sim.list_sim_fills(run)) == 1
    end

    test "still updates last_snapshot while the session is closed (observation always runs)" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      symbol = "HOURSTEST2"
      key = contract_key(symbol)
      {pid, _run} = start_monitor(version, key, exchange: closed_exchange_fixture())

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      snapshot = ContractMonitor.snapshot(pid)
      assert snapshot.position_open? == false
      assert snapshot.last_snapshot["run_underlying_price"] == 150.0
    end

    test "records a fill once the session reopens" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      symbol = "HOURSTEST3"
      key = contract_key(symbol)
      exchange = closed_exchange_fixture()
      {pid, run} = start_monitor(version, key, exchange: exchange)

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)
      assert ContractMonitor.snapshot(pid).position_open? == false

      {:ok, hours} =
        TradingOptionsSim.Sim.ExchangeSession
        |> TradingOptionsSim.Repo.get_by!(exchange: exchange)
        |> TradingOptionsSim.Repo.preload(:exchange_trading_hours)
        |> Map.fetch!(:exchange_trading_hours)
        |> TradingOptionsSim.Sim.ExchangeTradingHours.changeset(%{enabled: true})
        |> TradingOptionsSim.Repo.update()

      refute hours.enabled == false

      broadcast_underlying_price(symbol, 151.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open? == true
      assert length(Sim.list_sim_fills(run)) == 1
    end

    test "fails open when :exchange is nil — hours gating is opt-in, not a trap for a member that predates it" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      symbol = "HOURSTEST4"
      key = contract_key(symbol)
      {pid, run} = start_monitor(version, key, exchange: nil)

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open? == true
      assert length(Sim.list_sim_fills(run)) == 1
    end

    test "fails closed when the exchange has no mapped session" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      symbol = "HOURSTEST5"
      key = contract_key(symbol)
      {pid, run} = start_monitor(version, key, exchange: "UNMAPPED_EXCHANGE")

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open? == false
      assert Sim.list_sim_fills(run) == []
    end
  end

  describe "expiry handling" do
    test "force-closes an open position at or past the expiry cutoff" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      symbol = "EXPIRYTEST1"
      # Expiry is today (0 DTE) — days_to_expiry/1 returns 0, which is
      # <= the default expiry_close_dte cutoff of 1, so an already-open
      # position should force-close on the very next tick, not enter.
      # The ET trading date, as days_to_expiry/1 counts it (UTC flips at
      # 8pm ET and would make this 1 DTE for the evening).
      today =
        DateTime.now!("America/New_York") |> DateTime.to_date() |> Calendar.strftime("%Y%m%d")

      key = {symbol, today, Decimal.new("150.00"), "C"}

      {:ok, run} =
        Sim.open_sim_run(version, %{
          symbol: symbol,
          expiry: today,
          strike: Decimal.new("150.00"),
          right: "C",
          multiplier: 100,
          direction: "long"
        })

      now = DateTime.utc_now()

      {:ok, {_fill, run}} =
        Sim.record_entry_fill(
          run,
          %{action: "buy", quantity: 1, fill_price: Decimal.new("5.00"), filled_at: now},
          %{entry_at: now, entry_price: Decimal.new("5.00")}
        )

      {:ok, pid} =
        start_supervised(
          {ContractMonitor,
           sim_run_id: run.id,
           contract_key: key,
           strategy_version: version,
           direction: "long",
           quantity: 1,
           position_open?: true}
        )

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      closed_run = Sim.get_sim_run!(run.id)
      assert closed_run.status == "closed"
      assert closed_run.exit_reason == "expiry"
    end
  end

  # The session count itself is covered in hold_limit_test.exs.
  describe "max_hold_sessions" do
    @hold_rules %{
      "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
      "exit" => %{"signal" => "run_underlying_price", "op" => "lt", "value" => 0}
    }

    defp backdate_two_weeks(pid) do
      :sys.replace_state(pid, &%{&1 | entered_at: DateTime.add(DateTime.utc_now(), -14, :day)})
    end

    test "closes a position held for the limit, even inside min_hold_seconds" do
      params = %{"max_hold_sessions" => 3, "min_hold_seconds" => 90 * 86_400}
      {pid, run} = start_monitor(version_fixture(@hold_rules, params), contract_key("MAXH1"))

      broadcast_underlying_price("MAXH1", 150.0)
      sync(pid)
      broadcast_underlying_price("MAXH1", 150.0)
      sync(pid)
      assert ContractMonitor.snapshot(pid).position_open?

      backdate_two_weeks(pid)
      broadcast_underlying_price("MAXH1", 150.0)
      sync(pid)
      assert Sim.get_sim_run!(run.id).exit_reason == "max_hold"
    end

    test "waits for the session to open" do
      params = %{"max_hold_sessions" => 3}
      {pid, _run} = start_monitor(version_fixture(@hold_rules, params), contract_key("MAXH3"))

      broadcast_underlying_price("MAXH3", 150.0)
      sync(pid)
      backdate_two_weeks(pid)
      # An exchange with no seeded session reads as closed.
      :sys.replace_state(pid, &%{&1 | exchange: "NO_SUCH_EXCHANGE"})
      broadcast_underlying_price("MAXH3", 150.0)
      sync(pid)
      assert ContractMonitor.snapshot(pid).position_open?
    end

    test "without it, a long hold stays open" do
      {pid, _run} = start_monitor(version_fixture(@hold_rules), contract_key("MAXH2"))

      broadcast_underlying_price("MAXH2", 150.0)
      sync(pid)
      backdate_two_weeks(pid)
      broadcast_underlying_price("MAXH2", 150.0)
      sync(pid)
      assert ContractMonitor.snapshot(pid).position_open?
    end
  end

  describe "min_hold_seconds guard" do
    # Entry fires at underlying > 100, exit at > 140 -- so a single tick
    # at 150 satisfies BOTH, which is the near-mirror-image shape that
    # produces the sub-minute round trips this gate exists to suppress.
    defp mirror_rules do
      %{
        "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
        "exit" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 140}
      }
    end

    test "with no min_hold_seconds configured, behaviour is unchanged" do
      version = version_fixture(mirror_rules())
      {pid, run} = start_monitor(version, contract_key("MHNONE1"))

      broadcast_underlying_price("MHNONE1", 130.0)
      sync(pid)
      assert ContractMonitor.snapshot(pid).position_open? == true

      broadcast_underlying_price("MHNONE1", 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open? == false
      assert Enum.map(Sim.list_sim_fills(run), & &1.kind) == ["entry", "exit"]
    end

    # 0 is NOT "configured as zero" -- it is the same as absent. Every
    # already-activated version must keep today's behaviour exactly.
    test "min_hold_seconds of 0 is the same as no gate" do
      version = version_fixture(mirror_rules(), %{"min_hold_seconds" => 0})
      {pid, _run} = start_monitor(version, contract_key("MHZERO1"))

      broadcast_underlying_price("MHZERO1", 130.0)
      sync(pid)
      broadcast_underlying_price("MHZERO1", 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open? == false
    end

    test "suppresses a rule exit inside the hold window, and allows it after" do
      version = version_fixture(mirror_rules(), %{"min_hold_seconds" => 3600})
      {pid, run} = start_monitor(version, contract_key("MHHOLD1"))

      broadcast_underlying_price("MHHOLD1", 130.0)
      sync(pid)
      snap = ContractMonitor.snapshot(pid)
      assert snap.position_open? == true
      assert snap.min_hold_seconds == 3600
      assert %DateTime{} = snap.entered_at

      # Exit rule is satisfied, but the hold has not elapsed.
      broadcast_underlying_price("MHHOLD1", 150.0)
      sync(pid)
      assert ContractMonitor.snapshot(pid).position_open? == true
      assert Enum.map(Sim.list_sim_fills(run), & &1.kind) == ["entry"]

      # Backdate the entry past the window; the same tick now exits.
      :sys.replace_state(pid, fn st ->
        %{st | entered_at: DateTime.add(st.entered_at, -7200, :second)}
      end)

      broadcast_underlying_price("MHHOLD1", 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open? == false
      assert Enum.map(Sim.list_sim_fills(run), & &1.kind) == ["entry", "exit"]
    end

    # THE SABOTAGE TEST. Verified to go red when the gate is moved above
    # the forced-close path: with `if min_hold_elapsed?(state)` wrapped
    # around do_force_close/2, this test fails. That is the check that
    # earns its keep -- a gate in front of expiry could carry a position
    # into assignment mechanics this simulator does not model at all,
    # which is categorically worse than a delayed exit.
    test "a forced expiry close still fires inside the hold window" do
      version = version_fixture(mirror_rules(), %{"min_hold_seconds" => 3600})
      {pid, run} = start_monitor(version, contract_key("MHEXP1"))

      broadcast_underlying_price("MHEXP1", 130.0)
      sync(pid)
      assert ContractMonitor.snapshot(pid).position_open? == true

      # Well inside the 1h hold. The forced close must not be delayed.
      send(pid, {:force_close_eod, :expiry})
      Process.sleep(50)

      assert ContractMonitor.snapshot(pid).position_open? == false
      closed = Sim.get_sim_run!(run.id)
      assert closed.status == "closed"
      assert closed.exit_reason == "expiry"
    end

    test "an EOD flatten still fires inside the hold window" do
      version = version_fixture(mirror_rules(), %{"min_hold_seconds" => 3600})
      {pid, run} = start_monitor(version, contract_key("MHEOD1"))

      broadcast_underlying_price("MHEOD1", 130.0)
      sync(pid)
      assert ContractMonitor.snapshot(pid).position_open? == true

      send(pid, {:force_close_eod, :eod_flatten})
      Process.sleep(50)

      assert ContractMonitor.snapshot(pid).position_open? == false
      assert Sim.get_sim_run!(run.id).exit_reason == "eod_flatten"
    end

    test "an operator force_close still fires inside the hold window" do
      version = version_fixture(mirror_rules(), %{"min_hold_seconds" => 3600})
      {pid, run} = start_monitor(version, contract_key("MHMAN1"))

      broadcast_underlying_price("MHMAN1", 130.0)
      sync(pid)
      assert ContractMonitor.snapshot(pid).position_open? == true

      :ok = ContractMonitor.force_close(pid, :manual)

      assert ContractMonitor.snapshot(pid).position_open? == false
      assert Sim.get_sim_run!(run.id).exit_reason == "manual"
    end

    # Fail open on every ambiguous branch: a gate that cannot prove its
    # precondition must not suppress an exit for a position it knows
    # nothing about.
    test "fails open when the precondition cannot be proven" do
      assert ContractMonitor.min_hold_elapsed?(%{min_hold_seconds: nil})
      assert ContractMonitor.min_hold_elapsed?(%{min_hold_seconds: 0})
      assert ContractMonitor.min_hold_elapsed?(%{min_hold_seconds: 60, position_open?: false})
      assert ContractMonitor.min_hold_elapsed?(%{min_hold_seconds: 60, entered_at: nil})
      assert ContractMonitor.min_hold_elapsed?(%{unexpected: :shape})
    end

    # A malformed params value must never silently suppress an exit.
    # Asserted through a real monitor (not just the private reader) so
    # this covers the whole path from strategy params to gate state.
    test "a malformed min_hold_seconds means no gate" do
      for {bad, label} <- [{"60", "string"}, {60.5, "float"}, {-1, "negative"}] do
        version = version_fixture(mirror_rules(), %{"min_hold_seconds" => bad})
        key = contract_key("MHBAD#{System.unique_integer([:positive])}")
        {pid, _run} = start_monitor(version, key)

        assert ContractMonitor.snapshot(pid).min_hold_seconds == nil,
               "#{label} value #{inspect(bad)} should mean no gate"
      end
    end
  end

  describe ":ibkr_live pricing backend" do
    defp broadcast_option_greeks(occ_symbol, data) do
      message =
        %{type: :price, symbol: occ_symbol, source: :ibkr, data: data}
        |> Map.put(:__struct__, TradingHub.Message)

      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:#{occ_symbol}", message)
    end

    test "does not evaluate (stays flat) until a real greeks tick arrives" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      symbol = "IBKRLIVE1"
      occ_symbol = "IBKRLIVE1_OCC"
      key = contract_key(symbol)

      {pid, run} =
        start_monitor(version, key, pricing_backend: :ibkr_live, occ_symbol: occ_symbol)

      # An underlying tick arrives, but IBKRLive has no data yet for this
      # contract — must not enter, must not fall back to Black-Scholes.
      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open? == false
      assert Sim.list_sim_fills(run) == []
    end

    test "enters using the real greeks tick's own price, once one arrives" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      symbol = "IBKRLIVE2"
      occ_symbol = "IBKRLIVE2_OCC"
      key = contract_key(symbol)

      {pid, run} =
        start_monitor(version, key, pricing_backend: :ibkr_live, occ_symbol: occ_symbol)

      await_ibkr_live(occ_symbol)

      broadcast_option_greeks(occ_symbol, %{
        implied_vol: 0.30,
        delta: 0.55,
        opt_price: 6.25,
        gamma: 0.02,
        vega: 0.15,
        theta: -0.03,
        und_price: 150.0
      })

      sync(pid)

      # The greeks tick alone doesn't trigger evaluation (per design,
      # evaluation is driven by the underlying's own tick, reading
      # whatever IBKRLive has cached) — a subsequent underlying tick is
      # what actually fires the rule check.
      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open? == true

      fills = Sim.list_sim_fills(run)
      assert length(fills) == 1
      assert Decimal.equal?(hd(fills).fill_price, Decimal.new("6.25"))
    end

    defp broadcast_option_quote(occ_symbol, data) do
      message =
        %{type: :price, symbol: occ_symbol, source: :ibkr, data: data}
        |> Map.put(:__struct__, TradingHub.Message)

      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:#{occ_symbol}", message)
    end

    # IBKRLive is started from ContractMonitor's handle_continue/2, not
    # its init/1 (see that callback for the DynamicSupervisor deadlock
    # that ordering avoids), so start_monitor/3 can return before the
    # listener exists and has subscribed to the contract's price topic.
    # A tick broadcast in that window is delivered to nobody and lost.
    # Every :ibkr_live test therefore syncs on the listener being up
    # before broadcasting -- a real readiness handshake, not a sleep.
    defp await_ibkr_live(occ_symbol) do
      pid =
        Enum.reduce_while(1..400, nil, fn _i, _acc ->
          case TradingOptionsSim.Pricing.IBKRLive.whereis(occ_symbol) do
            nil -> Process.sleep(5) && {:cont, nil}
            pid -> {:halt, pid}
          end
        end) || flunk("IBKRLive listener for #{occ_symbol} never started")

      # whereis/1 is NOT sufficient on its own: the listener registers
      # via :via BEFORE its own init/1 runs, and that init does a
      # blocking subscribe_to_hub RPC (5s timeout, and in :test there is
      # no hub so it always runs to failure) before it subscribes to the
      # contract's price topic. A greeks tick broadcast in that window
      # reaches nobody.
      #
      # Any GenServer.call is the handshake that proves init/1 finished
      # -- a call cannot be served until then. :latest is used rather
      # than :attach precisely because it is read-only: :attach would
      # increment the listener's depend_count and keep it alive past its
      # last real ContractMonitor's detach, leaking the listener (and
      # its hub subscription) for the rest of the test run.
      _ = TradingOptionsSim.Pricing.IBKRLive.latest(occ_symbol)
      pid
    end

    defp enter_with_quote(symbol, occ_symbol, opts) do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
          "exit" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 200}
        })

      key = contract_key(symbol)

      {pid, run} =
        start_monitor(
          version,
          key,
          Keyword.merge([pricing_backend: :ibkr_live, occ_symbol: occ_symbol], opts)
        )

      await_ibkr_live(occ_symbol)

      broadcast_option_greeks(occ_symbol, %{
        implied_vol: 0.30,
        delta: 0.55,
        opt_price: 6.00,
        gamma: 0.02,
        vega: 0.15,
        theta: -0.03,
        und_price: 150.0
      })

      # Bid and ask arrive as separate TickPrice broadcasts, exactly as
      # trading_hub's own handler emits them.
      broadcast_option_quote(occ_symbol, %{bid: 5.00, bid_size: 10})
      broadcast_option_quote(occ_symbol, %{ask: 7.00, ask_size: 10})
      sync(pid)

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      {pid, run}
    end

    # Staleness gate. On 2026-09-23 the hub lost its IBKR option
    # subscriptions at ~09:57 ET and IBKRLive kept serving its last cached
    # tick; 1,144 runs traded against one frozen book until the close.
    defp broadcast_aged(occ_symbol, data, age_ms) do
      message =
        %{
          type: :price,
          symbol: occ_symbol,
          source: :ibkr,
          data: data,
          timestamp: DateTime.add(DateTime.utc_now(), -age_ms, :millisecond)
        }
        |> Map.put(:__struct__, TradingHub.Message)

      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:#{occ_symbol}", message)
    end

    @greeks %{
      implied_vol: 0.30,
      delta: 0.55,
      opt_price: 6.00,
      gamma: 0.02,
      vega: 0.15,
      theta: -0.03,
      und_price: 150.0
    }

    defp start_live(symbol, occ_symbol) do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      {pid, run} =
        start_monitor(version, contract_key(symbol),
          pricing_backend: :ibkr_live,
          occ_symbol: occ_symbol
        )

      await_ibkr_live(occ_symbol)
      {pid, run}
    end

    test "snapshot reports when it was evaluated and how old its option data is" do
      {pid, _run} = start_live("AGE1", "AGE1_OCC")

      assert %{evaluated_at: nil, option_tick_at: nil, quote_at: nil} =
               ContractMonitor.snapshot(pid)

      broadcast_aged("AGE1_OCC", @greeks, 5_000)
      broadcast_aged("AGE1_OCC", %{bid: 5.0, bid_size: 10}, 20_000)
      before = DateTime.utc_now()
      broadcast_underlying_price("AGE1", 150.0)
      sync(pid)

      snap = ContractMonitor.snapshot(pid)
      assert DateTime.compare(snap.evaluated_at, before) != :lt
      assert_in_delta DateTime.diff(before, snap.option_tick_at, :millisecond), 5_000, 1_000
      assert_in_delta DateTime.diff(before, snap.quote_at, :millisecond), 20_000, 1_000
      assert snap.max_tick_age_ms == 60_000
    end

    # A stale tick is still reported, so the page can show how stale.
    test "a stale option tick updates option_tick_at but not evaluated_at" do
      {pid, _run} = start_live("AGE2", "AGE2_OCC")
      broadcast_aged("AGE2_OCC", @greeks, 120_000)

      capture_log(fn ->
        broadcast_underlying_price("AGE2", 150.0)
        sync(pid)
      end)

      snap = ContractMonitor.snapshot(pid)
      assert snap.evaluated_at == nil
      assert DateTime.diff(DateTime.utc_now(), snap.option_tick_at, :second) >= 119
    end

    test "a stale option tick is not traded on" do
      {pid, run} = start_live("STALE1", "STALE1_OCC")
      broadcast_aged("STALE1_OCC", @greeks, 120_000)

      log =
        capture_log(fn ->
          broadcast_underlying_price("STALE1", 150.0)
          sync(pid)
          broadcast_underlying_price("STALE1", 150.5)
          sync(pid)
        end)

      refute ContractMonitor.snapshot(pid).position_open?
      assert Sim.list_sim_fills(run) == []
      assert length(Regex.scan(~r/IBKR option data is stale/, log)) == 1
    end

    # The gate must NOT fire on healthy input: a tick a few seconds old is
    # normal between computations on a live contract.
    test "a recent but not instantaneous tick still trades" do
      {pid, run} = start_live("STALE2", "STALE2_OCC")
      broadcast_aged("STALE2_OCC", @greeks, 5_000)
      broadcast_underlying_price("STALE2", 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open?
      assert [_fill] = Sim.list_sim_fills(run)
    end

    test "trading resumes once a fresh tick replaces a stale one" do
      {pid, run} = start_live("STALE3", "STALE3_OCC")
      broadcast_aged("STALE3_OCC", @greeks, 120_000)

      capture_log(fn ->
        broadcast_underlying_price("STALE3", 150.0)
        sync(pid)
      end)

      assert Sim.list_sim_fills(run) == []

      broadcast_aged("STALE3_OCC", @greeks, 0)
      sync(pid)
      broadcast_underlying_price("STALE3", 150.0)
      sync(pid)

      assert [_fill] = Sim.list_sim_fills(run)
    end

    test "a stale quote under a fresh tick falls back to the model price" do
      {pid, run} = start_live("STALE4", "STALE4_OCC")
      broadcast_aged("STALE4_OCC", %{bid: 5.00, bid_size: 10}, 120_000)
      broadcast_aged("STALE4_OCC", %{ask: 7.00, ask_size: 10}, 120_000)
      broadcast_aged("STALE4_OCC", @greeks, 0)
      sync(pid)
      broadcast_underlying_price("STALE4", 150.0)
      sync(pid)

      [fill] = Sim.list_sim_fills(run)
      assert fill.pricing_snapshot["fill_basis"] == "model_price"
      assert Decimal.equal?(fill.fill_price, Decimal.new("6.00"))
    end

    defp broadcast_aged_typed(occ_symbol, tick_type, data, age_ms) do
      message =
        %{
          type: :price,
          symbol: occ_symbol,
          source: :ibkr,
          data: data,
          metadata: %{req_id: 1, tick_type: tick_type},
          timestamp: DateTime.add(DateTime.utc_now(), -age_ms, :millisecond)
        }
        |> Map.put(:__struct__, TradingHub.Message)

      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:#{occ_symbol}", message)
    end

    # 2026-10-09: IBKR's model computation (the only price IBKRLive uses)
    # arrives about once a minute, with worst gaps of 55-63s, so a model
    # reading older than the 60s limit is normal on a live feed. The gate
    # must judge the FEED by any tick, or SPY monitors skip evaluation
    # (stops included) for a few seconds every minute.
    test "a model price older than the limit still trades while other ticks are fresh" do
      {pid, run} = start_live("FEED1", "FEED1_OCC")
      broadcast_aged_typed("FEED1_OCC", :model_option, @greeks, 90_000)
      broadcast_aged_typed("FEED1_OCC", :bid_option_computation, %{@greeks | opt_price: 5.0}, 0)
      sync(pid)
      broadcast_underlying_price("FEED1", 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open?
      [fill] = Sim.list_sim_fills(run)
      assert Decimal.equal?(fill.fill_price, Decimal.new("6.00"))
    end

    test "a dead feed is still caught: nothing for longer than the limit is stale" do
      {pid, run} = start_live("FEED2", "FEED2_OCC")
      broadcast_aged_typed("FEED2_OCC", :model_option, @greeks, 70_000)
      broadcast_aged_typed("FEED2_OCC", :bid_option_computation, @greeks, 65_000)

      capture_log(fn ->
        broadcast_underlying_price("FEED2", 150.0)
        sync(pid)
      end)

      refute ContractMonitor.snapshot(pid).position_open?
      assert Sim.list_sim_fills(run) == []
    end

    test "a model price older than 3x the limit is stale even with a live feed" do
      {pid, run} = start_live("FEED3", "FEED3_OCC")
      broadcast_aged_typed("FEED3_OCC", :model_option, @greeks, 200_000)
      broadcast_aged_typed("FEED3_OCC", :ask_option_computation, @greeks, 0)

      capture_log(fn ->
        broadcast_underlying_price("FEED3", 150.0)
        sync(pid)
      end)

      refute ContractMonitor.snapshot(pid).position_open?
      assert Sim.list_sim_fills(run) == []
    end

    # Regression, 2026-09-23 open: an IBKR computation tick can carry an
    # underlying price and no option price. An always-true entry rule
    # then reached fill_price(nil) and crashed the monitor -- 78 times in
    # two seconds. It must skip the entry and retry on the next tick.
    defp start_unpriced(symbol, occ_symbol) do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      {pid, run} =
        start_monitor(version, contract_key(symbol),
          pricing_backend: :ibkr_live,
          occ_symbol: occ_symbol
        )

      await_ibkr_live(occ_symbol)
      broadcast_option_greeks(occ_symbol, %{und_price: 150.0})
      {pid, run}
    end

    test "an entry with no option price and no quote is skipped, not a crash" do
      {pid, run} = start_unpriced("UNPRICED1", "UNPRICED1_OCC")

      log =
        capture_log(fn ->
          broadcast_underlying_price("UNPRICED1", 150.0)
          sync(pid)
          broadcast_underlying_price("UNPRICED1", 150.5)
          sync(pid)
        end)

      assert Process.alive?(pid)
      refute ContractMonitor.snapshot(pid).position_open?
      assert Sim.list_sim_fills(run) == []

      # One warning per episode, not one per tick.
      assert length(Regex.scan(~r/entry skipped -- no option price/, log)) == 1
    end

    test "fills against the quote once one arrives, even with no model price" do
      {pid, run} = start_unpriced("UNPRICED2", "UNPRICED2_OCC")

      capture_log(fn ->
        broadcast_underlying_price("UNPRICED2", 150.0)
        sync(pid)
      end)

      assert Sim.list_sim_fills(run) == []

      broadcast_option_quote("UNPRICED2_OCC", %{bid: 5.00, bid_size: 10})
      broadcast_option_quote("UNPRICED2_OCC", %{ask: 7.00, ask_size: 10})
      sync(pid)
      broadcast_underlying_price("UNPRICED2", 150.0)
      sync(pid)

      [fill] = Sim.list_sim_fills(run)
      assert fill.pricing_snapshot["fill_basis"] == "quote"
      assert Decimal.equal?(fill.fill_price, Decimal.new("6.50"))
      # No model price to compare against: absent, not zero.
      assert fill.pricing_snapshot["model_mid_divergence"] == nil
    end

    # D2: IBKR's closed-book -1.0 must never reach a rule as a price.
    test "a closed-book quote puts no run_bid/run_ask in the snapshot" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 1.0e9}
        })

      for {sym, bid, ask, expect_keys?} <- [
            {"QPAR1", -1.0, -1.0, false},
            {"QPAR2", 6.10, 5.90, false},
            {"QPAR3", 5.95, 6.05, true}
          ] do
        occ = sym <> "_OCC"

        {pid, _run} =
          start_monitor(version, contract_key(sym), pricing_backend: :ibkr_live, occ_symbol: occ)

        await_ibkr_live(occ)

        broadcast_option_greeks(occ, %{
          opt_price: 6.00,
          delta: 0.5,
          theta: -0.03,
          und_price: 150.0
        })

        broadcast_option_quote(occ, %{bid: bid, bid_size: 10})
        broadcast_option_quote(occ, %{ask: ask, ask_size: 10})
        sync(pid)
        broadcast_underlying_price(sym, 150.0)
        sync(pid)

        snap = ContractMonitor.snapshot(pid).last_snapshot
        assert Map.has_key?(snap, "run_bid") == expect_keys?, "#{sym} run_bid"
        assert Map.has_key?(snap, "run_ask") == expect_keys?, "#{sym} run_ask"
      end
    end

    # The point of run_spread_pct: gate entries on execution cost.
    test "an entry rule on run_spread_pct fires on a tight book and not on a wide one" do
      spread_rule = fn ->
        version_fixture(%{
          "entry" => %{"signal" => "run_spread_pct", "op" => "lt", "value" => 5}
        })
      end

      for {sym, bid, ask, expect_fill?} <- [
            {"SPRD1", 5.95, 6.05, true},
            {"SPRD2", 5.00, 7.00, false}
          ] do
        occ = sym <> "_OCC"

        {pid, run} =
          start_monitor(spread_rule.(), contract_key(sym),
            pricing_backend: :ibkr_live,
            occ_symbol: occ
          )

        await_ibkr_live(occ)

        broadcast_option_greeks(occ, %{
          opt_price: 6.00,
          delta: 0.5,
          theta: -0.03,
          und_price: 150.0
        })

        broadcast_option_quote(occ, %{bid: bid, bid_size: 10})
        broadcast_option_quote(occ, %{ask: ask, ask_size: 10})
        sync(pid)
        broadcast_underlying_price(sym, 150.0)
        sync(pid)

        assert Sim.list_sim_fills(run) != [] == expect_fill?
      end
    end

    # snapshot_keys/0 is exported to trading_live as the contract of what
    # this app supplies. Pin each group against what is actually written,
    # so adding or renaming a key without updating the list goes red.
    test "snapshot_keys/0 matches the pricing keys a live monitor writes" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 1.0e9}
        })

      occ = "KEYS1_OCC"

      {pid, _run} =
        start_monitor(version, contract_key("KEYS1"),
          pricing_backend: :ibkr_live,
          occ_symbol: occ
        )

      await_ibkr_live(occ)

      broadcast_option_greeks(occ, %{
        opt_price: 6.00,
        delta: 0.5,
        gamma: 0.02,
        vega: 0.15,
        theta: -0.03,
        implied_vol: 0.3,
        und_price: 150.0
      })

      broadcast_option_quote(occ, %{bid: 5.95, bid_size: 10, delayed: true})
      broadcast_option_quote(occ, %{ask: 6.05, ask_size: 10})
      sync(pid)
      broadcast_underlying_price("KEYS1", 150.0)
      sync(pid)

      groups = ContractMonitor.snapshot_key_groups()

      written =
        ContractMonitor.snapshot(pid).last_snapshot
        |> Map.keys()
        |> Enum.filter(&String.starts_with?(&1, "run_"))
        |> Kernel.--(groups.derived ++ groups.vol ++ groups.regime ++ groups.polygon)
        |> Enum.sort()

      assert written == Enum.sort(groups.pricing)
    end

    test "snapshot_keys/0 matches the regime keys" do
      assert Enum.sort(ContractMonitor.snapshot_key_groups().regime) ==
               Enum.sort(TradingOptionsSim.RegimeCache.snapshot_keys())
    end

    test "snapshot_keys/0 matches the premium vol keys" do
      keys = ContractMonitor.premium_vol_values(0.2, 10.0) |> Map.keys() |> Enum.sort()
      assert keys == Enum.sort(ContractMonitor.snapshot_key_groups().vol)
    end

    test "run_premium_daily_vol is IV / sqrt(252) times |lambda|, absent without both" do
      assert %{"run_premium_daily_vol" => v} = ContractMonitor.premium_vol_values(0.13, -20.0)
      assert_in_delta v, 0.13 / :math.sqrt(252) * 20, 1.0e-12
      assert ContractMonitor.premium_vol_values(nil, 20.0) == %{}
      assert ContractMonitor.premium_vol_values(0.13, nil) == %{}
      assert ContractMonitor.premium_vol_values(0.0, 20.0) == %{}
    end

    test "snapshot_keys/0 matches the derived keys" do
      keys =
        TradingCore.Options.Derived.values(6.0, 150.0, 0.5, -0.03, %{bid: 5.95, ask: 6.05})
        |> Map.keys()
        |> Enum.sort()

      assert keys == Enum.sort(ContractMonitor.snapshot_key_groups().derived)
    end

    test "snapshot_keys/0 matches the Polygon keys of fully warmed features" do
      alias TradingCore.Polygon.UnderlyingFeatures, as: UF
      # 10:00 ET on a weekday, inside the regular session.
      t0 = DateTime.to_unix(~U[2026-09-23 14:00:00Z], :millisecond)
      at = fn ms -> DateTime.from_unix!(ms, :millisecond) end

      f =
        Enum.reduce(0..400, UF.new(), fn s, f ->
          ms = t0 + s * 1_000

          f
          |> UF.apply_trade(
            %{last: Decimal.new("100.00"), size: Decimal.new("10"), timestamp: at.(ms)},
            ms
          )
          |> UF.apply_quote(
            %{
              bid: Decimal.new("99.99"),
              ask: Decimal.new("100.01"),
              bid_size: Decimal.new("3"),
              ask_size: Decimal.new("1"),
              timestamp: at.(ms)
            },
            ms
          )
          |> then(fn f ->
            if rem(s, 60) == 0,
              do: UF.apply_aggregate(f, %{volume: 1000, timestamp: at.(ms)}, ms),
              else: f
          end)
        end)

      keys = f |> UF.to_snapshot(t0 + 400_000) |> Map.keys() |> Enum.sort()

      assert keys == Enum.sort(ContractMonitor.snapshot_key_groups().polygon)
    end

    test "a separate ask tick does not erase the bid that preceded it" do
      {_pid, run} = enter_with_quote("IBKRQ1", "IBKRQ1_OCC", [])

      [fill] = Sim.list_sim_fills(run)

      # Both sides survived as one quote: a long entry buys, crossing
      # 0.25 of the 2.00 spread up from the 6.00 mid.
      assert Decimal.equal?(fill.fill_price, Decimal.new("6.50"))
      assert fill.pricing_snapshot["fill_basis"] == "quote"
      assert fill.pricing_snapshot["fill_bid"] == "5.0"
      assert fill.pricing_snapshot["fill_ask"] == "7.0"
    end

    # Stops are checked on the option's price, but a price outside the
    # live book is stale. 2026-10-22: at the open after a gap, IBKR's
    # price was still the prior session's, below the stop set off the
    # quote fill, and stops fired half a second after entry.
    defp enter_with_quote_and_stop(symbol, occ_symbol) do
      version =
        version_fixture(
          %{
            "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
            "exit" => %{"signal" => "run_underlying_price", "op" => "lt", "value" => 0}
          },
          %{
            "risk_controls" => %{
              "method" => "percent_of_entry",
              "stop_loss_percent" => 15,
              "take_profit_percent" => 25
            }
          }
        )

      {pid, run} =
        start_monitor(version, contract_key(symbol),
          pricing_backend: :ibkr_live,
          occ_symbol: occ_symbol
        )

      await_ibkr_live(occ_symbol)

      greeks = %{
        implied_vol: 0.30,
        delta: 0.55,
        opt_price: 6.00,
        gamma: 0.02,
        vega: 0.15,
        theta: -0.03,
        und_price: 150.0
      }

      broadcast_option_greeks(occ_symbol, greeks)
      broadcast_option_quote(occ_symbol, %{bid: 5.00, bid_size: 10})
      broadcast_option_quote(occ_symbol, %{ask: 7.00, ask_size: 10})
      sync(pid)
      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open?
      # Filled at 6.50 on the 5.00/7.00 book: the 15% stop is 5.525.
      assert Decimal.equal?(Sim.get_sim_run!(run.id).stop_loss_price, Decimal.new("5.5250"))

      reprice = fn opt_price ->
        broadcast_option_greeks(occ_symbol, %{greeks | opt_price: opt_price})
        sync(pid)
        broadcast_underlying_price(symbol, 150.0)
        sync(pid)
      end

      {pid, run, reprice}
    end

    test "a stale price below the live book does not trigger the stop" do
      {pid, run, reprice} = enter_with_quote_and_stop("IBKRSTALE1", "IBKRSTALE1_OCC")

      # 4.00 is under the stop but outside the unchanged 5.00/7.00 book;
      # the 6.00 mid is what could trade.
      reprice.(4.00)

      assert ContractMonitor.snapshot(pid).position_open?
      assert Sim.get_sim_run!(run.id).status == "open"
    end

    test "a price inside the live book still triggers the stop" do
      {pid, run, reprice} = enter_with_quote_and_stop("IBKRSTALE2", "IBKRSTALE2_OCC")

      reprice.(5.20)

      refute ContractMonitor.snapshot(pid).position_open?
      assert Sim.get_sim_run!(run.id).exit_reason == "stop_loss"
    end

    test "the stop still fires when the book itself falls through it" do
      {pid, run, reprice} = enter_with_quote_and_stop("IBKRSTALE3", "IBKRSTALE3_OCC")

      broadcast_option_quote("IBKRSTALE3_OCC", %{bid: 4.00, bid_size: 10})
      broadcast_option_quote("IBKRSTALE3_OCC", %{ask: 4.40, ask_size: 10})
      sync(pid)
      # The price stays at the stale 6.00, above the book: the 4.20 mid is used.
      reprice.(6.00)

      refute ContractMonitor.snapshot(pid).position_open?
      assert Sim.get_sim_run!(run.id).exit_reason == "stop_loss"
    end

    # 2026-11-04: an XLV call on a 5.90/6.90 book filled at 6.65, its 10%
    # stop (5.985) was above its own price (5.98), and it entered and
    # stopped out within a second, over and over. Same 5.00/7.00 book
    # here: fill 6.50, price 6.00, so a 5% stop (6.175) is already hit.
    defp start_tight_stop_monitor(symbol, occ_symbol, stop_pct, tp_pct \\ 25, opt_price \\ 6.00) do
      version =
        version_fixture(
          %{
            "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
            "exit" => %{"signal" => "run_underlying_price", "op" => "lt", "value" => 0}
          },
          %{
            "risk_controls" => %{
              "method" => "percent_of_entry",
              "stop_loss_percent" => stop_pct,
              "take_profit_percent" => tp_pct
            }
          }
        )

      {pid, run} =
        start_monitor(version, contract_key(symbol),
          pricing_backend: :ibkr_live,
          occ_symbol: occ_symbol
        )

      await_ibkr_live(occ_symbol)

      broadcast_option_greeks(occ_symbol, %{
        implied_vol: 0.30,
        delta: 0.55,
        opt_price: opt_price,
        gamma: 0.02,
        vega: 0.15,
        theta: -0.03,
        und_price: 150.0
      })

      broadcast_option_quote(occ_symbol, %{bid: 5.00, bid_size: 10})
      broadcast_option_quote(occ_symbol, %{ask: 7.00, ask_size: 10})
      sync(pid)

      {pid, run}
    end

    test "no entry when the option's price is already through the stop the fill would set" do
      {pid, run} = start_tight_stop_monitor("IBKRGUARD1", "IBKRGUARD1_OCC", 5)

      log =
        capture_log(fn ->
          broadcast_underlying_price("IBKRGUARD1", 150.0)
          sync(pid)
          broadcast_underlying_price("IBKRGUARD1", 150.0)
          sync(pid)
        end)

      refute ContractMonitor.snapshot(pid).position_open?
      assert Sim.get_sim_run!(run.id).entry_at == nil
      assert Sim.list_sim_fills(Sim.get_sim_run!(run.id)) == []
      # Once, not on every tick.
      assert length(Regex.scan(~r/too close to the stop/, log)) == 1
    end

    # The flicker case: a price only just clear of the stop would let the
    # entry in and the next print stop it out.
    test "no entry when the price is clear of the stop but not by a quarter of its distance" do
      # Fill 6.50, 10% stop 5.85, guard level 6.0125; the 6.00 price is between.
      {pid, run} = start_tight_stop_monitor("IBKRGUARD5", "IBKRGUARD5_OCC", 10)

      capture_log(fn ->
        broadcast_underlying_price("IBKRGUARD5", 150.0)
        sync(pid)
      end)

      refute ContractMonitor.snapshot(pid).position_open?
      assert Sim.get_sim_run!(run.id).entry_at == nil
    end

    test "the guarded entry goes ahead once the book tightens" do
      {pid, run} = start_tight_stop_monitor("IBKRGUARD2", "IBKRGUARD2_OCC", 5)

      capture_log(fn ->
        broadcast_underlying_price("IBKRGUARD2", 150.0)
        sync(pid)
      end)

      refute ContractMonitor.snapshot(pid).position_open?

      # 5.90/6.10: fill 6.05, 5% stop 5.7475, price 6.00 sits above it.
      broadcast_option_quote("IBKRGUARD2_OCC", %{bid: 5.90, bid_size: 10})
      broadcast_option_quote("IBKRGUARD2_OCC", %{ask: 6.10, ask_size: 10})
      sync(pid)
      broadcast_underlying_price("IBKRGUARD2", 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open?
      assert Sim.get_sim_run!(run.id).status == "open"
      assert Sim.get_sim_run!(run.id).entry_at != nil
    end

    # A last print near the ask over a tight target: the run would exit
    # as a "take_profit" on the next tick at a loss, and loop.
    test "no entry when the option's price is already through the target the fill would set" do
      # Fill 6.50 on 5.00/7.00, 5% target 6.825, price 6.90 inside the book.
      {pid, run} = start_tight_stop_monitor("IBKRGUARD4", "IBKRGUARD4_OCC", 15, 5, 6.90)

      log =
        capture_log(fn ->
          broadcast_underlying_price("IBKRGUARD4", 150.0)
          sync(pid)
        end)

      refute ContractMonitor.snapshot(pid).position_open?
      assert Sim.get_sim_run!(run.id).entry_at == nil
      assert log =~ "too close to the take-profit"
    end

    # Must not fire on healthy input: a stop the price is clear of enters.
    test "a stop clear of the option's price enters as before" do
      {pid, run} = start_tight_stop_monitor("IBKRGUARD3", "IBKRGUARD3_OCC", 15)

      broadcast_underlying_price("IBKRGUARD3", 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open?
      # Fill 6.50, 15% stop 5.525; the 6.00 price is past the 5.769 guard level.
      assert Decimal.equal?(Sim.get_sim_run!(run.id).stop_loss_price, Decimal.new("5.525"))
    end

    test "a worked rule exit crosses only the configured spread fraction" do
      {pid, run} = enter_with_quote("IBKRQ2", "IBKRQ2_OCC", [])

      # Drive the exit rule (underlying > 200). The :ibkr_live snapshot
      # prefers the computation tick's own und_price over the stock
      # tick's spot (see build_ibkr_live_snapshot/3), so the greeks tick
      # is what has to move -- the quote is deliberately left unchanged
      # so the exit prices off the same 5.00/7.00 book as the entry.
      broadcast_option_greeks("IBKRQ2_OCC", %{
        implied_vol: 0.30,
        delta: 0.55,
        opt_price: 6.00,
        gamma: 0.02,
        vega: 0.15,
        theta: -0.03,
        und_price: 250.0
      })

      sync(pid)
      broadcast_underlying_price("IBKRQ2", 250.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open? == false

      exit_fill = Enum.find(Sim.list_sim_fills(run), &(&1.kind == "exit"))
      assert exit_fill.action == "sell"
      # Sells 0.25 of the spread below the 6.00 mid.
      assert Decimal.equal?(exit_fill.fill_price, Decimal.new("5.50"))
      assert exit_fill.pricing_snapshot["fill_slippage"] == "0.50"
    end

    # Regression test for a defect the data showed before anyone read the
    # code: fill_slippage measured from the MODEL PRICE, so it summed
    # execution cost with pricer error. Over 8,239 live fills a
    # configured fraction of 0.5 realized 0.374 while 0.25 realized
    # 0.392 -- an inversion no execution assumption can produce, because
    # the flat-IV model's disagreement with the book dominated both.
    #
    # Asserting the RATIO rather than the raw number is what makes this
    # catch it: the old definition happened to give plausible-looking
    # absolute values.
    test "fill_slippage is the distance from the mid, not from the model price" do
      {_pid, run} = enter_with_quote("IBKRSLIP1", "IBKRSLIP1_OCC", [])

      [fill] = Sim.list_sim_fills(run)
      snap = fill.pricing_snapshot

      bid = Decimal.new(snap["fill_bid"])
      ask = Decimal.new(snap["fill_ask"])
      slippage = Decimal.new(snap["fill_slippage"])
      configured = Decimal.new(snap["fill_spread_fraction"])

      # Quote is 5.00/7.00, mid 6.00, configured 0.25 -> fill at 6.50,
      # so slippage from the mid is 0.50 and the realized ratio is
      # exactly the configured fraction.
      realized = Decimal.div(slippage, Decimal.sub(ask, bid))

      assert Decimal.equal?(Decimal.round(realized, 4), Decimal.round(configured, 4)),
             "realized #{Decimal.to_string(realized)} should equal " <>
               "configured #{Decimal.to_string(configured)}"

      # The model price is 6.00 here, equal to the mid, so the two
      # definitions coincide in this fixture -- which is exactly why the
      # divergence field has to be asserted separately.
      assert snap["model_mid_divergence"] == "0.00"
    end

    test "a forced expiry close crosses the full spread, selling the bid" do
      {pid, run} = enter_with_quote("IBKRQ3", "IBKRQ3_OCC", [])

      send(pid, {:force_close_eod, :expiry})
      Process.sleep(50)

      exit_fill = Enum.find(Sim.list_sim_fills(run), &(&1.kind == "exit"))
      # A deadline flatten can't be worked — it hits the 5.00 bid, not
      # the 6.00 model mid the sim used to assume.
      assert Decimal.equal?(exit_fill.fill_price, Decimal.new("5.00"))
      assert exit_fill.pricing_snapshot["fill_spread_fraction"] == "0.5"
      assert exit_fill.pricing_snapshot["fill_slippage"] == "1.00"
    end

    test "a short position fills on the opposite side of the book" do
      {pid, run} = enter_with_quote("IBKRQ6", "IBKRQ6_OCC", direction: "short")

      # A short sells to open, so the entry gives up toward the bid...
      entry_fill = Enum.find(Sim.list_sim_fills(run), &(&1.kind == "entry"))
      assert entry_fill.action == "sell"
      assert Decimal.equal?(entry_fill.fill_price, Decimal.new("5.50"))

      # ...and a forced close buys to cover, paying the full 7.00 ask.
      send(pid, {:force_close_eod, :expiry})
      Process.sleep(50)

      exit_fill = Enum.find(Sim.list_sim_fills(run), &(&1.kind == "exit"))
      assert exit_fill.action == "buy"
      assert Decimal.equal?(exit_fill.fill_price, Decimal.new("7.00"))
    end

    test "falls back to the model price when no quote has arrived" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      occ_symbol = "IBKRQ4_OCC"

      {pid, run} =
        start_monitor(version, contract_key("IBKRQ4"),
          pricing_backend: :ibkr_live,
          occ_symbol: occ_symbol
        )

      await_ibkr_live(occ_symbol)

      broadcast_option_greeks(occ_symbol, %{
        implied_vol: 0.30,
        delta: 0.55,
        opt_price: 6.25,
        gamma: 0.02,
        vega: 0.15,
        theta: -0.03,
        und_price: 150.0
      })

      sync(pid)
      broadcast_underlying_price("IBKRQ4", 150.0)
      sync(pid)

      [fill] = Sim.list_sim_fills(run)
      assert Decimal.equal?(fill.fill_price, Decimal.new("6.25"))
      assert fill.pricing_snapshot["fill_basis"] == "model_price"
      assert fill.pricing_snapshot["fill_slippage"] == "0"
    end

    test "ignores an inverted quote rather than filling at a nonsense price" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      occ_symbol = "IBKRQ5_OCC"

      {pid, run} =
        start_monitor(version, contract_key("IBKRQ5"),
          pricing_backend: :ibkr_live,
          occ_symbol: occ_symbol
        )

      await_ibkr_live(occ_symbol)

      broadcast_option_greeks(occ_symbol, %{
        implied_vol: 0.30,
        delta: 0.55,
        opt_price: 6.25,
        gamma: 0.02,
        vega: 0.15,
        theta: -0.03,
        und_price: 150.0
      })

      # Crossed book: ask below bid. Must not be used.
      broadcast_option_quote(occ_symbol, %{bid: 7.00, bid_size: 10})
      broadcast_option_quote(occ_symbol, %{ask: 5.00, ask_size: 10})
      sync(pid)

      broadcast_underlying_price("IBKRQ5", 150.0)
      sync(pid)

      [fill] = Sim.list_sim_fills(run)
      assert fill.pricing_snapshot["fill_basis"] == "model_price"
      assert Decimal.equal?(fill.fill_price, Decimal.new("6.25"))
    end

    test "subscribes with underlying_symbol set to the plain ticker, not just occ_symbol" do
      # trading_hub's subscribe_symbol/3 sends `contract` straight through
      # as the wire Contract fields — occ_symbol is purely trading_hub's
      # own tracking key/PubSub topic, never resolvable by TWS as an OPT
      # symbol on its own (confirmed via trading_hub's own PR #105, which
      # now rejects a bare-ticker occ_symbol reused across sec_types).
      # HubClient isn't started in test env, so the subscribe always fails,
      # and IBKRLive's failure log includes the contract map it sent.
      # Asserting on that line shows what this monitor tried to send
      # without a live trading_hub connection. (Before ib_portfolio 8ac354d
      # this relied on the GenServer.call exit reason carrying call_hub's
      # args; call_hub now runs in the caller, so that no longer happens.)
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      symbol = "IBKRLIVE5"
      occ_symbol = "IBKRLIVE5_OCC"
      key = contract_key(symbol)

      log =
        capture_log(fn ->
          start_monitor(version, key, pricing_backend: :ibkr_live, occ_symbol: occ_symbol)
          Process.sleep(50)
        end)

      assert log =~ "underlying_symbol: \"#{symbol}\""
    end

    test "snapshot reports ibkr_live_subscribed?: false when the real subscribe RPC fails, without crashing the monitor" do
      # HubClient isn't started in test env (config :start_hub_client,
      # false), so the real trading_hub subscribe_symbol/3 RPC always
      # fails here — this asserts the "log and continue" precedent (see
      # IBKRLive's own moduledoc) surfaces as a readable status rather
      # than either crashing this monitor or silently claiming a live
      # subscription that doesn't exist.
      version = version_fixture(%{})
      symbol = "IBKRLIVE4"
      occ_symbol = "IBKRLIVE4_OCC"
      key = contract_key(symbol)

      {pid, _run} =
        start_monitor(version, key, pricing_backend: :ibkr_live, occ_symbol: occ_symbol)

      assert Process.alive?(pid)
      assert ContractMonitor.snapshot(pid).ibkr_live_subscribed? == false
    end

    test "raises if :occ_symbol is missing for :ibkr_live" do
      version = version_fixture(%{})
      key = contract_key("IBKRLIVE3")

      {:ok, run} =
        Sim.open_sim_run(version, %{
          symbol: "IBKRLIVE3",
          expiry: "20271231",
          strike: Decimal.new("150.00"),
          right: "C",
          multiplier: 100,
          direction: "long"
        })

      assert {:error, {{%ArgumentError{}, _init_stacktrace}, _child_spec}} =
               start_supervised(
                 {ContractMonitor,
                  sim_run_id: run.id,
                  contract_key: key,
                  strategy_version: version,
                  direction: "long",
                  quantity: 1,
                  pricing_backend: :ibkr_live}
               )
    end
  end

  describe "trading_signal integration" do
    setup do
      SignalBusTest.reset()
      :ok
    end

    test "resolves and subscribes to every signal referenced in entry/exit rules on init" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "vix_last", "op" => "gt", "value" => 20},
          "exit" => %{"signal" => "spy_trend_score", "op" => "lt", "value" => 0}
        })

      key = contract_key("SIGNALTEST1")
      {_pid, _run} = start_monitor(version, key)

      assert Enum.sort(SignalBusTest.requested_names()) == ["spy_trend_score", "vix_last"]
    end

    test "a received signal value is merged into the rule-evaluation snapshot on the next price tick" do
      SignalBusTest.stub_topic("vix_last", "signals:vix_last_test_topic")

      version =
        version_fixture(%{
          "entry" => %{"signal" => "vix_last", "op" => "gt", "value" => 20}
        })

      symbol = "SIGNALTEST2"
      key = contract_key(symbol)
      {pid, run} = start_monitor(version, key)

      # Give init/1's subscribe_to_signals/1 a moment to run before
      # broadcasting — it happens synchronously in init, but
      # start_supervised/1 itself already waits for init/1 to return, so
      # this subscription is guaranteed to exist by the time start_monitor
      # returns.
      Phoenix.PubSub.broadcast(
        TradingSignal.PubSub,
        "signals:vix_last_test_topic",
        {:signal, "vix_last_test_topic", 25.0}
      )

      Process.sleep(30)

      # Entry rule isn't satisfied yet — the signal value alone doesn't
      # trigger evaluation, same as an IBKRLive greeks tick.
      assert ContractMonitor.snapshot(pid).position_open? == false

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open? == true
      assert Sim.list_sim_fills(run) |> length() == 1
    end

    # trading_signal broadcasts {:signal_cleared, canonical} when a value
    # goes away. Before this clause existed the last value stayed cached
    # forever, so a rule on a stale or failed feed kept firing.
    test "a cleared signal is dropped, so a rule on it fails closed" do
      SignalBusTest.stub_topic("vix_last", "signals:vix_last_cleared_topic")

      version =
        version_fixture(%{
          "entry" => %{"signal" => "vix_last", "op" => "gt", "value" => 20}
        })

      symbol = "SIGNALCLEARED1"
      {pid, run} = start_monitor(version, contract_key(symbol))

      Phoenix.PubSub.broadcast(
        TradingSignal.PubSub,
        "signals:vix_last_cleared_topic",
        {:signal, "vix_last_cleared_topic", 25.0}
      )

      Phoenix.PubSub.broadcast(
        TradingSignal.PubSub,
        "signals:vix_last_cleared_topic",
        {:signal_cleared, "vix_last_cleared_topic"}
      )

      Process.sleep(30)
      refute Map.has_key?(:sys.get_state(pid).last_signal_values, "vix_last")

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      refute ContractMonitor.snapshot(pid).position_open?
      assert Sim.list_sim_fills(run) == []
    end

    # Healthy input: a value that arrives again after a clear is used.
    test "a signal that returns after a clear is used again" do
      SignalBusTest.stub_topic("vix_last", "signals:vix_last_returns_topic")

      version =
        version_fixture(%{
          "entry" => %{"signal" => "vix_last", "op" => "gt", "value" => 20}
        })

      symbol = "SIGNALCLEARED2"
      {pid, _run} = start_monitor(version, contract_key(symbol))

      for msg <- [
            {:signal, "vix_last_returns_topic", 25.0},
            {:signal_cleared, "vix_last_returns_topic"},
            {:signal, "vix_last_returns_topic", 26.0}
          ],
          do:
            Phoenix.PubSub.broadcast(TradingSignal.PubSub, "signals:vix_last_returns_topic", msg)

      Process.sleep(30)
      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open?
    end

    test "a Decimal-valued signal doesn't crash entry — persisted snapshot stores it as a string" do
      # Confirmed live 2026-09-15: a real trading_signal broadcast can
      # carry a Decimal (RuleEngine.evaluate/2's own type spec explicitly
      # allows Decimal.t() | number()), which crashed submit_entry/2's
      # Jason-backed entry_snapshot persistence outright
      # (Protocol.UndefinedError, Jason.Encoder not implemented for
      # Decimal) — this monitor died the instant a real entry fired.
      SignalBusTest.stub_topic("vix_last", "signals:vix_last_decimal_topic")

      version =
        version_fixture(%{
          "entry" => %{"signal" => "vix_last", "op" => "gt", "value" => 20}
        })

      symbol = "SIGNALDECIMAL1"
      key = contract_key(symbol)
      {pid, run} = start_monitor(version, key)

      Phoenix.PubSub.broadcast(
        TradingSignal.PubSub,
        "signals:vix_last_decimal_topic",
        {:signal, "vix_last_decimal_topic", Decimal.new("25.5")}
      )

      Process.sleep(30)
      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      assert Process.alive?(pid)
      assert ContractMonitor.snapshot(pid).position_open? == true

      [fill] = Sim.list_sim_fills(run)
      updated_run = Sim.get_sim_run!(run.id)
      assert updated_run.entry_snapshot["vix_last"] == "25.5"
      assert fill.kind == "entry"
    end

    test "re-subscribes on :trading_signal_connected" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "vix_last", "op" => "gt", "value" => 20}
        })

      key = contract_key("SIGNALTEST3")
      {pid, _run} = start_monitor(version, key)

      SignalBusTest.reset()
      send(pid, :trading_signal_connected)
      Process.sleep(30)

      assert SignalBusTest.requested_names() == ["vix_last"]
    end
  end

  describe "derived_values/5 (spread, theta %, lambda)" do
    # Live SPY 20261120 765C, 2026-09-24 after the close.
    test "computes decay and leverage from a live-shaped tick" do
      v = ContractMonitor.derived_values(20.73, 766.52, 0.5737, -0.1988, nil)

      assert_in_delta v["run_theta_pct"], -0.959, 0.001
      assert_in_delta v["run_lambda"], 21.21, 0.01
      refute Map.has_key?(v, "run_spread")
    end

    test "spread in dollars and as a % of mid from a two-sided quote" do
      v = ContractMonitor.derived_values(20.73, 766.52, 0.57, -0.2, %{bid: 20.70, ask: 20.76})

      assert_in_delta v["run_spread"], 0.06, 1.0e-9
      assert_in_delta v["run_spread_pct"], 0.2894, 0.0001
    end

    # IBKR sends bid/ask -1.0 when the book is closed: no market, which
    # must not read as a (negative or zero) spread.
    test "a closed-book quote yields no spread keys" do
      v = ContractMonitor.derived_values(20.73, 766.52, 0.57, -0.2, %{bid: -1.0, ask: -1.0})

      refute Map.has_key?(v, "run_spread")
      refute Map.has_key?(v, "run_spread_pct")
    end

    test "missing inputs omit the key rather than zero it" do
      assert ContractMonitor.derived_values(nil, 766.52, 0.57, -0.2, nil) == %{}
      assert ContractMonitor.derived_values(0.0, 766.52, 0.57, -0.2, nil) == %{}

      v = ContractMonitor.derived_values(20.73, nil, 0.57, nil, nil)
      assert v == %{}
    end
  end

  describe "expiry window and quote parity (trading_live D2/D3)" do
    test "days_to_expiry/2 counts calendar days on the given date" do
      assert ContractMonitor.days_to_expiry("20261120", ~D[2026-11-19]) == 1
      assert ContractMonitor.days_to_expiry("20261120", ~D[2026-11-20]) == 0
      assert ContractMonitor.days_to_expiry("20261120", ~D[2026-09-24]) == 57
    end

    test "a flat monitor does not enter inside its expiry window" do
      tomorrow =
        DateTime.now!("America/New_York")
        |> DateTime.to_date()
        |> Date.add(1)
        |> Calendar.strftime("%Y%m%d")

      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 0}
        })

      {pid, run} = start_monitor(version, {"EXPWIN1", tomorrow, Decimal.new("150.00"), "C"})

      broadcast_underlying_price("EXPWIN1", 150.0)
      sync(pid)

      refute ContractMonitor.snapshot(pid).position_open?
      assert Sim.list_sim_fills(run) == []
    end

    # Found in review: `dte <= nil` is true in Erlang term order, so a nil
    # cutoff must not silently block every entry.
    test "a nil expiry_close_dte does not block entries" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 0}
        })

      {pid, _run} = start_monitor(version, contract_key("EXPWIN3"), expiry_close_dte: nil)

      broadcast_underlying_price("EXPWIN3", 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open?
    end

    # Must not fire on healthy input: two days out still enters.
    test "a flat monitor two days before expiry still enters" do
      two_days =
        DateTime.now!("America/New_York")
        |> DateTime.to_date()
        |> Date.add(2)
        |> Calendar.strftime("%Y%m%d")

      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 0}
        })

      {pid, _run} = start_monitor(version, {"EXPWIN2", two_days, Decimal.new("150.00"), "C"})

      broadcast_underlying_price("EXPWIN2", 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open?
    end
  end

  describe "entry_guard_hit/4 (shared with ComboMonitor)" do
    defp dd(s), do: Decimal.new(s)

    defp guard(dir, price, stop, tp, mark),
      do:
        ContractMonitor.entry_guard_hit(
          dir,
          dd(price),
          {stop && dd(stop), tp && dd(tp), %{}},
          mark && dd(mark)
        )

    test "a long whose price is through, or within a quarter of, the stop is refused" do
      # Fill 6.50, stop 5.85: guard level 6.0125.
      assert {"stop", _} = guard("long", "6.50", "5.85", "7.80", "5.80")
      assert {"stop", _} = guard("long", "6.50", "5.85", "7.80", "6.00")
      assert guard("long", "6.50", "5.85", "7.80", "6.05") == nil
    end

    # Review example: a credit sold at 1.00 against a 1.12 net leg price,
    # SL10 stop 1.10 (guard level 1.075).
    test "a credit spread whose net price is at its stop is refused" do
      assert {"stop", _} = guard("short", "1.00", "1.10", "0.50", "1.12")
      assert {"stop", _} = guard("short", "1.00", "1.10", "0.50", "1.08")
      assert guard("short", "1.00", "1.10", "0.50", "1.07") == nil
    end

    test "a target already reached at entry is refused too" do
      # Short, credit 1.00, TP5 at 0.95: guard level 0.9625.
      assert {"take-profit", _} = guard("short", "1.00", "1.50", "0.95", "0.96")
      assert guard("short", "1.00", "1.50", "0.95", "0.97") == nil
    end

    # Must not fire on healthy input: no levels, or no price to check.
    test "no levels or no mark never refuses" do
      assert guard("long", "6.50", nil, nil, "1.00") == nil
      assert guard("long", "6.50", "5.85", "7.80", nil) == nil
    end
  end

  describe "stop loss / take profit (params.risk_controls)" do
    @risk %{
      "method" => "percent_of_entry",
      "stop_loss_percent" => 15,
      "take_profit_percent" => 25
    }
    @always_in %{"signal" => "run_underlying_price", "op" => "gt", "value" => 0}
    @never_out %{"signal" => "run_underlying_price", "op" => "lt", "value" => 0}

    defp risk_version(params) do
      version_fixture(%{"entry" => @always_in, "exit" => @never_out}, params)
    end

    # Enter at spot 150 (Black-Scholes, deterministic), then move spot.
    defp enter_then_move(symbol, params, new_spot) do
      {pid, run} = start_monitor(risk_version(params), contract_key(symbol))
      broadcast_underlying_price(symbol, 150.0)
      sync(pid)
      assert ContractMonitor.snapshot(pid).position_open?
      broadcast_underlying_price(symbol, new_spot)
      sync(pid)
      {pid, Sim.get_sim_run!(run.id)}
    end

    test "sets and persists the levels at entry" do
      {pid, run} = start_monitor(risk_version(%{"risk_controls" => @risk}), contract_key("SLTP0"))
      broadcast_underlying_price("SLTP0", 150.0)
      sync(pid)

      run = Sim.get_sim_run!(run.id)

      assert Decimal.equal?(
               run.stop_loss_price,
               Decimal.mult(run.entry_price, Decimal.new("0.85"))
             )

      assert Decimal.equal?(
               run.take_profit_price,
               Decimal.mult(run.entry_price, Decimal.new("1.25"))
             )
    end

    test "a large adverse move exits with stop_loss" do
      {pid, run} = enter_then_move("SLTP1", %{"risk_controls" => @risk}, 120.0)
      refute ContractMonitor.snapshot(pid).position_open?
      assert run.exit_reason == "stop_loss"
    end

    test "a large favorable move exits with take_profit" do
      {pid, run} = enter_then_move("SLTP2", %{"risk_controls" => @risk}, 185.0)
      refute ContractMonitor.snapshot(pid).position_open?
      assert run.exit_reason == "take_profit"
    end

    # A stop is risk control: min_hold only suppresses the RULE exit.
    test "the stop fires even inside min_hold_seconds" do
      {_pid, run} =
        enter_then_move("SLTP3", %{"risk_controls" => @risk, "min_hold_seconds" => 3600}, 120.0)

      assert run.exit_reason == "stop_loss"
    end

    test "stop_arm_seconds holds the stop until it has elapsed" do
      {pid, run} =
        enter_then_move(
          "SLTPARM1",
          %{"risk_controls" => @risk, "stop_arm_seconds" => 3600},
          120.0
        )

      assert ContractMonitor.snapshot(pid).position_open?
      assert run.status == "open"
    end

    test "stop_arm_seconds never delays the take-profit" do
      {pid, run} =
        enter_then_move(
          "SLTPARM2",
          %{"risk_controls" => @risk, "stop_arm_seconds" => 3600},
          185.0
        )

      refute ContractMonitor.snapshot(pid).position_open?
      assert run.exit_reason == "take_profit"
    end

    test "stop_arm_seconds of 0 leaves the stop live at once" do
      {_pid, run} =
        enter_then_move("SLTPARM3", %{"risk_controls" => @risk, "stop_arm_seconds" => 0}, 120.0)

      assert run.exit_reason == "stop_loss"
    end

    # Must NOT fire on healthy input: TradingCore.RiskControls defaults to
    # 5%/10% for a missing config, and that must never reach a version
    # without risk_controls.
    test "a version without risk_controls gets no stop, even on a large move" do
      {pid, run} = enter_then_move("SLTP4", %{}, 120.0)

      assert ContractMonitor.snapshot(pid).position_open?
      assert run.status == "open"
      assert run.stop_loss_price == nil
    end

    # Found in review: like a rule exit, a stop only acts in session.
    test "no stop exit while the exchange session is closed" do
      exchange = closed_exchange_fixture()
      version = risk_version(%{"risk_controls" => @risk})

      {pid, run} =
        start_monitor(version, contract_key("SLTP6"), exchange: exchange, position_open?: false)

      :sys.replace_state(pid, fn st ->
        %{
          st
          | position_open?: true,
            stop_loss_price: Decimal.new("1000.00"),
            take_profit_price: Decimal.new("2000.00")
        }
      end)

      broadcast_underlying_price("SLTP6", 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open?
      assert Sim.get_sim_run!(run.id).status == "open"
    end

    test "a small move inside the band keeps the position" do
      {pid, run} = enter_then_move("SLTP5", %{"risk_controls" => @risk}, 150.5)
      assert ContractMonitor.snapshot(pid).position_open?
      assert run.status == "open"
    end

    # Without an explicit buffer RoundNumbers only snaps to the cent, so
    # these pin that the take-profit really moves (found after #96).
    test "round_number_take_profit pulls a target 0-2 cents above a nickel to 1 cent below" do
      tp = fn level, dir ->
        ContractMonitor.round_number_take_profit(Decimal.new(level), Decimal.new("4.00"), dir)
        |> Decimal.to_string()
      end

      assert tp.("5.00", "long") == "4.99"
      assert tp.("5.01", "long") == "4.99"
      assert tp.("5.02", "long") == "4.99"
      # Outside the $0.02 buffer: left where it is.
      assert tp.("5.03", "long") == "5.03"
      assert tp.("5.04", "long") == "5.04"
    end

    test "volatility_multiple sizes the levels from the premium's daily vol" do
      vol = %{
        "method" => "volatility_multiple",
        "sl_vol_mult" => 0.5,
        "tp_vol_mult" => 1.0,
        "stop_loss_percent" => 15,
        "take_profit_percent" => 25
      }

      {pid, run} = start_monitor(risk_version(%{"risk_controls" => vol}), contract_key("VOLM1"))
      broadcast_underlying_price("VOLM1", 150.0)
      sync(pid)

      run = Sim.get_sim_run!(run.id)
      daily = ContractMonitor.snapshot(pid).last_snapshot["run_premium_daily_vol"]
      assert is_float(daily) and daily > 0

      assert run.context["risk_method"] == "volatility_multiple"
      assert run.context["risk_fallback_reason"] == nil
      assert_in_delta run.context["premium_daily_vol"], daily, 1.0e-9

      entry = Decimal.to_float(run.entry_price)
      assert_in_delta Decimal.to_float(run.stop_loss_price), entry * (1 - 0.5 * daily), 1.0e-6
      assert_in_delta Decimal.to_float(run.take_profit_price), entry * (1 + 1.0 * daily), 1.0e-6
      # Not the 15% / 25% fallback.
      refute_in_delta Decimal.to_float(run.stop_loss_price), entry * 0.85, 1.0e-6
    end

    # "atr": k underlying ATRs, carried into premium by the entry delta.
    # The ATR source is stubbed (no trading_signal node in tests).
    defmodule StubAtr do
      def lookup(_symbol, _period), do: :persistent_term.get({__MODULE__, :reply}, :miss)
    end

    defp with_stub_atr(reply, fun) do
      :persistent_term.put({StubAtr, :reply}, reply)
      Application.put_env(:trading_options_sim, :daily_atr_source, StubAtr)

      try do
        fun.()
      after
        Application.delete_env(:trading_options_sim, :daily_atr_source)
        :persistent_term.erase({StubAtr, :reply})
      end
    end

    @atr %{
      "method" => "atr",
      "sl_atr_mult" => 0.5,
      "tp_atr_mult" => 1.0,
      "stop_loss_percent" => 15,
      "take_profit_percent" => 25
    }

    test "atr sizes the levels from the underlying's ATR times the entry delta" do
      with_stub_atr({:ok, %{atr: Decimal.new("3.0")}}, fn ->
        {pid, run} = start_monitor(risk_version(%{"risk_controls" => @atr}), contract_key("ATR1"))
        broadcast_underlying_price("ATR1", 150.0)
        sync(pid)

        run = Sim.get_sim_run!(run.id)
        delta = abs(ContractMonitor.snapshot(pid).last_snapshot["run_delta"])
        entry = Decimal.to_float(run.entry_price)

        assert run.context["risk_method"] == "atr"
        assert run.context["atr"] == 3.0
        assert run.context["risk_fallback_reason"] == nil
        assert_in_delta run.context["atr_premium_daily_vol"], 3.0 * delta / entry, 1.0e-6
        # A 0.5-ATR move in the stock is 1.5 * delta of premium.
        assert_in_delta Decimal.to_float(run.stop_loss_price), entry - 0.5 * 3.0 * delta, 1.0e-6
        assert_in_delta Decimal.to_float(run.take_profit_price), entry + 1.0 * 3.0 * delta, 1.0e-6
        refute_in_delta Decimal.to_float(run.stop_loss_price), entry * 0.85, 1.0e-6
      end)
    end

    # Must not fire on healthy input: no ATR is not "no stop" -- the
    # version's own percents apply, and the run records why.
    test "atr falls back to the version's percents when no ATR is available" do
      with_stub_atr(:miss, fn ->
        {pid, run} = start_monitor(risk_version(%{"risk_controls" => @atr}), contract_key("ATR2"))
        broadcast_underlying_price("ATR2", 150.0)
        sync(pid)

        run = Sim.get_sim_run!(run.id)
        assert run.context["risk_method"] == "percent_of_entry"
        assert run.context["risk_fallback_reason"] == "no_atr"

        assert Decimal.equal?(
                 run.stop_loss_price,
                 Decimal.mult(run.entry_price, Decimal.new("0.85"))
               )
      end)
    end

    test "round_numbers applies the adjustment to the entry's take profit" do
      risk = Map.put(@risk, "round_numbers", true)
      {pid, run} = start_monitor(risk_version(%{"risk_controls" => risk}), contract_key("SLTP7"))
      broadcast_underlying_price("SLTP7", 150.0)
      sync(pid)

      run = Sim.get_sim_run!(run.id)
      raw = Decimal.mult(run.entry_price, Decimal.new("1.25"))

      assert Decimal.equal?(
               run.take_profit_price,
               ContractMonitor.round_number_take_profit(raw, run.entry_price, "long")
             )
    end
  end

  describe "regime ordinals (regime_trend_ordinal / regime_vol_ordinal)" do
    setup do
      TradingOptionsSim.RegimeCache.put(nil)
      on_exit(fn -> TradingOptionsSim.RegimeCache.put(nil) end)
    end

    @against_down %{"signal" => "regime_trend_ordinal", "op" => "lt", "value" => -0.5}

    test "a rule on the regime enters only when the regime matches" do
      version = version_fixture(%{"entry" => @against_down})

      TradingOptionsSim.RegimeCache.put(%{trend_state: :up, vol_state: :calm})
      {pid, _run} = start_monitor(version, contract_key("REGIME1"))
      broadcast_underlying_price("REGIME1", 150.0)
      sync(pid)

      snap = ContractMonitor.snapshot(pid)
      refute snap.position_open?
      assert snap.last_snapshot["regime_trend_ordinal"] == 1
      assert snap.last_snapshot["regime_vol_ordinal"] == -1

      TradingOptionsSim.RegimeCache.put(%{trend_state: :down, vol_state: :calm})
      broadcast_underlying_price("REGIME1", 150.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open?
    end

    # Fails closed: no label yet means no regime key, so no entry.
    test "no cached regime leaves the keys out and the rule never fires" do
      version = version_fixture(%{"entry" => @against_down})
      {pid, _run} = start_monitor(version, contract_key("REGIME2"))
      broadcast_underlying_price("REGIME2", 150.0)
      sync(pid)

      snap = ContractMonitor.snapshot(pid)
      refute snap.position_open?
      refute Map.has_key?(snap.last_snapshot, "regime_trend_ordinal")
    end
  end

  describe "ratchet / trailing stops (params.exit_strategy)" do
    @risk %{
      "method" => "percent_of_entry",
      "stop_loss_percent" => 15,
      "take_profit_percent" => 25
    }
    @always_in %{"signal" => "run_underlying_price", "op" => "gt", "value" => 0}
    @never_out %{"signal" => "run_underlying_price", "op" => "lt", "value" => 0}

    defp exit_version(params),
      do: version_fixture(%{"entry" => @always_in, "exit" => @never_out}, params)

    defp enter(symbol, params, opts \\ []) do
      {pid, run} = start_monitor(exit_version(params), contract_key(symbol), opts)
      broadcast_underlying_price(symbol, 150.0)
      sync(pid)
      assert ContractMonitor.snapshot(pid).position_open?
      {pid, Sim.get_sim_run!(run.id)}
    end

    defp move(pid, symbol, spot, run) do
      broadcast_underlying_price(symbol, spot)
      sync(pid)
      Sim.get_sim_run!(run.id)
    end

    # The same +23% spot move exits on take_profit without a ratchet
    # ("a large favorable move exits with take_profit" above).
    test "ratchet locks in a gain and removes the take profit, so the winner runs" do
      ratchet = %{"method" => "ratchet", "trigger_pct" => 10, "lock_pct" => 2}
      {pid, run} = enter("RATCH1", %{"risk_controls" => @risk, "exit_strategy" => ratchet})

      run = move(pid, "RATCH1", 185.0, run)

      assert ContractMonitor.snapshot(pid).position_open?
      assert run.status == "open"
      assert run.take_profit_price == nil

      assert Decimal.equal?(
               run.stop_loss_price,
               run.entry_price |> Decimal.mult(Decimal.new("1.02")) |> Decimal.round(2)
             )
    end

    test "trailing follows the premium up, and a pullback exits on stop_loss" do
      trailing = %{"method" => "trailing", "trail_pct" => 10}
      {pid, run} = enter("TRAIL1", %{"exit_strategy" => trailing})
      assert run.stop_loss_price == nil

      run = move(pid, "TRAIL1", 160.0, run)

      high =
        Decimal.new(to_string(ContractMonitor.snapshot(pid).last_snapshot["run_current_price"]))

      assert Decimal.equal?(
               run.stop_loss_price,
               high |> Decimal.mult(Decimal.new("0.9")) |> Decimal.round(2)
             )

      assert Decimal.gt?(run.stop_loss_price, run.entry_price)

      run = move(pid, "TRAIL1", 150.0, run)
      refute ContractMonitor.snapshot(pid).position_open?
      assert run.exit_reason == "stop_loss"
    end

    # stop_arm_seconds holds only the initial stop: a trail that has moved
    # the stop up is live at once, so a winner can't give back what it locked.
    test "a moved stop fires inside stop_arm_seconds" do
      trailing = %{"method" => "trailing", "trail_pct" => 10}

      {pid, run} =
        enter("TRAIL3", %{"exit_strategy" => trailing, "stop_arm_seconds" => 3600})

      run = move(pid, "TRAIL3", 160.0, run)
      assert Decimal.gt?(run.stop_loss_price, run.entry_price)

      run = move(pid, "TRAIL3", 150.0, run)
      refute ContractMonitor.snapshot(pid).position_open?
      assert run.exit_reason == "stop_loss"
    end

    # Must not fire on healthy input: a trail wider than the initial stop
    # never loosens it.
    test "a moved stop only tightens" do
      trailing = %{"method" => "trailing", "trail_pct" => 50}
      {pid, run} = enter("TRAIL2", %{"risk_controls" => @risk, "exit_strategy" => trailing})
      initial = run.stop_loss_price

      run = move(pid, "TRAIL2", 152.0, run)

      assert Decimal.equal?(run.stop_loss_price, initial)
      assert ContractMonitor.snapshot(pid).position_open?
    end

    test "no ratchet while the exchange session is closed" do
      ratchet = %{"method" => "ratchet", "trigger_pct" => 10, "lock_pct" => 2}
      version = exit_version(%{"risk_controls" => @risk, "exit_strategy" => ratchet})

      {pid, run} =
        start_monitor(version, contract_key("RATCH2"),
          exchange: closed_exchange_fixture(),
          position_open?: true,
          entry_price: Decimal.new("1.00"),
          stop_loss_price: Decimal.new("0.85"),
          take_profit_price: Decimal.new("100.00")
        )

      run = move(pid, "RATCH2", 185.0, run)

      assert run.stop_loss_price == nil
      assert Decimal.equal?(:sys.get_state(pid).take_profit_price, Decimal.new("100.00"))
    end

    test "a trailing exit is labelled stop_kind trailing, with its MFE and MAE" do
      trailing = %{"method" => "trailing", "trail_pct" => 10}
      wide = Map.put(@risk, "take_profit_percent", 200)
      {pid, run} = enter("XCUR1", %{"risk_controls" => wide, "exit_strategy" => trailing})
      assert run.context["initial_stop_loss_price"] == Decimal.to_string(run.stop_loss_price)

      move(pid, "XCUR1", 160.0, run)

      high =
        Decimal.new(to_string(ContractMonitor.snapshot(pid).last_snapshot["run_current_price"]))

      run = move(pid, "XCUR1", 150.0, run)

      assert run.exit_reason == "stop_loss"
      assert run.context["stop_kind"] == "trailing"
      assert Decimal.equal?(Decimal.new(run.context["best_premium"]), high)

      expected_mfe =
        high |> Decimal.sub(run.entry_price) |> Decimal.div(run.entry_price) |> Decimal.to_float()

      assert_in_delta run.context["mfe_pct"], expected_mfe * 100, 0.001
      # The worst premium seen is the exit tick's, still about at entry.
      worst = Decimal.new(run.context["worst_premium"])

      expected_mae =
        run.entry_price
        |> Decimal.sub(worst)
        |> Decimal.div(run.entry_price)
        |> Decimal.to_float()

      # Excursion v2: the worst premium starts at entry, so MAE is never negative.
      assert_in_delta run.context["mae_pct"], max(expected_mae * 100, 0.0), 0.001
      assert run.context["mae_pct"] >= 0
      assert run.context["excursion_version"] == 2
      assert run.context["excursion_from"] == "entry"
      # Entry-time context is kept alongside the exit additions.
      assert run.context["risk_basis"]
    end

    test "a ratchet exit is labelled stop_kind ratchet" do
      ratchet = %{"method" => "ratchet", "trigger_pct" => 10, "lock_pct" => 2}
      {pid, run} = enter("XCUR2", %{"risk_controls" => @risk, "exit_strategy" => ratchet})

      move(pid, "XCUR2", 185.0, run)
      run = move(pid, "XCUR2", 150.0, run)

      assert run.exit_reason == "stop_loss"
      assert run.context["stop_kind"] == "ratchet"
    end

    # Healthy input: a stop that never moved is the initial one, even
    # with an exit_strategy configured (this trail is wider than the stop).
    test "an unmoved stop is labelled stop_kind initial" do
      trailing = %{"method" => "trailing", "trail_pct" => 50}
      {pid, run} = enter("XCUR3", %{"risk_controls" => @risk, "exit_strategy" => trailing})

      run = move(pid, "XCUR3", 120.0, run)

      assert run.exit_reason == "stop_loss"
      assert run.context["stop_kind"] == "initial"
      assert run.context["mae_pct"] >= 15
    end

    test "a take-profit exit records the excursion but no stop_kind" do
      {pid, run} = enter("XCUR4", %{"risk_controls" => @risk})

      run = move(pid, "XCUR4", 185.0, run)

      assert run.exit_reason == "take_profit"
      refute Map.has_key?(run.context, "stop_kind")
      assert run.context["mfe_pct"] >= 25
    end

    # A resumed monitor lost the extremes before the restart, and a run
    # entered before the initial stop was recorded can't be classified.
    test "a resumed position's excursion is partial and its stop kind unknown" do
      version = exit_version(%{"risk_controls" => @risk})

      {pid, run} =
        start_monitor(version, contract_key("XCUR5"),
          position_open?: true,
          entry_price: Decimal.new("50.00"),
          stop_loss_price: Decimal.new("42.50")
        )

      run = move(pid, "XCUR5", 120.0, run)

      assert run.exit_reason == "stop_loss"
      assert run.context["excursion_from"] == "restart"
      assert run.context["stop_kind"] == "unknown"
    end

    # SimActivator resumes a held position with its entry price and
    # persisted levels; the moved stop keeps working from there.
    test "a resumed position keeps moving its stop" do
      trailing = %{"method" => "trailing", "trail_pct" => 10}
      version = exit_version(%{"exit_strategy" => trailing})

      {pid, run} =
        start_monitor(version, contract_key("TRAIL3"),
          position_open?: true,
          entry_price: Decimal.new("0.50"),
          stop_loss_price: Decimal.new("0.45")
        )

      run = move(pid, "TRAIL3", 160.0, run)

      assert Decimal.gt?(run.stop_loss_price, Decimal.new("0.45"))
    end

    # 2026-11-02: monitors crashed mid-position and their supervisor
    # restarted them from the activation-time opts (flat), so the open
    # runs were never exited.
    test "a monitor restarted after a crash resumes its open position" do
      trailing = %{"method" => "trailing", "trail_pct" => 10}
      {pid, run} = enter("CRASH1", %{"exit_strategy" => trailing})
      key = contract_key("CRASH1")
      run = move(pid, "CRASH1", 160.0, run)
      assert run.stop_loss_price

      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      new_pid = await_restart(run.strategy_version_id, key, pid)
      assert ContractMonitor.snapshot(new_pid).position_open?

      run = move(new_pid, "CRASH1", 150.0, run)
      assert run.status == "closed"
      assert run.exit_reason == "stop_loss"
    end

    test "a stale position flag pointing at a closed run starts flat" do
      version = exit_version(%{})
      key = contract_key("CRASH2")
      {symbol, expiry, strike, right} = key

      {:ok, closed} =
        Sim.open_sim_run(version, %{
          symbol: symbol,
          expiry: expiry,
          strike: strike,
          right: right,
          multiplier: 100,
          direction: "long"
        })

      {:ok, _} = Sim.close_run_without_entry(closed, "manual_no_entry")

      {pid, _run} =
        start_monitor(version, key,
          sim_run_id: closed.id,
          position_open?: true,
          entry_price: Decimal.new("5.00")
        )

      refute ContractMonitor.snapshot(pid).position_open?
    end

    # While the open-run read is failing (database down), the opts'
    # position flag may be stale, so the monitor must neither enter nor
    # force-close until the retry succeeds.
    test "nothing trades while the open-run read is pending" do
      {pid, run} = start_monitor(exit_version(%{}), contract_key("CRASH3"))
      :sys.replace_state(pid, &%{&1 | resume_pending?: true})

      broadcast_underlying_price("CRASH3", 150.0)
      sync(pid)
      refute ContractMonitor.snapshot(pid).position_open?
      assert Sim.list_sim_fills(run) == []

      send(pid, :resume_from_db)
      broadcast_underlying_price("CRASH3", 150.0)
      sync(pid)
      assert ContractMonitor.snapshot(pid).position_open?
    end

    defp await_restart(version_id, key, old_pid, tries \\ 50) do
      case ContractMonitor.whereis(version_id, key) do
        pid when is_pid(pid) and pid != old_pid ->
          pid

        _ when tries > 0 ->
          Process.sleep(20)
          await_restart(version_id, key, old_pid, tries - 1)

        _ ->
          flunk("monitor was not restarted")
      end
    end
  end

  describe "signal subscriptions across reconnects" do
    # Phoenix.PubSub.subscribe/2 is not idempotent. On 2026-09-24, 83
    # signal topics were held twice across 75 monitors after one
    # trading_signal restart, so every signal tick arrived twice.
    test "repeated :trading_signal_connected subscribes each topic exactly once" do
      name = "once_signal_#{System.unique_integer([:positive])}"
      topic = "signals:" <> name

      version =
        version_fixture(%{"entry" => %{"signal" => name, "op" => "gt", "value" => 1}})

      {pid, _run} = start_monitor(version, contract_key("SIGONCE1"))

      for _ <- 1..3, do: send(pid, :trading_signal_connected)
      sync(pid)

      count =
        TradingSignal.PubSub
        |> Registry.keys(pid)
        |> Enum.count(&(&1 == topic))

      assert count == 1
    end
  end

  describe "force_close/2" do
    test "flattens an open position and returns :ok" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      symbol = "FORCECLOSE1"
      key = contract_key(symbol)
      {pid, run} = start_monitor(version, key)

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)
      assert ContractMonitor.snapshot(pid).position_open? == true

      assert :ok = ContractMonitor.force_close(pid, :manual)

      assert ContractMonitor.snapshot(pid).position_open? == false
      closed_run = Sim.get_sim_run!(run.id)
      assert closed_run.status == "closed"
      assert closed_run.exit_reason == "manual"
    end

    test "is a no-op on a flat monitor" do
      version = version_fixture(%{})
      key = contract_key("FORCECLOSE2")
      {pid, run} = start_monitor(version, key)

      assert :ok = ContractMonitor.force_close(pid, :manual)

      assert ContractMonitor.snapshot(pid).position_open? == false
      assert Sim.get_sim_run!(run.id).status == "open"
    end

    test "is a no-op when no snapshot has been priced yet, even with position_open?: true" do
      version = version_fixture(%{})
      key = contract_key("FORCECLOSE3")

      {:ok, run} =
        Sim.open_sim_run(version, %{
          symbol: "FORCECLOSE3",
          expiry: "20271231",
          strike: Decimal.new("150.00"),
          right: "C",
          multiplier: 100,
          direction: "long"
        })

      {:ok, pid} =
        start_supervised(
          {ContractMonitor,
           sim_run_id: run.id,
           contract_key: key,
           strategy_version: version,
           direction: "long",
           quantity: 1,
           position_open?: true,
           exchange: always_open_exchange_fixture()}
        )

      assert :ok = ContractMonitor.force_close(pid, :manual)

      assert Sim.get_sim_run!(run.id).status == "open"
    end
  end

  # trading_live PR #393 parity (2026-11-18): IBKR sent SPY Jan-15 735P
  # model ticks computed off a frozen underlying (und_price 734.33, SPY
  # ~730.3) all morning, so opt_price sat ~1.00 under the bid.
  describe "price_source/3 (mark at the quote mid when the model can't be trusted)" do
    defp tick(price, und, quote) do
      %{price: price, underlying_price: und, quote: quote}
    end

    @book %{bid: 5.0, ask: 5.5}

    test "a healthy model inside the book is used as is" do
      assert ContractMonitor.price_source(tick(5.2, 730.0, @book), true, 730.3) == {:model, nil}
    end

    # The gate must not fire on healthy input: a small und gap is normal.
    test "an und_price within 0.3% of the live underlying is not a gap" do
      assert ContractMonitor.price_source(tick(5.2, 730.0, @book), true, 731.5) == {:model, nil}
    end

    test "a model price outside the book marks at the mid without blocking entries" do
      source = ContractMonitor.price_source(tick(4.2, 730.0, @book), true, 730.0)
      assert source == {:quote_mid, :outside_quote}
      refute ContractMonitor.entry_blocking?(source)
      assert ContractMonitor.mark_price(tick(4.2, 730.0, @book), source) == 5.25
    end

    test "an und_price more than 0.3% off marks at the mid and blocks entries" do
      source = ContractMonitor.price_source(tick(5.2, 734.33, @book), true, 730.3)
      assert source == {:quote_mid, :underlying_gap}
      assert ContractMonitor.entry_blocking?(source)
    end

    test "an und gap with no usable quote keeps the model price but still blocks entries" do
      for quote <- [nil, %{bid: 0.0, ask: 5.5}, %{bid: 5.6, ask: 5.5}] do
        source = ContractMonitor.price_source(tick(5.2, 734.33, quote), true, 730.3)
        assert source == {:model, :underlying_gap}
        assert ContractMonitor.entry_blocking?(source)
        assert ContractMonitor.mark_price(tick(5.2, 734.33, quote), source) == 5.2
      end
    end

    test "a stale model with a usable quote marks at the mid" do
      assert ContractMonitor.price_source(tick(5.2, 730.0, @book), false, 730.0) ==
               {:quote_mid, :stale}
    end

    test "a stale model with no quote is left to the staleness gate" do
      assert ContractMonitor.price_source(tick(5.2, 730.0, nil), false, 730.0) == {:model, nil}
    end

    test "no live underlying skips the gap test" do
      assert ContractMonitor.price_source(tick(5.2, 734.33, @book), true, nil) == {:model, nil}
    end

    # trading_live PR #405 (2026-11-23): IBKR froze the SPY chain's model
    # at und_price 723.84 with SPY ~726.40. The gap must win over an
    # off-book price, or the reason flips as the model crosses the bid.
    test "an underlying gap wins over an off-book model price" do
      t = tick(18.42, 723.84, %{bid: 18.70, ask: 18.95})
      source = ContractMonitor.price_source(t, true, 726.40)
      assert source == {:quote_mid, :underlying_gap}
      assert ContractMonitor.entry_blocking?(source)
      assert ContractMonitor.mark_price(t, source) == 18.825

      inside = tick(18.42, 723.84, %{bid: 18.30, ask: 18.60})
      assert ContractMonitor.price_source(inside, true, 726.40) == {:quote_mid, :underlying_gap}
    end

    test "without a gap, the 11-23 ticks classify as before" do
      assert ContractMonitor.price_source(
               tick(18.42, 723.84, %{bid: 18.70, ask: 18.95}),
               true,
               724.0
             ) ==
               {:quote_mid, :outside_quote}

      assert ContractMonitor.price_source(
               tick(18.42, 723.84, %{bid: 18.30, ask: 18.60}),
               true,
               724.0
             ) ==
               {:model, nil}
    end

    test "a locked book (ask == bid) is usable, as in trading_live" do
      assert ContractMonitor.price_source(tick(4.0, 730.0, %{bid: 5.0, ask: 5.0}), true, 730.0) ==
               {:quote_mid, :outside_quote}
    end
  end

  describe "mid marking on the :ibkr_live backend" do
    defp polygon_trade(symbol, last) do
      :ok = TradingOptionsSim.PolygonRelay.watch(symbol)

      msg =
        %{
          type: :price,
          source: :polygon,
          symbol: symbol,
          data: %{last: Decimal.new(last)},
          metadata: %{source: "polygon.io", data_type: :ws_trade}
        }
        |> Map.put(:__struct__, TradingHub.Message)

      Phoenix.PubSub.broadcast(
        TradingHub.PubSub,
        TradingContract.Topics.prices_polygon(symbol),
        msg
      )

      _ = TradingOptionsSim.PolygonRelay.watching()
    end

    test "an off-book model price enters, with run_current_price at the quote mid" do
      {pid, run} = start_live("MID1", "MID1_OCC")
      broadcast_aged("MID1_OCC", %{bid: 6.50, bid_size: 10}, 0)
      broadcast_aged("MID1_OCC", %{ask: 7.00, ask_size: 10}, 0)
      broadcast_aged("MID1_OCC", @greeks, 0)
      sync(pid)
      broadcast_underlying_price("MID1", 150.0)
      sync(pid)

      [fill] = Sim.list_sim_fills(run)
      assert fill.pricing_snapshot["run_current_price"] == 6.75
      assert fill.pricing_snapshot["fill_basis"] == "quote"
    end

    test "an und_price more than 0.3% from Polygon's last trade blocks the entry" do
      {pid, run} = start_live("GAP1", "GAP1_OCC")
      polygon_trade("GAP1", "149.00")
      broadcast_aged("GAP1_OCC", @greeks, 0)
      sync(pid)

      log =
        capture_log(fn ->
          broadcast_underlying_price("GAP1", 149.0)
          sync(pid)
          broadcast_underlying_price("GAP1", 149.0)
          sync(pid)
        end)

      refute ContractMonitor.snapshot(pid).position_open?
      assert Sim.list_sim_fills(run) == []
      assert length(Regex.scan(~r/model price untrusted \(underlying_gap\)/, log)) == 1
    end

    # trading_live PR #405: a frozen model that is both off the
    # underlying and below the bid must block the entry, not slip through
    # as :outside_quote.
    test "a frozen model below the bid with an und gap blocks the entry" do
      {pid, run} = start_live("GAP5", "GAP5_OCC")
      polygon_trade("GAP5", "726.40")
      broadcast_aged("GAP5_OCC", %{bid: 11.55, bid_size: 10}, 0)
      broadcast_aged("GAP5_OCC", %{ask: 11.75, ask_size: 10}, 0)
      broadcast_aged("GAP5_OCC", %{@greeks | opt_price: 11.5, und_price: 723.84}, 0)
      sync(pid)

      capture_log(fn ->
        broadcast_underlying_price("GAP5", 726.40)
        sync(pid)
      end)

      snap = ContractMonitor.snapshot(pid)
      refute snap.position_open?
      assert snap.entry_blocked_reason == :underlying_gap
      assert Sim.list_sim_fills(run) == []
    end

    # trading_live PR #408: the IBKR underlying is a second live source.
    defp broadcast_underlying_aged(symbol, last, age_ms) do
      message =
        %{
          type: :price,
          symbol: symbol,
          source: :ibkr,
          data: %{last: last},
          timestamp: DateTime.add(DateTime.utc_now(), -age_ms, :millisecond)
        }
        |> Map.put(:__struct__, TradingHub.Message)

      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:#{symbol}", message)
    end

    defp frozen_spy_model(occ, bid, ask) do
      broadcast_aged(occ, %{bid: bid, bid_size: 10}, 0)
      broadcast_aged(occ, %{ask: ask, ask_size: 10}, 0)
      broadcast_aged(occ, %{@greeks | opt_price: 11.5, und_price: 723.84}, 0)
    end

    test "with no Polygon price, a fresh IBKR underlying still catches the gap" do
      {pid, run} = start_live("GAP6", "GAP6_OCC")
      frozen_spy_model("GAP6_OCC", 11.6, 11.8)
      sync(pid)

      capture_log(fn ->
        broadcast_underlying_aged("GAP6", 726.40, 0)
        sync(pid)
      end)

      snap = ContractMonitor.snapshot(pid)
      refute snap.position_open?
      assert snap.entry_blocked_reason == :underlying_gap
      assert Sim.list_sim_fills(run) == []
    end

    test "when Polygon agrees with a frozen model, the IBKR underlying's gap still blocks" do
      {pid, run} = start_live("GAP7", "GAP7_OCC")
      polygon_trade("GAP7", "723.90")
      frozen_spy_model("GAP7_OCC", 11.4, 11.6)
      sync(pid)

      capture_log(fn ->
        broadcast_underlying_aged("GAP7", 726.40, 0)
        sync(pid)
      end)

      snap = ContractMonitor.snapshot(pid)
      refute snap.position_open?
      assert snap.entry_blocked_reason == :underlying_gap
      assert Sim.list_sim_fills(run) == []
    end

    test "an IBKR underlying 45 s old doesn't count, so with no Polygon the entry goes ahead" do
      {pid, run} = start_live("GAP8", "GAP8_OCC")
      frozen_spy_model("GAP8_OCC", 11.4, 11.6)
      sync(pid)

      broadcast_underlying_aged("GAP8", 726.40, 45_000)
      sync(pid)

      assert ContractMonitor.snapshot(pid).entry_blocked_reason == nil
      assert [_fill] = Sim.list_sim_fills(run)
    end

    test "live_underlying/4 picks the source further from und_price" do
      now = DateTime.utc_now()
      tick = %{underlying_price: 723.84}
      fresh = {726.40, now}
      old = {726.40, DateTime.add(now, -45, :second)}

      assert ContractMonitor.live_underlying(tick, nil, nil, now) == nil
      assert ContractMonitor.live_underlying(tick, nil, old, now) == nil
      assert ContractMonitor.live_underlying(tick, nil, fresh, now) == 726.40
      assert ContractMonitor.live_underlying(tick, Decimal.new("723.90"), old, now) == 723.90
      assert ContractMonitor.live_underlying(tick, Decimal.new("723.90"), fresh, now) == 726.40
      assert ContractMonitor.live_underlying(tick, 689.51, fresh, now) == 689.51
    end

    test "entries resume once the und_price agrees with Polygon again" do
      {pid, run} = start_live("GAP2", "GAP2_OCC")
      polygon_trade("GAP2", "149.00")
      broadcast_aged("GAP2_OCC", @greeks, 0)
      sync(pid)

      capture_log(fn ->
        broadcast_underlying_price("GAP2", 149.0)
        sync(pid)
      end)

      assert Sim.list_sim_fills(run) == []

      broadcast_aged("GAP2_OCC", %{@greeks | und_price: 149.1}, 0)
      sync(pid)
      broadcast_underlying_price("GAP2", 149.0)
      sync(pid)

      assert [_fill] = Sim.list_sim_fills(run)

      assert ContractMonitor.snapshot(pid).entry_skips == %{
               underlying_gap: 1,
               entered_after_block: 1
             }
    end

    test "a blocked entry is counted once per entry signal, not per tick" do
      {pid, _run} = start_live("GAP3", "GAP3_OCC")
      polygon_trade("GAP3", "149.00")
      broadcast_aged("GAP3_OCC", @greeks, 0)
      sync(pid)

      capture_log(fn ->
        for _ <- 1..3 do
          broadcast_underlying_price("GAP3", 149.0)
          sync(pid)
        end
      end)

      snap = ContractMonitor.snapshot(pid)
      assert snap.entry_blocked_reason == :underlying_gap
      assert snap.entry_skips == %{underlying_gap: 1}
    end

    test "the block warning is logged at most once a minute when the block flickers" do
      {pid, _run} = start_live("GAP4", "GAP4_OCC")
      polygon_trade("GAP4", "149.00")

      log =
        capture_log(fn ->
          for und <- [150.0, 149.1, 150.0, 149.1, 150.0] do
            broadcast_aged("GAP4_OCC", %{@greeks | und_price: und}, 0)
            sync(pid)
            broadcast_underlying_price("GAP4", 149.0)
            sync(pid)
          end
        end)

      assert ContractMonitor.snapshot(pid).entry_blocked_reason == :underlying_gap
      assert length(Regex.scan(~r/model price untrusted \(underlying_gap\)/, log)) == 1
    end

    test "a stale model with a fresh quote still exits an open position on the mid" do
      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
          "exit" => %{"signal" => "run_current_price", "op" => "gt", "value" => 8}
        })

      {pid, run} =
        start_monitor(version, contract_key("STALEX"),
          pricing_backend: :ibkr_live,
          occ_symbol: "STALEX_OCC"
        )

      await_ibkr_live("STALEX_OCC")
      broadcast_aged_typed("STALEX_OCC", :model_option, @greeks, 0)
      sync(pid)
      broadcast_underlying_price("STALEX", 150.0)
      sync(pid)
      assert ContractMonitor.snapshot(pid).position_open?

      # The model goes stale (older than 3x the limit); a fresh quote keeps arriving.
      broadcast_aged_typed("STALEX_OCC", :model_option, @greeks, 200_000)
      broadcast_aged("STALEX_OCC", %{bid: 9.00, bid_size: 10}, 0)
      broadcast_aged("STALEX_OCC", %{ask: 9.50, ask_size: 10}, 0)
      sync(pid)

      capture_log(fn ->
        broadcast_underlying_price("STALEX", 150.0)
        sync(pid)
      end)

      refute ContractMonitor.snapshot(pid).position_open?
      fills = Sim.list_sim_fills(run)
      assert length(fills) == 2
      assert List.last(fills).pricing_snapshot["run_current_price"] == 9.25
    end

    test "a stale model with a fresh quote does not enter" do
      {pid, run} = start_live("STALEN", "STALEN_OCC")
      broadcast_aged_typed("STALEN_OCC", :model_option, @greeks, 200_000)
      broadcast_aged("STALEN_OCC", %{bid: 5.50, bid_size: 10}, 0)
      broadcast_aged("STALEN_OCC", %{ask: 6.50, ask_size: 10}, 0)
      sync(pid)

      capture_log(fn ->
        broadcast_underlying_price("STALEN", 150.0)
        sync(pid)
      end)

      refute ContractMonitor.snapshot(pid).position_open?
      assert Sim.list_sim_fills(run) == []
    end
  end

  describe "skip entry when the exit rule is already true" do
    # Entry > 100 and exit > 140 are both true at 150: without the guard
    # the monitor enters and the exit closes it on the next tick.
    defp overlap_rules do
      %{
        "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
        "exit" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 140}
      }
    end

    test "skips the entry, counts it, and enters once the exit rule reads false" do
      symbol = "EXITGUARD1"
      {pid, run} = start_monitor(version_fixture(overlap_rules()), contract_key(symbol))

      broadcast_underlying_price(symbol, 150.0)
      broadcast_underlying_price(symbol, 151.0)
      sync(pid)

      snap = ContractMonitor.snapshot(pid)
      refute snap.position_open?
      assert snap.skip_entry_when_exit_true == true
      assert snap.entries_skipped_exit_true == 2
      assert Sim.list_sim_fills(run) == []

      # No backoff: the next tick with the exit false enters.
      broadcast_underlying_price(symbol, 130.0)
      sync(pid)

      assert ContractMonitor.snapshot(pid).position_open?
      assert [%{kind: "entry"}] = Sim.list_sim_fills(run)
    end

    test "params skip_entry_when_exit_true false keeps the old behaviour" do
      symbol = "EXITGUARD2"

      version = version_fixture(overlap_rules(), %{"skip_entry_when_exit_true" => false})
      {pid, run} = start_monitor(version, contract_key(symbol))

      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      snap = ContractMonitor.snapshot(pid)
      assert snap.skip_entry_when_exit_true == false
      assert snap.entries_skipped_exit_true == 0
      assert [%{kind: "entry"} | _] = Sim.list_sim_fills(run)
    end

    test "a version without an exit rule is never held back" do
      symbol = "EXITGUARD3"

      version =
        version_fixture(%{
          "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100}
        })

      {pid, _run} = start_monitor(version, contract_key(symbol))
      broadcast_underlying_price(symbol, 150.0)
      sync(pid)

      snap = ContractMonitor.snapshot(pid)
      assert snap.position_open?
      assert snap.entries_skipped_exit_true == 0
    end
  end

  describe "exit_rule_true_at_entry?/2" do
    test "drops the position-only keys before evaluating" do
      rule = %{"signal" => "run_current_price", "op" => "gt", "value" => 1}
      refute ContractMonitor.exit_rule_true_at_entry?(rule, %{"run_current_price" => 5.0})

      for key <- ~w(run_stop_loss_price run_take_profit_price) do
        rule = %{"signal" => key, "op" => "gt", "value" => 1}
        refute ContractMonitor.exit_rule_true_at_entry?(rule, %{key => 5.0})
      end
    end

    test "keeps run_poly_*, regime and signal keys" do
      rule = %{
        "any" => [
          %{"signal" => "run_poly_vwap_dev_bps", "op" => "gt", "value" => 0},
          %{"signal" => "regime_trend_ordinal", "op" => "gt", "value" => -0.5}
        ]
      }

      assert ContractMonitor.exit_rule_true_at_entry?(rule, %{"run_poly_vwap_dev_bps" => 3.0})
      assert ContractMonitor.exit_rule_true_at_entry?(rule, %{"regime_trend_ordinal" => 0})

      refute ContractMonitor.exit_rule_true_at_entry?(rule, %{
               "run_poly_vwap_dev_bps" => -3.0,
               "regime_trend_ordinal" => -1
             })
    end

    test "a nil or empty exit rule is never true" do
      refute ContractMonitor.exit_rule_true_at_entry?(nil, %{"run_underlying_price" => 1})
      refute ContractMonitor.exit_rule_true_at_entry?(%{}, %{"run_underlying_price" => 1})
    end

    test "skip_entry_when_exit_true?/1 is on unless params set it false" do
      assert ContractMonitor.skip_entry_when_exit_true?(%{params: %{}})
      assert ContractMonitor.skip_entry_when_exit_true?(%{params: nil})

      assert ContractMonitor.skip_entry_when_exit_true?(%{
               params: %{"skip_entry_when_exit_true" => true}
             })

      refute ContractMonitor.skip_entry_when_exit_true?(%{
               params: %{"skip_entry_when_exit_true" => false}
             })

      refute ContractMonitor.skip_entry_when_exit_true?(%{
               params: %{"skip_entry_when_exit_true" => "false"}
             })
    end
  end
end
