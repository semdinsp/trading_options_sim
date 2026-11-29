defmodule TradingOptionsSim.Sim.Workers.ExperimentSnapshotWorker do
  @moduledoc """
  Cron-scheduled, once daily (21:15 UTC, after `PerformanceSnapshotWorker`
  — see `config.exs`). Stores a `TrackExperiment.snapshot/2` readout for
  every running or ready experiment.

  A cron job passes no `until:`, so the library's default applies: the
  last closed New York session (today once 16:15 New York has passed,
  which 21:15 UTC always is in both EDT and EST). A manual job may pass
  `"until" => "YYYY-MM-DD"`.

  The loop is `TrackExperiment.snapshot_all/1`: one bad experiment
  never stops the rest (each failure, raise or exit is logged and
  counted), and `:snapshot_in_progress` is counted as skipped, not
  failed, since a concurrent snapshot of that experiment was stored this
  round. This worker adds the Oban schedule and a summary log line. The job then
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

    %{ok: ok, skipped: skipped, failed: failed} =
      TrackExperiment.snapshot_all([actor: "ExperimentSnapshotWorker"] ++ opts)

    Logger.info(
      "ExperimentSnapshotWorker: #{length(ok)} snapshots through " <>
        "#{Keyword.get(opts, :until, "the last closed session")}, " <>
        "#{length(skipped)} skipped (a concurrent snapshot was stored)" <>
        "#{if skipped != [], do: ": " <> Enum.map_join(skipped, ", ", &elem(&1, 0)), else: ""}, " <>
        "#{length(failed)} failed#{if failed != [], do: ": " <> inspect(failed), else: ""}"
    )

    refresh_live_improvements()
    :ok
  end

  # Warm the Live improvements cache so the navbar marker reflects
  # tonight's sessions without anyone opening Active first.
  defp refresh_live_improvements do
    TradingOptionsSim.LiveImprovements.refresh()
  rescue
    e ->
      Logger.warning(
        "ExperimentSnapshotWorker: live improvements refresh raised: #{Exception.message(e)}"
      )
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
