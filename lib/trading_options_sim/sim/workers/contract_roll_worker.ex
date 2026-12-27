defmodule TradingOptionsSim.Sim.Workers.ContractRollWorker do
  @moduledoc """
  Cron-scheduled, weekdays at 13:00 UTC (see `config.exs`): before the
  US open in both EDT (13:30 UTC) and EST (14:30 UTC). Moves flat
  monitors whose contract has reached its expiry window, or whose
  `atm_offset` strike has drifted from today's target (see
  `SimActivator.flat_and_drifted?/2`), onto a fresh contract, does the
  same for flat combos whose legs have moved (`Combo.moved?/4`), and
  deactivates versions whose pinned expiry is spent. See
  `TradingOptionsSim.SimActivator.roll_expiring_contracts/0`.

  Before the open, so a rolled monitor trades its new contract from the
  first minute. EodCloser closes positions in the expiry window at the
  close, so the next morning's run finds them flat and rolls them.

  A monitor whose new contract can't be resolved for a reason that may
  clear keeps its old one (see `SimActivator.roll_expiring/2`). Before
  the open that is usually a missing pre-market spot, so the cron run
  enqueues one retry, after the open (`@retry_at`), for just the kept
  symbols. The retry doesn't enqueue another: anything still kept waits
  for the next morning's roll.
  """

  use Oban.Worker, queue: :daily_rollups, max_attempts: 3

  require Logger

  alias TradingOptionsSim.{Repo, SimActivator}
  alias TradingOptionsSim.Sim.StrategyVersion

  # 14:45 UTC: after the open in both EDT (13:30) and EST (14:30).
  @retry_at ~T[14:45:00]
  # A run that finishes after @retry_at (a late manual run) retries this
  # many seconds later instead.
  @late_retry_delay 15 * 60

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"retry" => kept}}) when is_map(kept) do
    results =
      for {id, symbols} <- kept,
          %StrategyVersion{} = version <- [retryable_version(id)],
          do: {id, retry_version(version, symbols)}

    log(results, "retry")
    :ok
  end

  def perform(%Oban.Job{}) do
    results = SimActivator.roll_expiring_contracts()
    log(results, "roll")

    case kept_for_retry(results) do
      kept when map_size(kept) == 0 -> :ok
      kept -> enqueue_retry(kept, DateTime.utc_now())
    end

    :ok
  end

  @doc false
  # %{version_id => [symbol]} for every monitor a roll kept for a reason
  # a later lookup might not repeat. :same_contract would come back the
  # same, so it doesn't earn a retry.
  def kept_for_retry(results) do
    for {id, {:rolled, _rolled, kept}} <- results,
        symbols <- [for({symbol, reason} <- kept, reason != :same_contract, do: symbol)],
        symbols != [],
        into: %{},
        do: {id, symbols}
  end

  @doc false
  def retry_time(%DateTime{} = now) do
    at = DateTime.new!(DateTime.to_date(now), @retry_at, "Etc/UTC")

    if DateTime.compare(at, now) == :gt,
      do: at,
      else: DateTime.add(now, @late_retry_delay, :second)
  end

  # The same filter as Sim.list_active_strategy_versions/0: the version may
  # have been retired or deactivated since the morning roll.
  defp retryable_version(id) do
    case Repo.get(StrategyVersion, id) do
      %StrategyVersion{activated_at: %DateTime{}, deactivated_at: nil, lifecycle_stage: stage} =
          version
      when stage != "retired" ->
        version

      _ ->
        nil
    end
  end

  # One version's failure mustn't fail the job: Oban would retry it and
  # re-roll the versions that already succeeded.
  defp retry_version(version, symbols) do
    SimActivator.roll_expiring(version, only: symbols)
  rescue
    e ->
      Logger.error("ContractRollWorker: retry of #{version.id} failed: #{Exception.message(e)}")
      {:error, :exception}
  end

  defp enqueue_retry(kept, now) do
    at = retry_time(now)

    {:ok, _job} =
      %{"retry" => kept}
      |> new(
        scheduled_at: at,
        unique: [period: 24 * 3600, keys: [:retry], states: [:available, :scheduled, :executing]]
      )
      |> Oban.insert()

    Logger.info("ContractRollWorker: retrying kept monitors #{inspect(kept)} at #{at}")
  end

  defp log(results, label) do
    rolled = for {_id, {:rolled, symbols, _kept}} <- results, do: length(symbols)
    kept = for {id, {:rolled, _rolled, [_ | _] = kept}} <- results, do: {id, kept}
    failed = for {id, {:error, _}} <- results, do: id
    deactivated = for {id, {:deactivated, _}} <- results, do: id
    waiting = for {id, :waiting} <- results, do: id

    Logger.info(
      "ContractRollWorker (#{label}): rolled #{Enum.sum(rolled)} monitors on #{length(rolled)} versions, " <>
        "kept #{length(kept)} versions on their old contract #{inspect(kept)}, " <>
        "deactivated #{length(deactivated)} #{inspect(deactivated)}, waiting #{length(waiting)}, " <>
        "failed #{inspect(failed)}"
    )
  end
end
