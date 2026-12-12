defmodule TradingOptionsSim.SimActivatorTest do
  use TradingOptionsSim.DataCase, async: false

  alias TradingOptionsSim.ContractMonitor
  alias TradingOptionsSim.Sim
  alias TradingOptionsSim.SimActivator

  defp pool_fixture(symbols) do
    {:ok, pool} = Sim.create_target_pool(%{name: "Pool #{System.unique_integer([:positive])}"})

    Enum.each(symbols, fn symbol ->
      {:ok, _member} = Sim.add_target_pool_member(pool, %{symbol: symbol})
    end)

    Sim.get_target_pool!(pool.id)
  end

  # Deterministic replacement for Process.sleep/1 after a broadcast.
  # PubSub delivery is asynchronous, so a sleep bets the monitor
  # finishes inside the interval -- usually true, occasionally not, and
  # the resulting failures surface in unrelated tests. A GenServer.call
  # cannot be served until the monitor has drained the broadcast ahead
  # of it. Falls back to a sleep only when no monitor is registered,
  # where there is nothing to synchronise against.
  defp sync_monitor(version_id, symbol) do
    key = {symbol, "20271231", Decimal.new("150.00"), "C"}

    case TradingOptionsSim.ContractMonitor.whereis(version_id, key) do
      nil -> Process.sleep(50)
      pid -> _ = TradingOptionsSim.ContractMonitor.snapshot(pid)
    end

    :ok
  end

  defp fixed_leg_config do
    %{
      "expiry_selection" => "fixed",
      "fixed_expiry" => "20271231",
      "strike_selection" => "fixed_strike",
      "fixed_strike" => "150.00",
      "right" => "C"
    }
  end

  defp version_fixture(attrs) do
    {:ok, strategy} = Sim.create_strategy(%{name: "Test Strategy"})

    {:ok, version} =
      Sim.create_strategy_version(
        strategy,
        Map.merge(%{version: 1, position_sizing: %{"method" => "fixed_qty", "qty" => 1}}, attrs)
      )

    version
  end

  describe "resuming open runs" do
    # "Spot moved since this run opened": an open run on strike 145 while
    # the version's leg config now resolves to 150. Before 2026-09-24,
    # activation opened a new run on 150 beside it and orphaned the 145
    # run -- 154 of 243 open runs, 45 holding a position.
    defp entered_run_on(version, symbol, strike) do
      {:ok, run} =
        Sim.open_sim_run(version, %{
          symbol: symbol,
          expiry: "20271231",
          strike: Decimal.new(strike),
          right: "C",
          multiplier: 100,
          direction: "long"
        })

      entered_at = DateTime.add(DateTime.utc_now(), -600, :second) |> DateTime.truncate(:second)

      {:ok, {_fill, run}} =
        Sim.record_entry_fill(
          run,
          %{action: "buy", quantity: 1, fill_price: Decimal.new("5.00"), filled_at: entered_at},
          %{entry_at: entered_at, entry_price: Decimal.new("5.00")}
        )

      run
    end

    defp always_enter_version(pool) do
      version_fixture(%{
        target_pool_id: pool.id,
        option_leg_config: fixed_leg_config(),
        rules: %{"entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 0}}
      })
    end

    test "resumes the open run's own contract instead of orphaning it" do
      pool = pool_fixture(["RESUME1"])
      version = always_enter_version(pool)
      run = entered_run_on(version, "RESUME1", "145.00")

      {:ok, [pid], []} = SimActivator.activate(version)

      snap = ContractMonitor.snapshot(pid)
      assert Decimal.equal?(snap.strike, Decimal.new("145.00"))
      assert [%{id: id}] = Sim.list_open_sim_runs(version)
      assert id == run.id
    end

    test "a resumed run that holds a position starts the monitor OPEN" do
      pool = pool_fixture(["RESUME2"])
      version = always_enter_version(pool)
      run = entered_run_on(version, "RESUME2", "145.00")

      {:ok, [pid], []} = SimActivator.activate(version)

      snap = ContractMonitor.snapshot(pid)
      assert snap.position_open?
      assert DateTime.compare(snap.entered_at, run.entry_at) == :eq
    end

    # Before the fix a resumed monitor started flat, and its next entry
    # signal wrote a second entry fill into the same run (48 runs, 248
    # extra entries).
    test "an entry signal does not add a second entry fill to a resumed run" do
      pool = pool_fixture(["RESUME3"])
      version = always_enter_version(pool)
      run = entered_run_on(version, "RESUME3", "145.00")

      {:ok, [pid], []} = SimActivator.activate(version)

      message =
        %{type: :price, symbol: "RESUME3", source: :ibkr, data: %{last: 150.0}}
        |> Map.put(:__struct__, TradingHub.Message)

      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:RESUME3", message)
      _ = ContractMonitor.snapshot(pid)

      assert [_one_entry] = Sim.list_sim_fills(run) |> Enum.filter(&(&1.kind == "entry"))
    end

    # Only the old bug could leave several open runs on one symbol. The
    # one holding a position wins, whatever order they were created in.
    test "with several open runs, resumes the one holding a position" do
      pool = pool_fixture(["RESUME7"])
      version = always_enter_version(pool)
      held = entered_run_on(version, "RESUME7", "145.00")

      {:ok, _flat_newer} =
        Sim.open_sim_run(version, %{
          symbol: "RESUME7",
          expiry: "20271231",
          strike: Decimal.new("155.00"),
          right: "C",
          multiplier: 100,
          direction: "long"
        })

      {:ok, [pid], []} = SimActivator.activate(version)

      snap = ContractMonitor.snapshot(pid)
      assert snap.position_open?
      assert Decimal.equal?(snap.strike, held.strike)
    end

    # A restart must not drop a position's stop: the levels saved on the
    # run come back into the resumed monitor.
    test "a resumed position keeps its stop-loss and take-profit levels" do
      pool = pool_fixture(["RESUME8"])
      version = always_enter_version(pool)
      run = entered_run_on(version, "RESUME8", "145.00")

      {:ok, run} =
        run
        |> Ecto.Changeset.change(
          stop_loss_price: Decimal.new("4.25"),
          take_profit_price: Decimal.new("6.25")
        )
        |> TradingOptionsSim.Repo.update()

      {:ok, [pid], []} = SimActivator.activate(version)

      state = :sys.get_state(pid)
      assert Decimal.equal?(state.stop_loss_price, run.stop_loss_price)
      assert Decimal.equal?(state.take_profit_price, run.take_profit_price)
      # A ratchet/trailing stop is measured from the entry premium.
      assert Decimal.equal?(state.entry_price, run.entry_price)
    end

    test "a symbol with no open run still resolves and opens a new one" do
      pool = pool_fixture(["RESUME4"])
      version = always_enter_version(pool)

      {:ok, [pid], []} = SimActivator.activate(version)

      refute ContractMonitor.snapshot(pid).position_open?
      assert Decimal.equal?(ContractMonitor.snapshot(pid).strike, Decimal.new("150.00"))
    end

    # The monitor is on 145, which the leg config (150) doesn't name.
    # The old deactivate rebuilt the key from the config/runs and could
    # miss it, leaving it trading after "deactivate".
    test "deactivate/1 stops a monitor the leg config doesn't name, flattening it" do
      pool = pool_fixture(["RESUME5"])
      version = always_enter_version(pool)
      run = entered_run_on(version, "RESUME5", "145.00")

      {:ok, [pid], []} = SimActivator.activate(version)

      # A flatten needs a priced snapshot to exit at (do_force_close/2
      # never fabricates one), so give the monitor one tick first.
      message =
        %{type: :price, symbol: "RESUME5", source: :ibkr, data: %{last: 150.0}}
        |> Map.put(:__struct__, TradingHub.Message)

      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:RESUME5", message)
      _ = ContractMonitor.snapshot(pid)
      ref = Process.monitor(pid)

      assert {:ok, 1} = SimActivator.deactivate(version)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
      assert Sim.get_sim_run!(run.id).status == "closed"
    end

    test "monitors_for_version/1 finds monitors whatever contract they're on" do
      pool = pool_fixture(["RESUME6"])
      version = always_enter_version(pool)
      _run = entered_run_on(version, "RESUME6", "145.00")

      {:ok, [pid], []} = SimActivator.activate(version)

      assert ContractMonitor.monitors_for_version(version.id) == [{"RESUME6", pid}]
      assert ContractMonitor.monitors_for_version(Ecto.UUID.generate()) == []
    end
  end

  describe "one monitor per version and symbol" do
    # 2026-10-02: an activation in the gap between a monitor's exit and
    # its next entry found no open run, re-resolved to a new ATM strike
    # and started a second monitor. Here the gap is made by closing the
    # run, and the new strike by changing the leg config.
    test "re-activation with no open run reuses the running monitor instead of a new strike" do
      pool = pool_fixture(["ONEMON1"])
      version = version_fixture(%{target_pool_id: pool.id, option_leg_config: fixed_leg_config()})

      {:ok, [pid], []} = SimActivator.activate(version)

      [run] = Sim.list_open_sim_runs(version)
      {:ok, _} = Sim.close_run_without_entry(run, "manual_no_entry")
      assert Sim.list_open_sim_runs(version) == []

      moved = %{
        version
        | option_leg_config: Map.put(fixed_leg_config(), "fixed_strike", "155.00")
      }

      {:ok, [again], _} = SimActivator.activate(moved)

      assert again == pid
      assert [{"ONEMON1", ^pid}] = ContractMonitor.monitors_for_version(version.id)

      # The new run is on the running monitor's own contract (150), not
      # the freshly resolved 155, and the monitor is pointed at it.
      assert [new_run] = Sim.list_open_sim_runs(version)
      assert Decimal.equal?(new_run.strike, Decimal.new("150.00"))
      assert :sys.get_state(pid).sim_run_id == new_run.id

      refute Enum.any?(
               Sim.list_open_sim_runs(version),
               &Decimal.equal?(&1.strike, Decimal.new("155.00"))
             )
    end
  end

  describe "activate/1" do
    test "returns {:error, :no_target_pool} when the version has no pool" do
      version = version_fixture(%{})
      assert {:error, :no_target_pool} = SimActivator.activate(version)
    end

    # Defence in depth. StrategyVersion's changeset now rejects any
    # strike_selection without a resolver, so this shape cannot normally
    # reach activate/1 -- it is built by bypassing the changeset on
    # purpose. The activator must still refuse it rather than trusting
    # that whatever is in the database was validated by the current
    # schema: a row written before a validation tightened is exactly the
    # case that would otherwise activate against a config nothing can
    # resolve.
    test "returns {:error, :unsupported_leg_config} for an unrecognized selection method" do
      pool = pool_fixture(["AAPL"])

      version =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: %{"strike_selection" => "fixed_strike"}
        })

      unvalidated = %{version | option_leg_config: %{"strike_selection" => "fixed_delta"}}

      assert {:error, :unsupported_leg_config} = SimActivator.activate(unvalidated)
    end

    # Regression test for a real deadlock, observed live 2026-09-17 on
    # the first restart after :ibkr_live was wired into SimActivator.
    #
    # ContractMonitor and IBKRLive are both children of the same
    # DynamicSupervisor, which serves one start_child/2 at a time.
    # Starting IBKRLive from inside ContractMonitor.init/1 therefore
    # deadlocked: the supervisor waited for init to return while init
    # waited for the supervisor. The monitor sat alive-but-hung
    # (status :waiting, 56-message queue), so supervision saw a healthy
    # child and never retried, and every subsequent monitor queued
    # behind it never started -- 1 running monitor instead of 10.
    #
    # Nothing caught it because every :ibkr_live test drove
    # ContractMonitor directly via start_supervised; this is the only
    # test that goes through SimActivator -> DynamicSupervisor, which
    # is the path that deadlocks. It fails by TIMEOUT on the old code,
    # not by assertion.
    @tag :ibkr_live_activation
    test "activates through the real supervisor without deadlocking on :ibkr_live" do
      Application.put_env(:trading_options_sim, :pricing_backend, :ibkr_live)
      on_exit(fn -> Application.delete_env(:trading_options_sim, :pricing_backend) end)

      pool = pool_fixture(["DLK1", "DLK2", "DLK3"])

      version =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: fixed_leg_config()
        })

      # The assertion that matters is that this returns at all. Each
      # monitor must start, and each must answer :snapshot -- a hung
      # init/1 is alive but never replies, so snapshot/1 times out.
      assert {:ok, pids, _unsubscribed} = SimActivator.activate(version)
      assert length(pids) == 3

      Enum.each(pids, fn pid ->
        snap = ContractMonitor.snapshot(pid)
        assert snap.symbol in ["DLK1", "DLK2", "DLK3"]
      end)
    end

    # TradingContract.OccSymbol rejects roots over 6 characters (the old
    # local builder padded but never truncated, producing an invalid
    # symbol that silently never ticked). Such a member must be skipped
    # on its own -- raising would abort SimReactivator's whole boot pass
    # and leave every later version without monitors.
    test "under :ibkr_live, an unbuildable OCC symbol skips only that member" do
      Application.put_env(:trading_options_sim, :pricing_backend, :ibkr_live)
      on_exit(fn -> Application.delete_env(:trading_options_sim, :pricing_backend) end)

      pool = pool_fixture(["OCCOK1", "TOOLONG7"])

      version =
        version_fixture(%{target_pool_id: pool.id, option_leg_config: fixed_leg_config()})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, [pid], _unsubscribed} = SimActivator.activate(version)
          assert ContractMonitor.snapshot(pid).symbol == "OCCOK1"
        end)

      assert log =~ "no valid OCC symbol"
      assert [{"OCCOK1", _}] = ContractMonitor.monitors_for_version(version.id)
    end

    test "starts one monitor per pool member with fixed_strike selection" do
      pool = pool_fixture(["AAPLSA1", "MSFTSA1"])

      version =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: fixed_leg_config()
        })

      assert {:ok, pids, []} = SimActivator.activate(version)
      assert length(pids) == 2
      assert Enum.all?(pids, &Process.alive?/1)

      open_runs = Sim.list_open_sim_runs(version)
      assert length(open_runs) == 2
      assert Enum.map(open_runs, & &1.symbol) |> Enum.sort() == ["AAPLSA1", "MSFTSA1"]
    end

    test "activating twice does not start a second monitor for the same contract" do
      pool = pool_fixture(["AAPLSA2"])

      version =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: fixed_leg_config()
        })

      {:ok, [pid1], []} = SimActivator.activate(version)
      {:ok, [pid2], []} = SimActivator.activate(version)

      assert pid1 == pid2
      assert length(Sim.list_open_sim_runs(version)) == 1
    end

    test "started monitor is discoverable via ContractMonitor.whereis/2" do
      pool = pool_fixture(["AAPLSA3"])

      version =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: fixed_leg_config()
        })

      {:ok, [pid], []} = SimActivator.activate(version)

      [run] = Sim.list_open_sim_runs(version)
      contract_key = {run.symbol, run.expiry, run.strike, run.right}

      assert ContractMonitor.whereis(version.id, contract_key) == pid
    end

    test "sets activated_at and clears any prior deactivated_at" do
      pool = pool_fixture(["AAPLSA4"])

      version =
        version_fixture(%{target_pool_id: pool.id, option_leg_config: fixed_leg_config()})

      {:ok, _pids, []} = SimActivator.activate(version)
      {:ok, 1} = SimActivator.deactivate(version)

      {:ok, _pids, []} = SimActivator.activate(version)

      reloaded = Sim.get_strategy_version!(version.id)
      refute is_nil(reloaded.activated_at)
      assert is_nil(reloaded.deactivated_at)
    end

    test "an activated version appears in list_active_strategy_versions/0" do
      pool = pool_fixture(["AAPLSA5"])

      version =
        version_fixture(%{target_pool_id: pool.id, option_leg_config: fixed_leg_config()})

      {:ok, _pids, []} = SimActivator.activate(version)

      active_ids = Sim.list_active_strategy_versions() |> Enum.map(& &1.id)
      assert version.id in active_ids
    end

    # The exact production incident this fixes (confirmed live
    # 2026-09-15): ContractMonitor.registry_key/2 keys by
    # {strategy_version_id, contract_key}, so the same monitor process
    # survives across many activate/deactivate and entry/exit cycles —
    # but its own state.sim_run_id was otherwise only ever set once, at
    # init/1. Reactivating a flat monitor for a fresh SimRun (a second
    # activate/1 after the first run already closed) without telling it
    # about the new run's id meant every subsequent entry/exit silently
    # overwrote the ORIGINAL run's row instead of the new one — a real
    # corrupted run was found live with exit_at earlier than its own
    # entry_at, two different trade cycles smashed into one row.
    test "reactivating a flat monitor for a new run does not corrupt the old closed run" do
      pool = pool_fixture(["AAPLSA6"])

      version =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: fixed_leg_config(),
          rules: %{
            "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
            "exit" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 140}
          }
        })

      {:ok, [pid], []} = SimActivator.activate(version)

      message = fn price ->
        %{type: :price, symbol: "AAPLSA6", source: :ibkr, data: %{last: price}}
        |> Map.put(:__struct__, TradingHub.Message)
      end

      # First cycle: enter, then exit — closes the first SimRun.
      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:AAPLSA6", message.(130.0))
      sync_monitor(version.id, "AAPLSA6")
      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:AAPLSA6", message.(150.0))
      sync_monitor(version.id, "AAPLSA6")

      [first_run] = Sim.list_sim_runs("closed") |> Enum.filter(&(&1.symbol == "AAPLSA6"))
      assert first_run.status == "closed"
      first_exit_at = first_run.exit_at
      first_entry_at = first_run.entry_at

      # Reactivate — same monitor process (still alive, now flat) gets
      # reused, opening a brand-new SimRun.
      assert Sim.list_open_sim_runs(version) == []
      {:ok, [^pid], []} = SimActivator.activate(version)
      [second_run] = Sim.list_open_sim_runs(version)
      assert second_run.id != first_run.id

      # Second cycle: enter again on the SAME monitor process.
      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:AAPLSA6", message.(130.0))
      sync_monitor(version.id, "AAPLSA6")

      # The first run must be completely untouched by the second entry.
      reloaded_first_run = Sim.get_sim_run!(first_run.id)
      assert reloaded_first_run.status == "closed"
      assert reloaded_first_run.exit_at == first_exit_at
      assert reloaded_first_run.entry_at == first_entry_at

      # The second run must have received the new entry.
      reloaded_second_run = Sim.get_sim_run!(second_run.id)
      assert reloaded_second_run.status == "open"
      refute is_nil(reloaded_second_run.entry_at)
      assert ContractMonitor.snapshot(pid).position_open? == true
    end

    test "reopening within the churn window after a fast exit marks the prior run as churn" do
      pool = pool_fixture(["CHURNTEST1"])

      version =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: fixed_leg_config(),
          rules: %{
            "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
            "exit" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 140}
          }
        })

      {:ok, [_pid], []} = SimActivator.activate(version)

      message = fn price ->
        %{type: :price, symbol: "CHURNTEST1", source: :ibkr, data: %{last: price}}
        |> Map.put(:__struct__, TradingHub.Message)
      end

      # First cycle: enter, then exit almost immediately — a real
      # churn-qualifying fast close (well under the 90s hold-time
      # threshold in normal test execution).
      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:CHURNTEST1", message.(130.0))
      sync_monitor(version.id, "CHURNTEST1")
      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:CHURNTEST1", message.(150.0))
      sync_monitor(version.id, "CHURNTEST1")

      [first_run] = Sim.list_sim_runs("closed") |> Enum.filter(&(&1.symbol == "CHURNTEST1"))
      refute first_run.is_churn

      # Reactivate — a genuinely new SimRun opens (see the test above),
      # and re-enters well within the 120s reopen-gap window.
      {:ok, [_pid], []} = SimActivator.activate(version)
      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:CHURNTEST1", message.(130.0))
      sync_monitor(version.id, "CHURNTEST1")

      assert Sim.get_sim_run!(first_run.id).is_churn == true
    end

    test "does not mark a run held longer than the churn threshold as churn" do
      pool = pool_fixture(["CHURNTEST2"])

      version =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: fixed_leg_config(),
          rules: %{
            "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
            "exit" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 140}
          }
        })

      {:ok, [_pid], []} = SimActivator.activate(version)

      message = fn price ->
        %{type: :price, symbol: "CHURNTEST2", source: :ibkr, data: %{last: price}}
        |> Map.put(:__struct__, TradingHub.Message)
      end

      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:CHURNTEST2", message.(130.0))
      sync_monitor(version.id, "CHURNTEST2")
      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:CHURNTEST2", message.(150.0))
      sync_monitor(version.id, "CHURNTEST2")

      [first_run] = Sim.list_sim_runs("closed") |> Enum.filter(&(&1.symbol == "CHURNTEST2"))

      # Back-date the closed run's own entry_at so its hold time exceeds
      # the 90s churn threshold, simulating a real, non-churn trade.
      {:ok, _run} =
        first_run
        |> Ecto.Changeset.change(entry_at: DateTime.add(first_run.exit_at, -600, :second))
        |> TradingOptionsSim.Repo.update()

      {:ok, [_pid], []} = SimActivator.activate(version)
      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:CHURNTEST2", message.(130.0))
      sync_monitor(version.id, "CHURNTEST2")

      refute Sim.get_sim_run!(first_run.id).is_churn
    end
  end

  describe "Polygon underlying registration" do
    # Without this nothing ever asked the hub for Polygon data or told
    # PolygonRelay to listen, so every run_poly_* rule key was
    # permanently absent and any rule using one could never fire.
    test "activate/1 watches and subscribes each pool member on Polygon" do
      pool = pool_fixture(["POLYACT1", "POLYACT2"])

      version =
        version_fixture(%{target_pool_id: pool.id, option_leg_config: fixed_leg_config()})

      {:ok, _pids, []} = SimActivator.activate(version)

      watching = TradingOptionsSim.PolygonRelay.watching()
      assert "POLYACT1" in watching
      assert "POLYACT2" in watching

      assert is_pid(TradingOptionsSim.Pricing.PolygonSubscription.whereis("POLYACT1"))
      assert is_pid(TradingOptionsSim.Pricing.PolygonSubscription.whereis("POLYACT2"))
    end

    test "deactivate/1 releases the Polygon subscription" do
      pool = pool_fixture(["POLYDEACT"])

      version =
        version_fixture(%{target_pool_id: pool.id, option_leg_config: fixed_leg_config()})

      {:ok, _pids, []} = SimActivator.activate(version)
      holder = TradingOptionsSim.Pricing.PolygonSubscription.whereis("POLYDEACT")
      ref = Process.monitor(holder)

      {:ok, 1} = SimActivator.deactivate(version)

      assert_receive {:DOWN, ^ref, :process, ^holder, _}, 1_000
    end
  end

  describe "deactivate/1" do
    test "terminates every running monitor and returns the count" do
      pool = pool_fixture(["AAPLSD1", "MSFTSD1"])

      version =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: fixed_leg_config()
        })

      {:ok, pids, []} = SimActivator.activate(version)
      assert Enum.all?(pids, &Process.alive?/1)

      assert {:ok, 2} = SimActivator.deactivate(version)

      Process.sleep(20)
      refute Enum.any?(pids, &Process.alive?/1)
    end

    test "sets deactivated_at, leaves activated_at as history" do
      pool = pool_fixture(["AAPLSD6"])

      version =
        version_fixture(%{target_pool_id: pool.id, option_leg_config: fixed_leg_config()})

      {:ok, _pids, []} = SimActivator.activate(version)
      {:ok, _count} = SimActivator.deactivate(version)

      reloaded = Sim.get_strategy_version!(version.id)
      refute is_nil(reloaded.activated_at)
      refute is_nil(reloaded.deactivated_at)
    end

    test "a deactivated version no longer appears in list_active_strategy_versions/0" do
      pool = pool_fixture(["AAPLSD7"])

      version =
        version_fixture(%{target_pool_id: pool.id, option_leg_config: fixed_leg_config()})

      {:ok, _pids, []} = SimActivator.activate(version)
      {:ok, _count} = SimActivator.deactivate(version)

      active_ids = Sim.list_active_strategy_versions() |> Enum.map(& &1.id)
      refute version.id in active_ids
    end

    # The exact production incident this fixes (confirmed live
    # 2026-09-15, "Slope Long Calls v2"): a rule-triggered exit closes
    # the run while the monitor stays alive, flat, watching for the
    # next entry. Before this fix, deactivate/1 only ever looked up
    # monitors by open-run symbols, so a flat monitor with no open run
    # was invisible to it — deactivating left it running forever,
    # orphaned from the version's own now-"deactivated" DB state.
    test "stops a flat monitor with no open run (closed via a prior rule exit)" do
      pool = pool_fixture(["AAPLSD8"])

      version =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: fixed_leg_config(),
          rules: %{
            "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
            "exit" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 140}
          }
        })

      {:ok, [pid], []} = SimActivator.activate(version)

      message = fn price ->
        %{type: :price, symbol: "AAPLSD8", source: :ibkr, data: %{last: price}}
        |> Map.put(:__struct__, TradingHub.Message)
      end

      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:AAPLSD8", message.(130.0))
      sync_monitor(version.id, "AAPLSD8")
      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:AAPLSD8", message.(150.0))
      sync_monitor(version.id, "AAPLSD8")

      assert Sim.list_open_sim_runs(version) == []
      assert Process.alive?(pid)

      assert {:ok, 1} = SimActivator.deactivate(version)

      Process.sleep(20)
      refute Process.alive?(pid)
    end

    test "flattens an open position before terminating the monitor" do
      pool = pool_fixture(["AAPLSD2"])

      version =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: fixed_leg_config(),
          rules: %{"entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 1}}
        })

      {:ok, [pid], []} = SimActivator.activate(version)
      [run] = Sim.list_open_sim_runs(version)

      message =
        %{type: :price, symbol: "AAPLSD2", source: :ibkr, data: %{last: 150.0}}
        |> Map.put(:__struct__, TradingHub.Message)

      Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:AAPLSD2", message)
      sync_monitor(version.id, "AAPLSD2")

      assert ContractMonitor.snapshot(pid).position_open? == true

      assert {:ok, 1} = SimActivator.deactivate(version)

      closed_run = Sim.get_sim_run!(run.id)
      assert closed_run.status == "closed"
      assert closed_run.exit_reason == "manual"
    end

    test "closes a never-entered run with exit_reason manual_no_entry, no fill recorded" do
      pool = pool_fixture(["AAPLSD5"])

      version =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: fixed_leg_config()
        })

      {:ok, [pid], []} = SimActivator.activate(version)
      [run] = Sim.list_open_sim_runs(version)
      refute ContractMonitor.snapshot(pid).position_open?

      assert {:ok, 1} = SimActivator.deactivate(version)

      closed_run = Sim.get_sim_run!(run.id)
      assert closed_run.status == "closed"
      assert closed_run.exit_reason == "manual_no_entry"
      assert closed_run.entry_price == nil
      assert closed_run.exit_price == nil
      assert closed_run.realized_pnl == nil
      assert Sim.list_sim_fills(run) == []
    end

    test "does not change lifecycle_stage" do
      pool = pool_fixture(["AAPLSD3"])

      version =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: fixed_leg_config()
        })

      {:ok, _pids, []} = SimActivator.activate(version)
      assert {:ok, 1} = SimActivator.deactivate(version)

      assert Sim.get_strategy_version!(version.id).lifecycle_stage == "discovery"
    end

    test "is a no-op for a version with no running monitors" do
      version = version_fixture(%{})
      assert {:ok, 0} = SimActivator.deactivate(version)
    end

    test "does not error on a run whose monitor already exited and was not restarted" do
      pool = pool_fixture(["AAPLSD4"])

      version =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: fixed_leg_config()
        })

      {:ok, [pid], []} = SimActivator.activate(version)

      # :normal exit — the monitor's own :transient restart strategy only
      # restarts on an ABNORMAL exit (confirmed live: a :kill exit here
      # was silently restarted by the supervisor before deactivate/1 ran,
      # making this test accidentally exercise "monitor got replaced" —
      # a real, correct behavior, but not the "genuinely gone" case this
      # test means to cover), so this is the one exit reason guaranteed
      # to actually leave the registry entry empty.
      GenServer.stop(pid, :normal)
      Process.sleep(20)

      assert {:ok, 0} = SimActivator.deactivate(version)
    end
  end

  describe "roll_expiring/1" do
    # A monitor keeps its contract for life; before 2026-11-16 nothing
    # moved it off a contract that had reached its expiry window, so it
    # stopped entering, and past the expiry date its IBKR listener
    # retried a contract IBKR no longer lists.
    defp et_expiry(days) do
      DateTime.now!("America/New_York")
      |> DateTime.to_date()
      |> Date.add(days)
      |> Calendar.strftime("%Y%m%d")
    end

    defp run_on(version, symbol, expiry) do
      {:ok, run} =
        Sim.open_sim_run(version, %{
          symbol: symbol,
          expiry: expiry,
          strike: Decimal.new("150.00"),
          right: "C",
          multiplier: 100,
          direction: "long"
        })

      run
    end

    defp enter(run) do
      at = DateTime.add(DateTime.utc_now(), -600, :second) |> DateTime.truncate(:second)

      {:ok, {_fill, run}} =
        Sim.record_entry_fill(
          run,
          %{action: "buy", quantity: 1, fill_price: Decimal.new("5.00"), filled_at: at},
          %{entry_at: at, entry_price: Decimal.new("5.00")}
        )

      run
    end

    test "moves a flat monitor in its expiry window onto the leg config's contract" do
      pool = pool_fixture(["ROLL1"])
      version = version_fixture(%{target_pool_id: pool.id, option_leg_config: fixed_leg_config()})
      stale_run = run_on(version, "ROLL1", et_expiry(1))

      {:ok, [old_pid], []} = SimActivator.activate(version)
      assert ContractMonitor.snapshot(old_pid).expiry == et_expiry(1)
      ref = Process.monitor(old_pid)

      assert {:rolled, ["ROLL1"], []} = SimActivator.roll_expiring(version)

      assert_receive {:DOWN, ^ref, :process, ^old_pid, _}, 1_000
      assert %{status: "closed", exit_reason: "manual_no_entry"} = Sim.get_sim_run!(stale_run.id)

      assert [{"ROLL1", new_pid}] = ContractMonitor.monitors_for_version(version.id)
      assert ContractMonitor.snapshot(new_pid).expiry == "20271231"
      assert [%{expiry: "20271231"}] = Sim.list_open_sim_runs(version)
      assert is_nil(Sim.get_strategy_version!(version.id).deactivated_at)
    end

    test "leaves a monitor that holds a position alone" do
      pool = pool_fixture(["ROLL2"])
      version = version_fixture(%{target_pool_id: pool.id, option_leg_config: fixed_leg_config()})
      run = version |> run_on("ROLL2", et_expiry(1)) |> enter()

      {:ok, [pid], []} = SimActivator.activate(version)

      assert SimActivator.roll_expiring(version) == :none
      assert ContractMonitor.monitors_for_version(version.id) == [{"ROLL2", pid}]
      assert Sim.get_sim_run!(run.id).status == "open"
    end

    test "leaves a monitor outside its expiry window alone" do
      pool = pool_fixture(["ROLL3"])
      version = version_fixture(%{target_pool_id: pool.id, option_leg_config: fixed_leg_config()})

      {:ok, [pid], []} = SimActivator.activate(version)

      assert SimActivator.roll_expiring(version) == :none
      assert ContractMonitor.monitors_for_version(version.id) == [{"ROLL3", pid}]
    end

    test "deactivates a version whose pinned expiry is spent" do
      pool = pool_fixture(["ROLL4", "ROLL5"])
      spent = Map.put(fixed_leg_config(), "fixed_expiry", et_expiry(-10))
      version = version_fixture(%{target_pool_id: pool.id, option_leg_config: spent})

      {:ok, pids, []} = SimActivator.activate(version)
      assert length(pids) == 2

      assert {:deactivated, 2} = SimActivator.roll_expiring(version)

      assert ContractMonitor.monitors_for_version(version.id) == []
      assert Sim.list_open_sim_runs(version) == []
      refute is_nil(Sim.get_strategy_version!(version.id).deactivated_at)
    end

    test "waits while a spent pinned-expiry version still holds a position" do
      pool = pool_fixture(["ROLL6", "ROLL7"])
      spent = Map.put(fixed_leg_config(), "fixed_expiry", et_expiry(1))
      version = version_fixture(%{target_pool_id: pool.id, option_leg_config: spent})
      _held = version |> run_on("ROLL6", et_expiry(1)) |> enter()

      {:ok, _pids, []} = SimActivator.activate(version)

      assert SimActivator.roll_expiring(version) == :waiting
      assert length(ContractMonitor.monitors_for_version(version.id)) == 2
      assert is_nil(Sim.get_strategy_version!(version.id).deactivated_at)
    end

    test "params roll_at_dte rolls a flat monitor before its expiry window" do
      pool = pool_fixture(["ROLL8"])

      version =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: fixed_leg_config(),
          params: %{"roll_at_dte" => 30}
        })

      stale_run = run_on(version, "ROLL8", et_expiry(25))
      {:ok, [_pid], []} = SimActivator.activate(version)

      assert {:rolled, ["ROLL8"], []} = SimActivator.roll_expiring(version)
      assert %{exit_reason: "manual_no_entry"} = Sim.get_sim_run!(stale_run.id)
      assert [%{expiry: "20271231"}] = Sim.list_open_sim_runs(version)
    end

    # Must NOT fire on healthy input: without the param, or with the
    # contract still further out than roll_at_dte, nothing rolls.
    test "roll_at_dte leaves a contract further out than it, and versions without it, alone" do
      pool = pool_fixture(["ROLL9", "ROLL10"])

      with_param =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: fixed_leg_config(),
          params: %{"roll_at_dte" => 30}
        })

      run_on(with_param, "ROLL9", et_expiry(40))
      run_on(with_param, "ROLL10", et_expiry(40))
      {:ok, _pids, []} = SimActivator.activate(with_param)
      assert SimActivator.roll_expiring(with_param) == :none

      pool2 = pool_fixture(["ROLL11"])

      without =
        version_fixture(%{target_pool_id: pool2.id, option_leg_config: fixed_leg_config()})

      run_on(without, "ROLL11", et_expiry(25))
      {:ok, [_pid], []} = SimActivator.activate(without)
      assert SimActivator.roll_expiring(without) == :none
    end

    test "roll_at_dte never rolls a monitor already on the pinned contract" do
      pool = pool_fixture(["ROLL12"])
      near = Map.put(fixed_leg_config(), "fixed_expiry", et_expiry(20))

      version =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: near,
          params: %{"roll_at_dte" => 30}
        })

      {:ok, [pid], []} = SimActivator.activate(version)

      assert SimActivator.roll_expiring(version) == :none
      assert ContractMonitor.monitors_for_version(version.id) == [{"ROLL12", pid}]
    end

    test "roll_at_dte leaves a monitor holding a position alone" do
      pool = pool_fixture(["ROLL13"])

      version =
        version_fixture(%{
          target_pool_id: pool.id,
          option_leg_config: fixed_leg_config(),
          params: %{"roll_at_dte" => 30}
        })

      version |> run_on("ROLL13", et_expiry(25)) |> enter()
      {:ok, [pid], []} = SimActivator.activate(version)

      assert SimActivator.roll_expiring(version) == :none
      assert ContractMonitor.monitors_for_version(version.id) == [{"ROLL13", pid}]
    end

    # 2026-12-11: the 13:00 UTC roll stopped XLF and GOOGL monitors, then
    # found no pre-market spot to resolve their new contracts, and left
    # those symbols with no monitor all day. The lookup now runs first.
    #
    # An atm_offset config needs the hub for spot, and there is no hub in
    # tests, so its lookup fails the transient way (as a missing spot
    # would before the open).
    defp hub_dependent_config do
      %{
        "expiry_selection" => "dte_target",
        "dte_target" => 45,
        "strike_selection" => "atm_offset",
        "strike_offset" => 0,
        "right" => "C"
      }
    end

    test "keeps the old monitor and its run when the lookup fails for a reason that may clear" do
      pool = pool_fixture(["ROLL14"])
      version = version_fixture(%{target_pool_id: pool.id, option_leg_config: fixed_leg_config()})
      stale_run = run_on(version, "ROLL14", et_expiry(1))
      {:ok, [pid], []} = SimActivator.activate(version)

      hub_down = %{version | option_leg_config: hub_dependent_config()}

      assert {:rolled, [], [{"ROLL14", reason}]} = SimActivator.roll_expiring(hub_down)
      assert reason in [:no_spot, :hub_unavailable, :hub_unreachable]
      assert Process.alive?(pid)
      assert ContractMonitor.monitors_for_version(version.id) == [{"ROLL14", pid}]
      assert %{status: "open"} = Sim.get_sim_run!(stale_run.id)
    end

    test "stops the monitor, as before, when the lookup fails for good" do
      pool = pool_fixture(["ROLL15"])
      version = version_fixture(%{target_pool_id: pool.id, option_leg_config: fixed_leg_config()})
      stale_run = run_on(version, "ROLL15", et_expiry(1))
      {:ok, [pid], []} = SimActivator.activate(version)
      ref = Process.monitor(pid)

      unresolvable = %{version | option_leg_config: %{"strike_selection" => "fixed_strike"}}

      assert {:rolled, [], []} = SimActivator.roll_expiring(unresolvable)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
      assert %{status: "closed", exit_reason: "manual_no_entry"} = Sim.get_sim_run!(stale_run.id)
    end

    test "stops a monitor whose contract has already expired even when the lookup may clear" do
      pool = pool_fixture(["ROLL16"])
      version = version_fixture(%{target_pool_id: pool.id, option_leg_config: fixed_leg_config()})
      run_on(version, "ROLL16", et_expiry(-1))
      {:ok, [pid], []} = SimActivator.activate(version)
      ref = Process.monitor(pid)

      hub_down = %{version | option_leg_config: hub_dependent_config()}

      assert {:rolled, [], []} = SimActivator.roll_expiring(hub_down)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
    end

    test "only: limits the roll to the given symbols" do
      pool = pool_fixture(["ROLL17", "ROLL18"])
      version = version_fixture(%{target_pool_id: pool.id, option_leg_config: fixed_leg_config()})
      run_on(version, "ROLL17", et_expiry(1))
      run_on(version, "ROLL18", et_expiry(1))
      {:ok, _pids, []} = SimActivator.activate(version)

      assert {:rolled, ["ROLL18"], []} = SimActivator.roll_expiring(version, only: ["ROLL18"])

      assert [%{expiry: expiry17}] =
               Enum.filter(Sim.list_open_sim_runs(version), &(&1.symbol == "ROLL17"))

      assert expiry17 == et_expiry(1)
    end

    test "roll_expiring_contracts/0 reports only the versions it acted on" do
      pool = pool_fixture(["ROLL8"])
      version = version_fixture(%{target_pool_id: pool.id, option_leg_config: fixed_leg_config()})
      _stale = run_on(version, "ROLL8", et_expiry(0))
      {:ok, [_pid], []} = SimActivator.activate(version)

      quiet_pool = pool_fixture(["ROLL9"])

      quiet =
        version_fixture(%{target_pool_id: quiet_pool.id, option_leg_config: fixed_leg_config()})

      {:ok, [_quiet_pid], []} = SimActivator.activate(quiet)

      results = SimActivator.roll_expiring_contracts()

      assert {version.id, {:rolled, ["ROLL8"], []}} in results
      refute List.keymember?(results, quiet.id, 0)
    end
  end
end
