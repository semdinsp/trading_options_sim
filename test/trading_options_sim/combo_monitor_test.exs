defmodule TradingOptionsSim.ComboMonitorTest do
  use TradingOptionsSim.DataCase, async: false

  alias TradingOptionsSim.{ComboMonitor, ContractMonitor, Sim, SimActivator}
  alias TradingOptionsSim.Sim.{SimFill, SimRun}

  @expiry "20271231"

  defp d(s), do: Decimal.new(s)

  @default_rules %{
    "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
    "exit" => %{"signal" => "run_underlying_price", "op" => "lt", "value" => 0}
  }

  defp version_fixture(params \\ %{}, rules \\ @default_rules) do
    {:ok, strategy} = Sim.create_strategy(%{name: "Combo #{System.unique_integer([:positive])}"})

    {:ok, version} =
      Sim.create_strategy_version(strategy, %{
        version: 1,
        direction: "short",
        position_sizing: %{"method" => "fixed_qty", "qty" => 1},
        option_leg_config: %{
          "expiry_selection" => "fixed",
          "fixed_expiry" => @expiry,
          "multi_leg" => %{"structure" => "put_credit_spread", "short_offset" => 5, "width" => 5}
        },
        rules: rules,
        params:
          Map.merge(
            %{
              "risk_controls" => %{
                "method" => "percent_of_entry",
                "stop_loss_percent" => 100,
                "take_profit_percent" => 50
              }
            },
            params
          )
      })

    version
  end

  # A 145/140 put credit spread on a $150 underlying.
  defp legs do
    [
      %{leg_index: 0, right: "P", side: "short", strike: d("145"), expiry: @expiry, ratio: 1},
      %{leg_index: 1, right: "P", side: "long", strike: d("140"), expiry: @expiry, ratio: 1}
    ]
  end

  defp always_open_exchange do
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
      |> Repo.insert()

    {:ok, _} =
      %TradingOptionsSim.Sim.ExchangeSession{}
      |> TradingOptionsSim.Sim.ExchangeSession.changeset(%{
        exchange: exchange,
        exchange_trading_hours_id: hours.id
      })
      |> Repo.insert()

    exchange
  end

  defp start_combo(version, symbol) do
    {:ok, run} =
      Sim.open_sim_run(version, %{
        symbol: symbol,
        expiry: @expiry,
        strike: d("145"),
        right: "P",
        direction: "short",
        structure: "put_credit_spread"
      })

    spec = %{
      id: {ComboMonitor, System.unique_integer([:positive])},
      start:
        {ComboMonitor, :start_link,
         [
           [
             strategy_version: version,
             symbol: symbol,
             sim_run_id: run.id,
             structure: "put_credit_spread",
             legs: legs(),
             exchange: always_open_exchange()
           ]
         ]},
      restart: :transient
    }

    {:ok, pid} = start_supervised(spec)
    {pid, run}
  end

  defp tick(pid, symbol, last) do
    message =
      %{type: :price, symbol: symbol, source: :ibkr, data: %{last: last}}
      |> Map.put(:__struct__, TradingHub.Message)

    Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:#{symbol}", message)
    _ = ContractMonitor.snapshot(pid)
    :ok
  end

  defp fills(run_id, kind) do
    Repo.all(
      from f in SimFill,
        where: f.sim_run_id == ^run_id and f.kind == ^kind,
        order_by: f.leg_index
    )
  end

  defp entered(run_id), do: Repo.get!(SimRun, run_id) |> Repo.preload(:legs)

  describe "entry" do
    test "sells the short leg and buys the wing together, at a net credit" do
      version = version_fixture()
      {pid, run} = start_combo(version, "CMB1")

      tick(pid, "CMB1", 150.0)

      run = entered(run.id)
      assert run.entry_at
      assert run.structure == "put_credit_spread"

      [short_fill, long_fill] = fills(run.id, "entry")
      assert {short_fill.leg_index, short_fill.action} == {0, "sell"}
      assert {long_fill.leg_index, long_fill.action} == {1, "buy"}

      # The run's entry price is the NET credit: short premium less wing.
      credit = Decimal.sub(short_fill.fill_price, long_fill.fill_price)
      assert Decimal.gt?(credit, 0)
      assert Decimal.equal?(run.entry_price, credit)

      # Legs recorded with their own fill prices.
      assert [%{side: "short"} = s, %{side: "long"} = l] = run.legs
      assert Decimal.equal?(s.entry_price, short_fill.fill_price)
      assert Decimal.equal?(l.entry_price, long_fill.fill_price)

      # R denominator = max loss = (width - credit) x 100.
      assert Decimal.equal?(
               run.risk_at_entry,
               d("5") |> Decimal.sub(credit) |> Decimal.mult(100)
             )

      assert run.context["risk_basis"] == "max_loss"

      # Stop/target on the credit, short direction: SL100 = 2x, TP50 = 0.5x.
      assert Decimal.equal?(
               Decimal.round(run.stop_loss_price, 2),
               Decimal.round(Decimal.mult(credit, 2), 2)
             )

      assert Decimal.equal?(
               Decimal.round(run.take_profit_price, 2),
               Decimal.round(Decimal.div(credit, 2), 2)
             )
    end

    test "the snapshot describes the combo, with the primary short leg as its contract" do
      version = version_fixture()
      {pid, _run} = start_combo(version, "CMB2")
      tick(pid, "CMB2", 150.0)

      snap = ContractMonitor.snapshot(pid)
      assert snap.structure == "put_credit_spread"
      assert {snap.symbol, snap.expiry, snap.right} == {"CMB2", @expiry, "P"}
      assert Decimal.equal?(snap.strike, d("145"))
      assert snap.position_open?
      assert snap.last_snapshot["run_current_price"] > 0
      assert snap.last_snapshot["run_underlying_price"] == 150.0
    end

    test "is found through the shared monitor registry" do
      version = version_fixture()
      {pid, _run} = start_combo(version, "CMB3")

      assert ComboMonitor.whereis(version.id, "CMB3") == pid
      assert ContractMonitor.monitors_for_version(version.id) == [{"CMB3", pid}]
    end
  end

  describe "skip entry when the exit rule is already true" do
    # Entry > 100 and exit > 140 both hold at 150.
    @overlap %{
      "entry" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 100},
      "exit" => %{"signal" => "run_underlying_price", "op" => "gt", "value" => 140}
    }

    test "skips while the exit rule is true and enters once it reads false" do
      {pid, run} = start_combo(version_fixture(%{}, @overlap), "CMBG1")

      tick(pid, "CMBG1", 150.0)
      snap = ContractMonitor.snapshot(pid)
      refute snap.position_open?
      assert snap.entries_skipped_exit_true == 1
      assert fills(run.id, "entry") == []

      tick(pid, "CMBG1", 130.0)
      assert ContractMonitor.snapshot(pid).position_open?
      assert length(fills(run.id, "entry")) == 2
    end

    test "params skip_entry_when_exit_true false enters as before" do
      version = version_fixture(%{"skip_entry_when_exit_true" => false}, @overlap)
      {pid, run} = start_combo(version, "CMBG2")

      tick(pid, "CMBG2", 150.0)
      snap = ContractMonitor.snapshot(pid)
      assert snap.skip_entry_when_exit_true == false
      assert snap.entries_skipped_exit_true == 0
      assert length(fills(run.id, "entry")) == 2
    end
  end

  describe "exits" do
    test "takes profit when the spread decays, recording every leg's exit" do
      version = version_fixture()
      {pid, run} = start_combo(version, "CMB4")
      tick(pid, "CMB4", 150.0)

      # Far above both strikes the spread is nearly worthless.
      tick(pid, "CMB4", 400.0)

      run = entered(run.id)
      assert run.status == "closed"
      assert run.exit_reason == "take_profit"
      assert Decimal.gt?(run.realized_pnl, 0)

      assert [%{action: "buy", leg_index: 0}, %{action: "sell", leg_index: 1}] =
               fills(run.id, "exit")

      assert Enum.all?(run.legs, & &1.exit_price)

      # P&L = (entry net - exit net) x 100.
      assert Decimal.equal?(
               run.realized_pnl,
               run.entry_price |> Decimal.sub(run.exit_price) |> Decimal.mult(100)
             )
    end

    test "stops out when the spread goes against it, losing no more than its max loss" do
      version = version_fixture()
      {pid, run} = start_combo(version, "CMB5")
      tick(pid, "CMB5", 150.0)

      # Deep in the money the spread trades near its full width, past
      # the 2x-credit stop even with this far expiry's time value.
      tick(pid, "CMB5", 60.0)

      run = entered(run.id)
      assert run.exit_reason == "stop_loss"
      assert Decimal.lt?(run.realized_pnl, 0)
      refute Decimal.lt?(run.realized_pnl, Decimal.negate(run.risk_at_entry))
    end

    test "force_close flattens every leg (deactivate, EodCloser)" do
      version = version_fixture()
      {pid, run} = start_combo(version, "CMB6")
      tick(pid, "CMB6", 150.0)

      :ok = ContractMonitor.force_close(pid, :manual)

      run = entered(run.id)
      assert run.exit_reason == "manual"
      assert length(fills(run.id, "exit")) == 2
      refute ContractMonitor.snapshot(pid).position_open?
    end

    test "re-enters on a fresh run after an exit, never reusing the closed one" do
      version = version_fixture()
      {pid, run} = start_combo(version, "CMB7")
      tick(pid, "CMB7", 150.0)
      :ok = ContractMonitor.force_close(pid, :manual)

      tick(pid, "CMB7", 150.0)

      runs = Repo.all(from r in SimRun, where: r.strategy_version_id == ^version.id)
      assert length(runs) == 2
      new_run = Enum.find(runs, &(&1.id != run.id))
      assert new_run.structure == "put_credit_spread"
      assert new_run.entry_at
    end
  end

  # 2026-11-02: monitors that crashed mid-position were restarted by their
  # supervisor from the activation-time opts and came back flat.
  describe "restart after a crash" do
    test "resumes the open combo and exits that same run" do
      version = version_fixture()
      {pid, run} = start_combo(version, "CMB9")
      tick(pid, "CMB9", 150.0)
      assert entered(run.id).entry_at

      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      new_pid = await_restart(version.id, "CMB9", pid)
      assert ContractMonitor.snapshot(new_pid).position_open?

      tick(new_pid, "CMB9", 150.0)
      assert length(fills(run.id, "entry")) == 2
      :ok = ContractMonitor.force_close(new_pid, :manual)

      run = entered(run.id)
      assert run.status == "closed"
      assert run.exit_reason == "manual"

      assert Repo.aggregate(
               from(r in SimRun, where: r.strategy_version_id == ^version.id),
               :count
             ) == 1
    end

    test "nothing trades while the open-run read is pending" do
      version = version_fixture()
      {pid, run} = start_combo(version, "CMB10")
      :sys.replace_state(pid, &%{&1 | resume_pending?: true})

      tick(pid, "CMB10", 150.0)
      assert fills(run.id, "entry") == []

      send(pid, :resume_from_db)
      tick(pid, "CMB10", 150.0)
      assert ContractMonitor.snapshot(pid).position_open?
    end
  end

  defp await_restart(version_id, symbol, old_pid, tries \\ 50) do
    case ComboMonitor.whereis(version_id, symbol) do
      pid when is_pid(pid) and pid != old_pid ->
        pid

      _ when tries > 0 ->
        Process.sleep(20)
        await_restart(version_id, symbol, old_pid, tries - 1)

      _ ->
        flunk("combo monitor was not restarted")
    end
  end

  describe "long straddle" do
    defp straddle_fixture(params \\ %{}, rules \\ @default_rules) do
      {:ok, strategy} =
        Sim.create_strategy(%{name: "Straddle #{System.unique_integer([:positive])}"})

      {:ok, version} =
        Sim.create_strategy_version(strategy, %{
          version: 1,
          direction: "long",
          position_sizing: %{"method" => "fixed_qty", "qty" => 1},
          option_leg_config: %{
            "expiry_selection" => "fixed",
            "fixed_expiry" => @expiry,
            "multi_leg" => %{"structure" => "long_straddle"}
          },
          rules: rules,
          params:
            Map.merge(
              %{
                "risk_controls" => %{
                  "method" => "percent_of_entry",
                  "stop_loss_percent" => 10,
                  "take_profit_percent" => 30
                }
              },
              params
            )
        })

      version
    end

    defp start_straddle(version, symbol, overrides \\ []) do
      {:ok, run} =
        Sim.open_sim_run(version, %{
          symbol: symbol,
          expiry: @expiry,
          strike: d("150"),
          right: "P",
          direction: "long",
          structure: "long_straddle"
        })

      legs = [
        %{leg_index: 0, right: "P", side: "long", strike: d("150"), expiry: @expiry, ratio: 1},
        %{leg_index: 1, right: "C", side: "long", strike: d("150"), expiry: @expiry, ratio: 1}
      ]

      opts = [
        strategy_version: version,
        symbol: symbol,
        sim_run_id: run.id,
        structure: "long_straddle",
        legs: legs,
        exchange: always_open_exchange()
      ]

      opts = Keyword.merge(opts, overrides)

      {:ok, pid} =
        start_supervised(%{
          id: {ComboMonitor, System.unique_integer([:positive])},
          start: {ComboMonitor, :start_link, [opts]},
          restart: :transient
        })

      {pid, run}
    end

    test "buys both legs for a net debit, which is its max loss" do
      {pid, run} = start_straddle(straddle_fixture(), "STR1")
      tick(pid, "STR1", 150.0)

      [put, call] = fills(run.id, "entry")
      assert {put.action, call.action} == {"buy", "buy"}

      run = entered(run.id)
      debit = Decimal.add(put.fill_price, call.fill_price)
      assert Decimal.equal?(run.entry_price, debit)
      assert Decimal.equal?(run.risk_at_entry, Decimal.mult(debit, 100))

      # Long levels on the debit: the stop below it, the target above.
      assert Decimal.lt?(run.stop_loss_price, debit)
      assert Decimal.gt?(run.take_profit_price, debit)

      snap = ContractMonitor.snapshot(pid)
      assert snap.direction == "long"
      assert snap.last_snapshot["run_current_price"] > 0
      # Long options: gains from vol, loses to time.
      assert snap.last_snapshot["run_vega"] > 0
      assert snap.last_snapshot["run_theta"] < 0
    end

    test "takes profit on a big move, either way" do
      for {symbol, last} <- [{"STR2", 300.0}, {"STR3", 40.0}] do
        {pid, run} = start_straddle(straddle_fixture(), symbol)
        tick(pid, symbol, 150.0)
        tick(pid, symbol, last)

        run = entered(run.id)
        assert run.exit_reason == "take_profit"
        assert Enum.map(fills(run.id, "exit"), & &1.action) == ["sell", "sell"]

        assert Decimal.equal?(
                 run.realized_pnl,
                 run.exit_price |> Decimal.sub(run.entry_price) |> Decimal.mult(100)
               )

        assert Decimal.gt?(run.realized_pnl, 0)
      end
    end

    test "stops out when its value falls, at a loss" do
      {pid, run} = start_straddle(straddle_fixture(), "STR4")
      tick(pid, "STR4", 150.0)
      :sys.replace_state(pid, &%{&1 | implied_volatility: 0.05})
      tick(pid, "STR4", 150.0)

      run = entered(run.id)
      assert run.exit_reason == "stop_loss"
      assert Decimal.lt?(run.realized_pnl, 0)
    end

    test "an expired straddle settles at intrinsic value" do
      {pid, run} = start_straddle(straddle_fixture(), "STR5")
      tick(pid, "STR5", 150.0)
      :sys.replace_state(pid, &%{&1 | expiry: "20200117"})
      tick(pid, "STR5", 160.0)

      run = entered(run.id)
      assert run.exit_reason == "expiry"
      assert Decimal.equal?(run.exit_price, d("10"))
    end

    test "max_hold_sessions closes it, even inside min_hold_seconds" do
      params = %{"max_hold_sessions" => 3, "min_hold_seconds" => 90 * 86_400}
      {pid, run} = start_straddle(straddle_fixture(params), "STR6")
      tick(pid, "STR6", 150.0)

      tick(pid, "STR6", 150.0)
      assert ContractMonitor.snapshot(pid).position_open?

      :sys.replace_state(pid, &%{&1 | entered_at: DateTime.add(DateTime.utc_now(), -14, :day)})
      tick(pid, "STR6", 150.0)
      assert entered(run.id).exit_reason == "max_hold"
    end

    test "max_hold_sessions waits for the session to open" do
      {pid, _run} = start_straddle(straddle_fixture(%{"max_hold_sessions" => 3}), "STR8")
      tick(pid, "STR8", 150.0)

      # An exchange with no seeded session reads as closed.
      :sys.replace_state(
        pid,
        &%{
          &1
          | entered_at: DateTime.add(DateTime.utc_now(), -14, :day),
            exchange: "NO_SUCH_EXCHANGE"
        }
      )

      tick(pid, "STR8", 150.0)
      assert ContractMonitor.snapshot(pid).position_open?
    end

    # Both legs quoted 5.00 x 7.00 around a price of 6.00.
    defp start_quoted_straddle(symbol, stop_percent) do
      params = %{
        "risk_controls" => %{
          "method" => "percent_of_entry",
          "stop_loss_percent" => stop_percent,
          "take_profit_percent" => 60
        }
      }

      occs = ["#{symbol}_P", "#{symbol}_C"]

      legs =
        for {{right, occ}, i} <- Enum.with_index(Enum.zip(["P", "C"], occs)) do
          %{
            leg_index: i,
            right: right,
            side: "long",
            strike: d("150"),
            expiry: @expiry,
            ratio: 1,
            occ_symbol: occ
          }
        end

      {pid, run} =
        start_straddle(straddle_fixture(params), symbol,
          legs: legs,
          pricing_backend: :ibkr_live
        )

      _ = ContractMonitor.snapshot(pid)

      for occ <- occs do
        listener = TradingOptionsSim.Pricing.IBKRLive.whereis(occ)

        on_exit(fn ->
          DynamicSupervisor.terminate_child(TradingOptionsSim.MonitorSupervisor, listener)
        end)

        for data <- [
              %{
                implied_vol: 0.3,
                delta: 0.5,
                opt_price: 6.0,
                gamma: 0.02,
                vega: 0.15,
                theta: -0.03,
                und_price: 150.0
              },
              %{bid: 5.0, bid_size: 10},
              %{ask: 7.0, ask_size: 10}
            ] do
          message =
            %{type: :price, symbol: occ, source: :ibkr, data: data}
            |> Map.put(:__struct__, TradingHub.Message)

          Phoenix.PubSub.broadcast(TradingOptionsSim.PubSub, "prices:#{occ}", message)
        end

        {:ok, _} = TradingOptionsSim.Pricing.IBKRLive.latest(occ)
      end

      {pid, run}
    end

    test "with quotes it pays up from mid to enter and gives up from mid to exit" do
      {pid, run} = start_quoted_straddle("STRQ1", 30)
      tick(pid, "STRQ1", 150.0)

      snap = ContractMonitor.snapshot(pid)
      assert snap.last_snapshot["run_bid"] == 10.0
      assert snap.last_snapshot["run_ask"] == 14.0

      # A quarter of each leg's 2.00 spread: 6.50 in.
      assert Decimal.equal?(entered(run.id).entry_price, d("13.00"))

      :ok = ContractMonitor.force_close(pid, :manual)
      run = entered(run.id)
      assert Decimal.lt?(run.exit_price, d("12.00"))
      assert Decimal.lt?(run.realized_pnl, 0)
    end

    test "a book so wide that the stop is already near the mark blocks the entry" do
      # Debit 13.00 with a 10% stop: 11.70, and the mark is 12.00.
      {pid, run} = start_quoted_straddle("STRQ2", 10)
      tick(pid, "STRQ2", 150.0)
      refute ContractMonitor.snapshot(pid).position_open?
      assert fills(run.id, "entry") == []
    end

    test "without max_hold_sessions a long hold stays open" do
      {pid, _run} = start_straddle(straddle_fixture(), "STR7")
      tick(pid, "STR7", 150.0)
      :sys.replace_state(pid, &%{&1 | entered_at: DateTime.add(DateTime.utc_now(), -14, :day)})
      tick(pid, "STR7", 150.0)
      assert ContractMonitor.snapshot(pid).position_open?
    end
  end

  describe "roll_expiring/2 on combos" do
    defp rollable(symbol, expiry \\ @expiry, overrides \\ []) do
      {:ok, pool} =
        Sim.create_target_pool(%{name: "Combo roll #{System.unique_integer([:positive])}"})

      {:ok, _} = Sim.add_target_pool_member(pool, %{symbol: symbol})

      {:ok, version} =
        version_fixture()
        |> Ecto.Changeset.change(target_pool_id: pool.id)
        |> Repo.update()

      {:ok, [pid], _} =
        activate_on(version, symbol, Enum.map(legs(), &%{&1 | expiry: expiry}), overrides)

      {version, pid}
    end

    # activate/1 needs the hub to resolve legs, so start from an open flat
    # run's monitor directly under the app's supervisor.
    defp activate_on(version, symbol, legs, overrides) do
      {:ok, run} =
        Sim.open_sim_run(version, %{
          symbol: symbol,
          expiry: hd(legs).expiry,
          strike: d("145"),
          right: "P",
          direction: "short",
          structure: "put_credit_spread"
        })

      opts = [
        strategy_version: version,
        symbol: symbol,
        sim_run_id: run.id,
        structure: "put_credit_spread",
        legs: legs
      ]

      opts = Keyword.merge(opts, overrides)

      {:ok, pid} =
        DynamicSupervisor.start_child(TradingOptionsSim.MonitorSupervisor, %{
          id: {:combo, version.id, symbol},
          start: {ComboMonitor, :start_link, [opts]},
          restart: :transient
        })

      on_exit(fn ->
        with pid when is_pid(pid) <- ComboMonitor.whereis(version.id, symbol),
             do: DynamicSupervisor.terminate_child(TradingOptionsSim.MonitorSupervisor, pid)
      end)

      {:ok, [pid], []}
    end

    defp resolver(short, long, expiry \\ @expiry) do
      fn _symbol, _config ->
        [l0, l1] = legs()

        {:ok,
         %{
           expiry: expiry,
           legs: [
             %{l0 | strike: d(short), expiry: expiry},
             %{l1 | strike: d(long), expiry: expiry}
           ]
         }}
      end
    end

    defp strikes(version, symbol) do
      pid = ComboMonitor.whereis(version.id, symbol)
      snap = ContractMonitor.snapshot(pid)
      {snap.expiry, Enum.map(snap.legs, &Decimal.to_string(&1.strike))}
    end

    test "moves a flat combo whose strikes have drifted, closing its unentered run" do
      {version, old} = rollable("CRL1")
      ref = Process.monitor(old)

      assert {:rolled, ["CRL1"], []} =
               SimActivator.roll_expiring(version, resolve_combo: resolver("165", "160"))

      assert_receive {:DOWN, ^ref, :process, ^old, _}, 1_000
      assert strikes(version, "CRL1") == {@expiry, ["165", "160"]}
      assert [%{strike: strike}] = Sim.list_open_sim_runs(version)
      assert Decimal.equal?(strike, d("165"))
    end

    test "moves a flat combo to the leg config's newer expiry" do
      {version, _} = rollable("CRL2")

      assert {:rolled, ["CRL2"], []} =
               SimActivator.roll_expiring(version,
                 resolve_combo: resolver("145", "140", "20280121")
               )

      assert strikes(version, "CRL2") == {"20280121", ["145", "140"]}
      assert [%{expiry: "20280121"}] = Sim.list_open_sim_runs(version)
    end

    test "leaves a flat combo alone when its legs haven't moved" do
      {version, pid} = rollable("CRL3")

      assert SimActivator.roll_expiring(version, resolve_combo: resolver("145", "140")) == :none
      assert ComboMonitor.whereis(version.id, "CRL3") == pid
    end

    test "never moves a combo that holds a position" do
      {version, pid} = rollable("CRL4")
      tick(pid, "CRL4", 150.0)
      assert ContractMonitor.snapshot(pid).position_open?

      assert SimActivator.roll_expiring(version, resolve_combo: resolver("165", "160")) == :none
      assert ComboMonitor.whereis(version.id, "CRL4") == pid
    end

    # A supervisor shutdown skips terminate/2 (monitors don't trap exits),
    # which left the old legs' IBKR lines subscribed after every roll.
    test "releases the old legs' option listeners" do
      alias TradingOptionsSim.Pricing.IBKRLive

      occs = ["CRL9_A", "CRL9_B"]

      legs =
        for {leg, occ} <- Enum.zip(legs(), occs), do: Map.put(leg, :occ_symbol, occ)

      {version, pid} = rollable("CRL9", @expiry, legs: legs, pricing_backend: :ibkr_live)
      _ = ContractMonitor.snapshot(pid)
      listeners = Enum.map(occs, &IBKRLive.whereis/1)
      assert Enum.all?(listeners, &is_pid/1)
      refs = Enum.map(listeners, &Process.monitor/1)

      assert {:rolled, ["CRL9"], []} =
               SimActivator.roll_expiring(version, resolve_combo: resolver("165", "160"))

      for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 1_000)
    end

    test "keeps a combo that entered while the lookup ran" do
      {version, pid} = rollable("CRL6")
      moved = resolver("165", "160")

      enter_then_resolve = fn symbol, config ->
        tick(pid, "CRL6", 150.0)
        moved.(symbol, config)
      end

      assert {:rolled, [], [{"CRL6", :entered}]} =
               SimActivator.roll_expiring(version, resolve_combo: enter_then_resolve)

      assert ContractMonitor.snapshot(pid).position_open?
    end

    test "an expiring combo survives a lookup that may clear, not a permanent failure" do
      tomorrow =
        DateTime.now!("America/New_York")
        |> DateTime.to_date()
        |> Date.add(1)
        |> Calendar.strftime("%Y%m%d")

      {version, pid} = rollable("CRL7", tomorrow)
      fail = fn reason -> [resolve_combo: fn _, _ -> {:error, reason} end] end

      assert {:rolled, [], [{"CRL7", :no_spot}]} =
               SimActivator.roll_expiring(version, fail.(:no_spot))

      assert ComboMonitor.whereis(version.id, "CRL7") == pid

      assert {:rolled, [], []} = SimActivator.roll_expiring(version, fail.(:no_listed_contract))
      # The registry can list a stopped monitor for an instant, so whereis/2
      # may still return the old pid here, but never a replacement's.
      refute Process.alive?(pid)
      assert ComboMonitor.whereis(version.id, "CRL7") in [nil, pid]
      assert Sim.list_open_sim_runs(version) == []
    end

    test "the daily roll covers active combos" do
      {version, pid} = rollable("CRL8")
      {:ok, _} = Sim.mark_activated(version)

      # No hub in tests, so the real lookup fails and the combo is kept.
      assert {:rolled, [], [{"CRL8", _reason}]} =
               SimActivator.roll_expiring_contracts() |> Map.new() |> Map.get(version.id)

      assert ComboMonitor.whereis(version.id, "CRL8") == pid
    end

    test "keeps its contracts when the lookup fails, for the later retry" do
      {version, pid} = rollable("CRL5")

      for reason <- [:no_spot, :no_listed_contract] do
        assert {:rolled, [], [{"CRL5", ^reason}]} =
                 SimActivator.roll_expiring(version,
                   resolve_combo: fn _, _ -> {:error, reason} end
                 )
      end

      assert ComboMonitor.whereis(version.id, "CRL5") == pid
    end
  end

  describe "promotion" do
    alias TradingOptionsSim.Sim.PromotionExport

    defp straddle(overrides \\ []) do
      Map.merge(
        %{
          direction: "long",
          option_leg_config: %{
            "expiry_selection" => "dte_target",
            "dte_target" => 90,
            "multi_leg" => %{"structure" => "long_straddle"}
          },
          params: %{
            "max_hold_sessions" => 10,
            "risk_controls" => %{
              "method" => "percent_of_entry",
              "stop_loss_percent" => 30,
              "take_profit_percent" => 30
            }
          }
        },
        Map.new(overrides)
      )
    end

    test "a credit spread is not exported, even with valid risk controls" do
      version = version_fixture()

      assert {:error, {:not_promotable, [reason]}} =
               PromotionExport.build(version.id)

      assert reason =~ "multi_leg"
    end

    test "credit structures are refused, naming the structure" do
      for structure <- ["call_credit_spread", "iron_condor"] do
        config = %{"multi_leg" => %{"structure" => structure, "short_offset" => 5, "width" => 5}}
        assert [reason] = PromotionExport.combo_reasons(straddle(option_leg_config: config))
        assert reason =~ structure
      end
    end

    test "a long_straddle exports its leg config and params unchanged" do
      straddle = straddle()
      changes = Map.take(straddle, [:direction, :option_leg_config, :params])
      {:ok, version} = version_fixture() |> Ecto.Changeset.change(changes) |> Repo.update()

      assert {:ok, export} = PromotionExport.build(version.id)
      assert export["direction"] == "long"
      assert export["option_leg_config"] == straddle.option_leg_config
      assert export["params"] == straddle.params
      assert export["params"]["max_hold_sessions"] == 10
    end

    test "a long_straddle trading_live would reject is refused, saying why" do
      config = straddle().option_leg_config
      with_config = &straddle(option_leg_config: Map.merge(config, &1))

      for {version, text} <- [
            {straddle(direction: "short"), "direction"},
            {with_config.(%{"right" => "C"}), "right"},
            {with_config.(%{"strike_offset" => 1}), "strike_offset"},
            {with_config.(%{"delta_target" => 0.5}), "delta_target"},
            {with_config.(%{"strike_selection" => "delta"}), "strike_selection"},
            {with_config.(%{"multi_leg" => %{"structure" => "long_straddle", "ratio" => 2}}),
             "multi_leg.ratio"},
            {with_config.(%{"multi_leg" => %{"structure" => "long_straddle", "width" => 5}}),
             "width"}
          ] do
        assert [reason] = PromotionExport.combo_reasons(version)
        assert reason =~ text
      end

      # Harmless values are not refused.
      harmless = %{"strike_offset" => 0, "strike_selection" => "atm_offset", "right" => nil}
      assert PromotionExport.combo_reasons(with_config.(harmless)) == []
    end

    test "a long_straddle with a delta-sized stop is refused; a single leg keeps volatility_multiple" do
      for method <- ["underlying_atr", "volatility_multiple"] do
        params = %{"risk_controls" => %{"method" => method}}
        assert [reason] = PromotionExport.combo_reasons(straddle(params: params))
        assert reason =~ method

        single = straddle(params: params, option_leg_config: %{"right" => "P"})
        assert PromotionExport.combo_reasons(single) == []
      end

      atr = %{"risk_controls" => %{"method" => "atr"}}
      assert Enum.any?(PromotionExport.not_promotable_reasons(atr), &(&1 =~ "atr"))
    end
  end

  describe "SimActivator" do
    test "resumes an entered combo on its stored legs, and deactivate flattens it" do
      version = version_fixture()

      {:ok, pool} =
        Sim.create_target_pool(%{name: "Combo pool #{System.unique_integer([:positive])}"})

      {:ok, _} = Sim.add_target_pool_member(pool, %{symbol: "CMB8"})

      {:ok, version} =
        version
        |> Ecto.Changeset.change(target_pool_id: pool.id)
        |> Repo.update()

      {:ok, run} =
        Sim.open_sim_run(version, %{
          symbol: "CMB8",
          expiry: @expiry,
          strike: d("145"),
          right: "P",
          direction: "short",
          structure: "put_credit_spread"
        })

      leg_rows =
        Enum.map(
          legs(),
          &Map.put(&1, :entry_price, if(&1.side == "short", do: d("2.00"), else: d("1.00")))
        )

      {:ok, _} =
        Sim.record_combo_entry_fills(
          run,
          [
            %{
              action: "sell",
              quantity: 1,
              fill_price: d("2.00"),
              filled_at: DateTime.utc_now(),
              commission: d("0.65"),
              leg_index: 0
            },
            %{
              action: "buy",
              quantity: 1,
              fill_price: d("1.00"),
              filled_at: DateTime.utc_now(),
              commission: d("0.65"),
              leg_index: 1
            }
          ],
          leg_rows,
          %{entry_at: DateTime.utc_now(), entry_price: d("1.00"), risk_at_entry: d("400")}
        )

      assert {:ok, [pid], _unsubscribed} = SimActivator.activate(version)
      assert ComboMonitor.whereis(version.id, "CMB8") == pid

      snap = ContractMonitor.snapshot(pid)
      assert snap.position_open?
      assert Enum.map(snap.legs, &Decimal.to_string(&1.strike)) == ["145", "140"]

      # Idempotent: a second activate reuses the running monitor.
      assert {:ok, [^pid], _} = SimActivator.activate(version)

      # No priced tick yet, so the forced close is skipped, but the
      # monitor is stopped either way.
      tick(pid, "CMB8", 150.0)
      assert {:ok, 1} = SimActivator.deactivate(version)
      assert Repo.get!(SimRun, run.id).exit_reason == "manual"
    end
  end
end
