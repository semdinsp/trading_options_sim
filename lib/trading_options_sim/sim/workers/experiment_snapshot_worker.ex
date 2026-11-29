defmodule TradingOptionsSim.Sim.Workers.ExperimentSnapshotWorker do
  @moduledoc """
  Cron-scheduled, once daily (21:15 UTC, after `PerformanceSnapshotWorker`
  — see `config.exs`). Stores a `TrackExperiment.snapshot/2` readout for
  every running or ready experiment, with `until:` today's New York
  session date so the session that just closed is included (the
  library's default stops at yesterday).

  One bad experiment never stops the rest: each snapshot runs on its
  own, and a failure is logged and counted. The job then completes with
  the counts; it is deliberately not retried (`max_attempts: 1`), since a
  retry would store a second snapshot for every experiment this run
  already wrote. The next day's run picks up where this one failed.
  """

  use Oban.Worker, queue: :daily_rollups, max_attempts: 1

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    until = until(args)

    experiments =
      TrackExperiment.list_experiments(
        status: TrackExperiment.Schemas.Experiment.active_statuses()
      )

    results = Enum.map(experiments, &{&1.slug, snapshot(&1, until)})
    failed = for {slug, {:error, reason}} <- results, do: {slug, reason}

    Logger.info(
      "ExperimentSnapshotWorker: #{length(results) - length(failed)} snapshots through #{until}, " <>
        "#{length(failed)} failed#{if failed != [], do: ": " <> inspect(failed), else: ""}"
    )

    :ok
  end

  defp snapshot(exp, until) do
    case TrackExperiment.snapshot(exp, until: until, actor: "ExperimentSnapshotWorker") do
      {:ok, _snapshot} ->
        :ok

      {:error, reason} = err ->
        Logger.warning("ExperimentSnapshotWorker: #{exp.slug} failed: #{inspect(reason)}")
        err
    end
  rescue
    e ->
      Logger.error("ExperimentSnapshotWorker: #{exp.slug} raised: #{Exception.message(e)}")
      {:error, {:raised, Exception.message(e)}}
  end

  # Cron jobs carry no args: today's New York session, which has closed
  # by 21:15 UTC in both EDT and EST. A manual job may pass "until".
  defp until(%{"until" => iso}) when is_binary(iso) do
    case Date.from_iso8601(iso) do
      {:ok, d} ->
        d

      _ ->
        raise ArgumentError,
              "ExperimentSnapshotWorker: until must be YYYY-MM-DD, got #{inspect(iso)}"
    end
  end

  defp until(_), do: TradingOptionsSim.MCP.Experiments.today_ny()
end
