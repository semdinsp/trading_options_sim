defmodule TradingOptionsSim.Sim.Workers.ExperimentSnapshotWorkerTest do
  use TradingOptionsSim.DataCase, async: false

  alias TradingOptionsSim.Repo
  alias TradingOptionsSim.Sim
  alias TradingOptionsSim.Sim.SimRun
  alias TradingOptionsSim.Sim.Workers.ExperimentSnapshotWorker

  defp version(name) do
    {:ok, s} = Sim.create_strategy(%{name: name})

    {:ok, v} =
      Sim.create_strategy_version(s, %{
        version: 1,
        position_sizing: %{"method" => "fixed_qty", "qty" => 1}
      })

    v
  end

  defp run(v, day, pnl) do
    at = DateTime.new!(day, ~T[15:00:00.000000], "Etc/UTC")

    Repo.insert!(%SimRun{
      strategy_version_id: v.id,
      symbol: "SPY",
      expiry: "20270115",
      strike: Decimal.new("700"),
      right: "P",
      status: "closed",
      entry_at: at,
      exit_at: DateTime.add(at, 600, :second),
      risk_at_entry: Decimal.new("100"),
      realized_pnl_net: Decimal.new(pnl)
    })
  end

  defp running(slug, a, b) do
    {:ok, exp} =
      TrackExperiment.create_experiment(%{
        slug: slug,
        title: slug,
        kind: "paired_ab",
        hypothesis: "h",
        compare_from: ~D[2026-12-01],
        arms: [
          %{label: "A", role: "control", strategy_version_id: a.id},
          %{label: "B", role: "treatment", control: "A", strategy_version_id: b.id}
        ]
      })

    {:ok, exp} = TrackExperiment.start(exp, actor: "test")
    exp
  end

  test "snapshots every running experiment through the given date, including that day" do
    a = version("ESW A")
    b = version("ESW B")
    run(a, ~D[2026-12-01], "1")
    run(b, ~D[2026-12-01], "2")
    run(a, ~D[2026-12-02], "1")
    run(b, ~D[2026-12-02], "3")
    exp = running("esw-running", a, b)

    draft_a = version("ESW draft A")

    {:ok, draft} =
      TrackExperiment.create_experiment(%{
        slug: "esw-draft",
        title: "d",
        kind: "paired_ab",
        arms: [%{label: "A", role: "control", strategy_version_id: draft_a.id}]
      })

    assert :ok = ExperimentSnapshotWorker.perform(%Oban.Job{args: %{"until" => "2026-12-02"}})

    snap = TrackExperiment.latest_snapshot(exp)
    assert snap.sessions == 2
    assert TrackExperiment.latest_snapshot(draft) == nil
  end

  test "one failing experiment does not stop the others" do
    ok = running("esw-ok", version("ESW ok A"), version("ESW ok B"))
    bad = running("esw-bad", version("ESW bad A"), version("ESW bad B"))

    # Corrupt the stored spec so its readout raises in the adapter.
    Repo.query!(
      "update experiments set analysis_spec = analysis_spec || '{\"metric\": \"pnl\"}' where id = $1",
      [
        Ecto.UUID.dump!(bad.id)
      ]
    )

    assert :ok = ExperimentSnapshotWorker.perform(%Oban.Job{args: %{"until" => "2026-12-02"}})
    assert TrackExperiment.latest_snapshot(ok)
    assert TrackExperiment.latest_snapshot(bad) == nil
  end

  test "a cron job (no args) uses the library's last-closed-session default" do
    exp = running("esw-default", version("ESW d A"), version("ESW d B"))
    assert :ok = ExperimentSnapshotWorker.perform(%Oban.Job{args: %{}})

    snap = TrackExperiment.latest_snapshot(exp)

    # Today in New York once 16:15 there has passed (always so at the
    # 21:15 UTC cron), otherwise yesterday.
    local = DateTime.utc_now() |> DateTime.shift_zone!("America/New_York")
    today = DateTime.to_date(local)

    expected =
      if Time.compare(DateTime.to_time(local), ~T[16:15:00]) == :lt,
        do: Date.add(today, -1),
        else: today

    assert snap.report["window"]["until"] == Date.to_iso8601(expected)
  end

  test "a concurrent snapshot (:snapshot_in_progress) counts as skipped, not failed" do
    assert ExperimentSnapshotWorker.tally([
             {"ok", {:ok, %{}}},
             {"busy", {:error, :snapshot_in_progress}},
             {"bad", {:error, {:bad_status, "draft"}}}
           ]) == %{stored: 1, skipped: ["busy"], failed: [{"bad", {:bad_status, "draft"}}]}
  end

  test "a malformed until arg is rejected" do
    assert_raise ArgumentError, ~r/until must be YYYY-MM-DD/, fn ->
      ExperimentSnapshotWorker.perform(%Oban.Job{args: %{"until" => "12/02/2026"}})
    end
  end

  test "is scheduled after the close and reported by cron_worker_health/0" do
    assert ExperimentSnapshotWorker in Enum.map(Sim.cron_worker_health(), & &1.worker)

    crontab =
      :trading_options_sim
      |> Application.fetch_env!(Oban)
      |> Keyword.fetch!(:plugins)
      |> Enum.find_value(fn
        {Oban.Plugins.Cron, opts} -> Keyword.fetch!(opts, :crontab)
        _ -> nil
      end)

    assert {"15 21 * * *", ExperimentSnapshotWorker} in crontab
  end
end
