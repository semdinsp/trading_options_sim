defmodule TradingOptionsSim.Sim.Workers.ContractRollWorkerTest do
  use TradingOptionsSim.DataCase, async: false
  use Oban.Testing, repo: TradingOptionsSim.Repo

  import Ecto.Query

  alias TradingOptionsSim.{ContractMonitor, Repo, Sim, SimActivator}
  alias TradingOptionsSim.Sim.StrategyVersion
  alias TradingOptionsSim.Sim.Workers.ContractRollWorker

  test "perform/1 succeeds with nothing to roll" do
    assert :ok = ContractRollWorker.perform(%Oban.Job{})
    refute_enqueued(worker: ContractRollWorker)
  end

  test "is scheduled in the cron table and reported by cron_worker_health/0" do
    assert ContractRollWorker in Enum.map(TradingOptionsSim.Sim.cron_worker_health(), & &1.worker)

    crontab =
      :trading_options_sim
      |> Application.fetch_env!(Oban)
      |> Keyword.fetch!(:plugins)
      |> Enum.find_value(fn
        {Oban.Plugins.Cron, opts} -> Keyword.fetch!(opts, :crontab)
        _ -> nil
      end)

    assert {"0 13 * * 1-5", ContractRollWorker} in crontab
  end

  describe "a kept monitor" do
    setup do
      {:ok, pool} = Sim.create_target_pool(%{name: "Pool #{System.unique_integer([:positive])}"})
      {:ok, _} = Sim.add_target_pool_member(pool, %{symbol: "ROLLW1"})
      {:ok, strategy} = Sim.create_strategy(%{name: "Roll Worker Test"})

      {:ok, version} =
        Sim.create_strategy_version(strategy, %{
          version: 1,
          target_pool_id: pool.id,
          position_sizing: %{"method" => "fixed_qty", "qty" => 1},
          option_leg_config: %{
            "expiry_selection" => "fixed",
            "fixed_expiry" => "20271231",
            "strike_selection" => "fixed_strike",
            "fixed_strike" => "150.00",
            "right" => "C"
          }
        })

      expiry =
        DateTime.now!("America/New_York")
        |> DateTime.to_date()
        |> Date.add(1)
        |> Calendar.strftime("%Y%m%d")

      {:ok, _run} =
        Sim.open_sim_run(version, %{
          symbol: "ROLLW1",
          expiry: expiry,
          strike: Decimal.new("150.00"),
          right: "C",
          multiplier: 100,
          direction: "long"
        })

      {:ok, [pid], []} = SimActivator.activate(version)
      Sim.mark_activated(version)

      # An atm_offset config needs the hub for spot; with no hub in tests
      # the lookup fails the transient way, as a missing pre-market spot
      # would.
      Repo.update_all(from(v in StrategyVersion, where: v.id == ^version.id),
        set: [
          option_leg_config: %{
            "expiry_selection" => "dte_target",
            "dte_target" => 45,
            "strike_selection" => "atm_offset",
            "strike_offset" => 0,
            "right" => "C"
          }
        ]
      )

      %{version: version, pid: pid}
    end

    test "the cron run keeps it and enqueues one retry for the kept symbol", %{
      version: version,
      pid: pid
    } do
      assert version.id in Enum.map(Sim.list_active_strategy_versions(), & &1.id)
      expected_at = ContractRollWorker.retry_time(DateTime.utc_now())

      assert :ok = ContractRollWorker.perform(%Oban.Job{})
      assert ContractMonitor.monitors_for_version(version.id) == [{"ROLLW1", pid}]

      assert_enqueued(
        worker: ContractRollWorker,
        args: %{"retry" => %{version.id => ["ROLLW1"]}},
        scheduled_at: {expected_at, delta: 5}
      )

      # A second run the same day doesn't add a second retry.
      assert :ok = ContractRollWorker.perform(%Oban.Job{})
      assert [_one] = all_enqueued(worker: ContractRollWorker)
    end

    test "the retry doesn't enqueue another", %{version: version, pid: pid} do
      assert :ok =
               ContractRollWorker.perform(%Oban.Job{
                 args: %{"retry" => %{version.id => ["ROLLW1"]}}
               })

      assert ContractMonitor.monitors_for_version(version.id) == [{"ROLLW1", pid}]
      refute_enqueued(worker: ContractRollWorker)
    end

    test "the retry rolls the monitor once the lookup works", %{version: version, pid: pid} do
      ref = Process.monitor(pid)

      Repo.update_all(from(v in StrategyVersion, where: v.id == ^version.id),
        set: [option_leg_config: version.option_leg_config]
      )

      assert :ok =
               ContractRollWorker.perform(%Oban.Job{
                 args: %{"retry" => %{version.id => ["ROLLW1"]}}
               })

      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
      assert [%{expiry: "20271231"}] = Sim.list_open_sim_runs(version)
    end

    test "the retry skips a version retired since the morning roll", %{version: version, pid: pid} do
      Repo.update_all(from(v in StrategyVersion, where: v.id == ^version.id),
        set: [lifecycle_stage: "retired", option_leg_config: version.option_leg_config]
      )

      assert :ok =
               ContractRollWorker.perform(%Oban.Job{
                 args: %{"retry" => %{version.id => ["ROLLW1"], Ecto.UUID.generate() => ["X"]}}
               })

      assert ContractMonitor.monitors_for_version(version.id) == [{"ROLLW1", pid}]
    end
  end

  test "kept_for_retry/1 maps versions to the symbols worth retrying" do
    results = [
      {"a", {:rolled, ["SPY"], []}},
      {"b", {:rolled, [], [{"XLF", :no_spot}]}},
      {"c", {:deactivated, 1}},
      {"d", :waiting},
      {"e", {:rolled, [], [{"QQQ", :same_contract}]}}
    ]

    assert ContractRollWorker.kept_for_retry(results) == %{"b" => ["XLF"]}
  end

  test "retry_time/1 is 14:45 UTC the same day, or 15 minutes on when that has passed" do
    assert ContractRollWorker.retry_time(~U[2026-12-11 13:00:12Z]) == ~U[2026-12-11 14:45:00Z]
    assert ContractRollWorker.retry_time(~U[2026-12-11 15:00:00Z]) == ~U[2026-12-11 15:15:00Z]
  end
end
