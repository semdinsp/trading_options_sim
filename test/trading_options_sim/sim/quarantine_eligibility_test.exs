defmodule TradingOptionsSim.Sim.QuarantineEligibilityTest do
  use TradingOptionsSim.DataCase, async: true

  alias TradingOptionsSim.Sim
  alias TradingOptionsSim.Sim.Workers.QuarantineEligibilityWorker

  use Oban.Testing, repo: TradingOptionsSim.Repo

  defp strategy_fixture do
    {:ok, strategy} = Sim.create_strategy(%{name: "Test Strategy"})
    strategy
  end

  defp version_fixture(strategy, attrs \\ %{}) do
    {:ok, version} =
      Sim.create_strategy_version(
        strategy,
        Map.merge(%{version: 1, position_sizing: %{"method" => "fixed_qty", "qty" => 1}}, attrs)
      )

    version
  end

  defp no_entry_close_fixture(version) do
    {:ok, run} =
      Sim.open_sim_run(version, %{
        symbol: "TEST",
        expiry: "20271231",
        strike: Decimal.new("150.00"),
        right: "C",
        multiplier: 100,
        direction: "long"
      })

    {:ok, run} = Sim.close_run_without_entry(run, "manual_no_entry")
    run
  end

  defp target_pool_fixture do
    {:ok, pool} = Sim.create_target_pool(%{name: "Test Pool"})
    pool
  end

  # Zero-P&L closed runs on `days` distinct past dates, so a version
  # clears Sim.min_trading_days_to_retire/0 without changing its win/loss
  # totals.
  defp traded_on_days_fixture(version, days \\ Sim.min_trading_days_to_retire()) do
    for d <- 1..days,
        do:
          closed_run_fixture(
            version,
            Decimal.new("0"),
            DateTime.add(DateTime.utc_now(), -d * 86_400)
          )
  end

  # Inserts a closed sim_run directly (bypassing ContractMonitor/fill
  # recording) since these tests only care about the aggregate
  # realized_pnl a closed run leaves behind, not the fill mechanics.
  defp closed_run_fixture(version, realized_pnl, exit_at \\ DateTime.utc_now()) do
    {:ok, run} =
      Sim.open_sim_run(version, %{
        symbol: "TEST",
        expiry: "20271231",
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

    {:ok, {_fill, run}} =
      Sim.record_exit_fill(
        run,
        %{action: "sell", quantity: 1, fill_price: Decimal.new("5.00"), filled_at: exit_at},
        %{
          exit_at: exit_at,
          exit_price: Decimal.new("5.00"),
          exit_reason: "rule_exit",
          realized_pnl: realized_pnl
        }
      )

    run
  end

  describe "update_quarantine_trading_days/1" do
    test "increments quarantine_trading_days for a version with a run that closed on the given date" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")

      today = Date.utc_today()
      closed_run_fixture(version, Decimal.new("10.00"), DateTime.new!(today, ~T[15:00:00]))

      :ok = Sim.update_quarantine_trading_days(today)

      updated = Sim.get_strategy_version!(version.id)
      assert updated.quarantine_trading_days == 1
      assert updated.quarantine_last_counted_date == today
    end

    test "does not increment for a version with no run closed on the given date" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")

      today = Date.utc_today()
      :ok = Sim.update_quarantine_trading_days(today)

      updated = Sim.get_strategy_version!(version.id)
      assert updated.quarantine_trading_days == 0
      assert updated.quarantine_last_counted_date == today
    end

    test "is idempotent — re-running for the same already-counted date does not double-increment" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")

      today = Date.utc_today()
      closed_run_fixture(version, Decimal.new("10.00"), DateTime.new!(today, ~T[15:00:00]))

      :ok = Sim.update_quarantine_trading_days(today)
      :ok = Sim.update_quarantine_trading_days(today)

      assert Sim.get_strategy_version!(version.id).quarantine_trading_days == 1
    end
  end

  describe "auto_promote_eligible_discovery_versions/0" do
    test "promotes a discovery version with enough closed runs and non-negative pnl" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})

      for _ <- 1..20, do: closed_run_fixture(version, Decimal.new("1.00"))

      {:ok, [promoted]} = Sim.auto_promote_eligible_discovery_versions()

      assert promoted.id == version.id
      assert promoted.lifecycle_stage == "quarantine"
    end

    test "does not promote an arm of a running TrackExperiment experiment" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      for _ <- 1..20, do: closed_run_fixture(version, Decimal.new("1.00"))
      control = version_fixture(strategy_fixture(), %{target_pool_id: pool.id})

      {:ok, exp} =
        TrackExperiment.create_experiment(%{
          slug: "qe-promote-#{System.unique_integer([:positive])}-experiment",
          title: "promote",
          kind: "paired_ab",
          arms: [
            %{label: "A", role: "control", strategy_version_id: control.id},
            %{label: "B", role: "treatment", control: "A", strategy_version_id: version.id}
          ]
        })

      {:ok, _} = TrackExperiment.start(exp, actor: "test")

      {:ok, promoted} = Sim.auto_promote_eligible_discovery_versions()
      refute Enum.any?(promoted, &(&1.id == version.id))
      assert Sim.get_strategy_version!(version.id).lifecycle_stage == "discovery"
    end

    # Deactivating a flat monitor closes its run with no entry
    # (manual_no_entry). Those are not trades and must not pad the
    # closed-run count toward promotion.
    test "does not count runs closed without an entry toward promotion" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})

      for _ <- 1..19, do: closed_run_fixture(version, Decimal.new("1.00"))
      no_entry_close_fixture(version)

      {:ok, []} = Sim.auto_promote_eligible_discovery_versions()

      assert Sim.get_strategy_version!(version.id).lifecycle_stage == "discovery"
    end

    test "does not promote a version with too few closed runs" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})

      for _ <- 1..5, do: closed_run_fixture(version, Decimal.new("1.00"))

      {:ok, []} = Sim.auto_promote_eligible_discovery_versions()

      assert Sim.get_strategy_version!(version.id).lifecycle_stage == "discovery"
    end

    test "does not promote a version with negative total realized_pnl" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})

      for _ <- 1..20, do: closed_run_fixture(version, Decimal.new("-1.00"))

      {:ok, []} = Sim.auto_promote_eligible_discovery_versions()

      assert Sim.get_strategy_version!(version.id).lifecycle_stage == "discovery"
    end

    test "does not promote a version with no target_pool_id" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      for _ <- 1..20, do: closed_run_fixture(version, Decimal.new("1.00"))

      {:ok, []} = Sim.auto_promote_eligible_discovery_versions()

      assert Sim.get_strategy_version!(version.id).lifecycle_stage == "discovery"
    end

    # Controls are baselines, not candidates; the eligible non-control
    # beside it proves the gate still fires.
    test "never promotes an always-long control, but still promotes an eligible strategy" do
      pool = target_pool_fixture()

      {:ok, control_strategy} =
        Sim.create_strategy(%{name: "OD: Control Always-Long Put [SPY+QQQ]"})

      [control, eligible] =
        for strategy <- [control_strategy, strategy_fixture()] do
          version = version_fixture(strategy, %{target_pool_id: pool.id})
          for _ <- 1..20, do: closed_run_fixture(version, Decimal.new("1.00"))
          version
        end

      {:ok, [promoted]} = Sim.auto_promote_eligible_discovery_versions()

      assert promoted.id == eligible.id
      assert Sim.get_strategy_version!(control.id).lifecycle_stage == "discovery"
    end
  end

  describe "auto_retire_failing_quarantine_versions/0" do
    test "retires a version past the trading-days floor with a bad loss ratio" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")

      {:ok, version} =
        version
        |> Ecto.Changeset.change(quarantine_trading_days: 20)
        |> TradingOptionsSim.Repo.update()

      traded_on_days_fixture(version)

      closed_run_fixture(version, Decimal.new("-100.00"))
      closed_run_fixture(version, Decimal.new("10.00"))

      {:ok, [retired]} = Sim.auto_retire_failing_quarantine_versions()

      assert retired.id == version.id
      assert retired.lifecycle_stage == "retired"
      assert retired.retired_reason == "failed_quarantine"
    end

    test "deactivates an active version as it retires it, so it stops trading" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")
      {:ok, version} = Sim.mark_activated(version)

      {:ok, version} =
        version
        |> Ecto.Changeset.change(quarantine_trading_days: 20)
        |> TradingOptionsSim.Repo.update()

      traded_on_days_fixture(version)
      closed_run_fixture(version, Decimal.new("-100.00"))
      closed_run_fixture(version, Decimal.new("10.00"))

      assert version.id in Enum.map(Sim.list_active_strategy_versions(), & &1.id)

      {:ok, [retired]} = Sim.auto_retire_failing_quarantine_versions()

      assert retired.lifecycle_stage == "retired"
      assert %DateTime{} = retired.deactivated_at
    end

    test "does not retire a version below the trading-days floor even with a bad loss ratio" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")

      closed_run_fixture(version, Decimal.new("-100.00"))
      closed_run_fixture(version, Decimal.new("10.00"))

      {:ok, []} = Sim.auto_retire_failing_quarantine_versions()

      assert Sim.get_strategy_version!(version.id).lifecycle_stage == "quarantine"
    end

    test "does not retire a version past the floor with an acceptable loss ratio" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")

      {:ok, version} =
        version
        |> Ecto.Changeset.change(quarantine_trading_days: 20)
        |> TradingOptionsSim.Repo.update()

      traded_on_days_fixture(version)

      closed_run_fixture(version, Decimal.new("-10.00"))
      closed_run_fixture(version, Decimal.new("10.00"))

      {:ok, []} = Sim.auto_retire_failing_quarantine_versions()

      assert Sim.get_strategy_version!(version.id).lifecycle_stage == "quarantine"
    end

    # Changed 2026-10-03: losses with no wins at all is the clearest
    # failure, not an undefined ratio to skip.
    test "retires a version past the floor with losses and zero wins" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")

      {:ok, version} =
        version
        |> Ecto.Changeset.change(quarantine_trading_days: 20)
        |> TradingOptionsSim.Repo.update()

      traded_on_days_fixture(version)

      closed_run_fixture(version, Decimal.new("-10.00"))

      {:ok, [retired]} = Sim.auto_retire_failing_quarantine_versions()

      assert retired.id == version.id
      assert Sim.get_strategy_version!(version.id).lifecycle_stage == "retired"
    end

    # Healthy input: no trades at all is nothing to judge yet.
    test "does not retire a version past the floor with no closed trades" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")

      {:ok, _} =
        version
        |> Ecto.Changeset.change(quarantine_trading_days: 20)
        |> TradingOptionsSim.Repo.update()

      traded_on_days_fixture(version)

      {:ok, []} = Sim.auto_retire_failing_quarantine_versions()
    end

    test "never retires a version linked to trading_live" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")

      {:ok, version} =
        version
        |> Ecto.Changeset.change(
          quarantine_trading_days: 20,
          live_strategy_id: Ecto.UUID.generate()
        )
        |> TradingOptionsSim.Repo.update()

      traded_on_days_fixture(version)
      closed_run_fixture(version, Decimal.new("-10.00"))

      {:ok, []} = Sim.auto_retire_failing_quarantine_versions()
      assert Sim.get_strategy_version!(version.id).lifecycle_stage == "quarantine"
    end

    test "never retires a version tagged Experiment-Hold" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")

      {:ok, version} =
        version
        |> Ecto.Changeset.change(quarantine_trading_days: 20)
        |> TradingOptionsSim.Repo.update()

      traded_on_days_fixture(version)
      closed_run_fixture(version, Decimal.new("-100.00"))
      closed_run_fixture(version, Decimal.new("10.00"))

      {:ok, _} = Sim.add_tag_to_strategy_version_by_name(version, Sim.experiment_hold_tag())

      {:ok, []} = Sim.auto_retire_failing_quarantine_versions()
      assert Sim.get_strategy_version!(version.id).lifecycle_stage == "quarantine"
    end

    test "skips an arm of a running TrackExperiment experiment until it is concluded" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")

      {:ok, version} =
        version
        |> Ecto.Changeset.change(quarantine_trading_days: 20)
        |> TradingOptionsSim.Repo.update()

      traded_on_days_fixture(version)
      closed_run_fixture(version, Decimal.new("-100.00"))
      closed_run_fixture(version, Decimal.new("10.00"))

      control = version_fixture(strategy_fixture(), %{target_pool_id: pool.id})

      {:ok, exp} =
        TrackExperiment.create_experiment(%{
          slug: "qe-protect-#{System.unique_integer([:positive])}-experiment",
          title: "protect",
          kind: "paired_ab",
          hypothesis: "h",
          arms: [
            %{label: "A", role: "control", strategy_version_id: control.id},
            %{label: "B", role: "treatment", control: "A", strategy_version_id: version.id}
          ]
        })

      {:ok, exp} = TrackExperiment.start(exp, actor: "test")

      {:ok, []} = Sim.auto_retire_failing_quarantine_versions()
      assert Sim.get_strategy_version!(version.id).lifecycle_stage == "quarantine"

      {:ok, _} =
        TrackExperiment.conclude(exp, %{outcome: "dropped", conclusion: "done"}, actor: "test")

      {:ok, retired} = Sim.auto_retire_failing_quarantine_versions()
      assert Enum.any?(retired, &(&1.id == version.id))
    end

    # The user's rule (2026-10-22): calendar age and quarantine_trading_days
    # aren't enough on their own; the version must have traded on 15 days.
    test "does not retire a failing version that has traded on fewer than 15 distinct days" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")

      {:ok, version} =
        version
        |> Ecto.Changeset.change(quarantine_trading_days: 20)
        |> TradingOptionsSim.Repo.update()

      # 13 past days + today = 14 distinct days.
      traded_on_days_fixture(version, Sim.min_trading_days_to_retire() - 2)
      closed_run_fixture(version, Decimal.new("-100.00"))

      {:ok, []} = Sim.auto_retire_failing_quarantine_versions()
      assert Sim.get_strategy_version!(version.id).lifecycle_stage == "quarantine"

      traded_on_days_fixture(version, Sim.min_trading_days_to_retire() - 1)
      {:ok, [retired]} = Sim.auto_retire_failing_quarantine_versions()
      assert retired.id == version.id
    end

    # Controls are the baselines and are expected to lose a little; the
    # failing non-control beside it proves the gate still fires.
    test "never retires an always-long control, but still retires a failing strategy" do
      pool = target_pool_fixture()

      {:ok, control_strategy} =
        Sim.create_strategy(%{name: "TLT Control: Always-Long Put Hold60"})

      [control, failing] =
        for strategy <- [control_strategy, strategy_fixture()] do
          version = version_fixture(strategy, %{target_pool_id: pool.id})
          {:ok, version} = Sim.promote_strategy_version(version, "quarantine")

          {:ok, version} =
            version
            |> Ecto.Changeset.change(quarantine_trading_days: 20)
            |> TradingOptionsSim.Repo.update()

          traded_on_days_fixture(version)

          closed_run_fixture(version, Decimal.new("-100.00"))
          closed_run_fixture(version, Decimal.new("10.00"))
          version
        end

      {:ok, [retired]} = Sim.auto_retire_failing_quarantine_versions()

      assert retired.id == failing.id
      assert Sim.get_strategy_version!(control.id).lifecycle_stage == "quarantine"
    end
  end

  describe "QuarantineEligibilityWorker" do
    test "perform/1 runs the full check without error" do
      assert :ok = perform_job(QuarantineEligibilityWorker, %{})
    end
  end
end
