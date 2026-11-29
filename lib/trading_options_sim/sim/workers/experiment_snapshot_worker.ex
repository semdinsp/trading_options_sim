defmodule TradingOptionsSim.Sim.Workers.ExperimentSnapshotWorker do
  @moduledoc """
  Cron-scheduled, once daily (21:15 UTC, after `PerformanceSnapshotWorker`
  — see `config.exs`). Stores a `TrackExperiment.snapshot/2` readout for
  every running or ready experiment.

  A cron job passes no `until:`, so the library's default applies: the
  last closed New York session (today once 16:15 New York has passed,
  which 21:15 UTC always is in both EDT and EST). A manual job may pass
  `"until" => "YYYY-MM-DD"`.

  One bad experiment never stops the rest: each snapshot runs on its
  own, and a failure is logged and counted. `{:error,
  :snapshot_in_progress}` is counted as skipped, not failed: a concurrent
  snapshot of that experiment was stored this round. The job then
  completes with the counts; it is deliberately not retried
  (`max_attempts: 1`), since a retry would store a second snapshot for
  every experiment this run already wrote. The next day's run picks up
  where this one failed.

  `actor:` labels only the health event the library records, not the
  snapshot row.
  """

  use Oban.Worker, queue: :daily_rollups, max_attempts: 1

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    opts = until_opts(args)

    experiments =
      TrackExperiment.list_experiments(
        status: TrackExperiment.Schemas.Experiment.active_statuses()
      )

    %{stored: stored, skipped: skipped, failed: failed} =
      experiments |> Enum.map(&{&1.slug, snapshot(&1, opts)}) |> tally()

    Logger.info(
      "ExperimentSnapshotWorker: #{stored} snapshots through " <>
        "#{Keyword.get(opts, :until, "the last closed session")}, " <>
        "#{length(skipped)} skipped (a concurrent snapshot was stored)" <>
        "#{if skipped != [], do: ": " <> Enum.join(skipped, ", "), else: ""}, " <>
        "#{length(failed)} failed#{if failed != [], do: ": " <> inspect(failed), else: ""}"
    )

    :ok
  end

  defp snapshot(exp, opts) do
    case TrackExperiment.snapshot(exp, [actor: "ExperimentSnapshotWorker"] ++ opts) do
      {:ok, _snapshot} = ok ->
        ok

      {:error, :snapshot_in_progress} = skipped ->
        skipped

      {:error, reason} = err ->
        Logger.warning("ExperimentSnapshotWorker: #{exp.slug} failed: #{inspect(reason)}")
        err
    end
  rescue
    e ->
      Logger.error("ExperimentSnapshotWorker: #{exp.slug} raised: #{Exception.message(e)}")
      {:error, {:raised, Exception.message(e)}}
  end

  @doc false
  # Counts per-experiment results: `{slug, {:ok, _} | {:error, reason}}`.
  # `:snapshot_in_progress` means another caller stored this experiment's
  # snapshot this round, so it is skipped, not failed.
  def tally(results) do
    %{
      stored: Enum.count(results, &match?({_, {:ok, _}}, &1)),
      skipped: for({slug, {:error, :snapshot_in_progress}} <- results, do: slug),
      failed:
        for(
          {slug, {:error, reason}} <- results,
          reason != :snapshot_in_progress,
          do: {slug, reason}
        )
    }
  end

  defp until_opts(%{"until" => iso}) when is_binary(iso) do
    case Date.from_iso8601(iso) do
      {:ok, d} ->
        [until: d]

      _ ->
        raise ArgumentError,
              "ExperimentSnapshotWorker: until must be YYYY-MM-DD, got #{inspect(iso)}"
    end
  end

  defp until_opts(_), do: []
end
