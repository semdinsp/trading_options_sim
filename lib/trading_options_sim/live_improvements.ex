defmodule TradingOptionsSim.LiveImprovements do
  @moduledoc """
  Which forks of a live version would improve it.

  A *live version* is one trading_live is running now
  (`live_strategy_active`). Its *improvement candidates* are its active
  descendants (via `parent_version_id`, any depth) that trade the same
  thing: same target pool, same direction and same option right. A fork
  onto another symbol or the opposite right is a new strategy, not an
  improvement, so it is left out.

  Each candidate is compared with the live version by
  `TrackExperiment.preview_attrs/2`, one pair at a time, so nothing is
  stored and no stats code lives here:

    * metric `r` (net), sessions by entry date in New York, summed;
    * from the fork's creation date, with sessions where only one of the
      two traded counting as 0 (`empty_session: :zero`): a gate or
      cooldown fork earns its effect by skipping sessions;
    * one-sided p90 bound, at least 10 sessions before any verdict.

  Decisions are the library's: `:adopt` (bound > 0), `:extend` (keep
  testing), `:drop` (mean <= 0), `:insufficient` (too few sessions).

  `summary/0` computes (or returns a result under 15 minutes old) and
  caches it; `cached/0` and `adopt_count/0` only read the cache, so the
  navbar can show the adopt count on every page without querying.
  Moving a fork into trading_live stays a manual step there.
  """

  import Ecto.Query

  require Logger

  alias TradingOptionsSim.Repo
  alias TradingOptionsSim.Sim.StrategyVersion

  @cache_key {__MODULE__, :summary}
  @ttl_seconds 15 * 60
  @session_tz "America/New_York"

  @spec_attrs %{
    metric: "r",
    cost_basis: "net",
    session_timezone: @session_tz,
    session_date_from: :entry,
    session_aggregate: :sum,
    session_alignment: :pair,
    empty_session: :zero,
    level: :p90,
    distribution: :z,
    min_sessions: 10,
    decision_looks: []
  }

  @decision_order %{adopt: 0, extend: 1, drop: 2, insufficient: 3}

  @doc """
  `%{computed_at: DateTime, live: [entry]}`, cached for 15 minutes. Each
  entry is `%{version: %{id, name, stage}, forks: [fork], counts: %{decision => n}}`,
  forks sorted adopt first, then by lower bound. A fork is
  `%{id, name, change, stage, sessions, mean, lcb, decision}`.
  """
  def summary do
    case cached_entry() do
      {at, data} when is_struct(at, DateTime) ->
        if DateTime.diff(DateTime.utc_now(), at) < @ttl_seconds, do: data, else: refresh()

      _ ->
        refresh()
    end
  end

  @doc "Recomputes and caches the summary."
  def refresh do
    data = compute()
    :persistent_term.put(@cache_key, {data.computed_at, data})
    data
  end

  @doc "The last cached summary, or nil; never computes."
  def cached do
    case cached_entry() do
      {_at, data} -> data
      _ -> nil
    end
  end

  @doc "Forks marked `:adopt` in the cached summary (0 when nothing is cached)."
  def adopt_count do
    case cached() do
      %{live: live} -> live |> Enum.map(&Map.get(&1.counts, :adopt, 0)) |> Enum.sum()
      _ -> 0
    end
  end

  @doc "The summary entry for one live version, or nil if it isn't live."
  def for_version(version_id) do
    Enum.find(summary().live, &(&1.version.id == version_id))
  end

  defp cached_entry, do: :persistent_term.get(@cache_key, nil)

  # -- compute ---------------------------------------------------------------

  @doc false
  def compute do
    versions = load_versions()
    by_parent = Enum.group_by(versions, & &1.parent_version_id)

    live =
      versions
      |> Enum.filter(& &1.live_active)
      |> Enum.sort_by(& &1.name)
      |> Enum.map(fn live ->
        forks =
          by_parent
          |> descendants(live.id)
          |> Enum.filter(&(&1.active and same_trade?(&1, live)))
          |> Enum.map(&compare(live, &1))
          |> Enum.sort_by(&{@decision_order[&1.decision], -(&1.lcb || -1.0e9)})

        %{
          version: Map.take(live, [:id, :name, :stage]),
          forks: forks,
          counts: Enum.frequencies_by(forks, & &1.decision)
        }
      end)

    %{computed_at: DateTime.utc_now(), live: live}
  end

  defp load_versions do
    from(v in StrategyVersion,
      join: s in assoc(v, :strategy),
      where: is_nil(v.deleted_at),
      select: %{
        id: v.id,
        parent_version_id: v.parent_version_id,
        name: s.name,
        stage: v.lifecycle_stage,
        pool: v.target_pool_id,
        direction: v.direction,
        right: fragment("?->>'right'", v.option_leg_config),
        active: not is_nil(v.activated_at) and is_nil(v.deactivated_at),
        live_active: v.live_strategy_active,
        inserted_at: v.inserted_at
      }
    )
    |> Repo.all()
  end

  defp descendants(by_parent, id) do
    Enum.flat_map(Map.get(by_parent, id, []), &[&1 | descendants(by_parent, &1.id)])
  end

  defp same_trade?(fork, live),
    do: fork.pool == live.pool and fork.direction == live.direction and fork.right == live.right

  defp compare(live, fork) do
    base = %{
      id: fork.id,
      name: fork.name,
      change: change(live.name, fork.name),
      stage: fork.stage,
      sessions: 0,
      mean: nil,
      lcb: nil,
      decision: :insufficient
    }

    case preview(live, fork) do
      {:ok, %{pairs: [pair | _]}} ->
        %{
          base
          | sessions: pair.common_sessions,
            mean: pair.paired && pair.paired.mean,
            lcb: pair.paired && pair.paired.lcb,
            decision: pair.decision
        }

      other ->
        Logger.warning("LiveImprovements: #{fork.id} not compared: #{inspect(other, limit: 5)}")
        base
    end
  end

  defp preview(live, fork) do
    TrackExperiment.preview_attrs(%{
      slug: "live-improvement-preview",
      title: "Live improvement preview",
      kind: "paired_ab",
      compare_from: ny_date(fork.inserted_at),
      analysis_spec: @spec_attrs,
      arms: [
        %{label: "LIVE", role: "control", strategy_version_id: live.id},
        %{label: "FORK", role: "treatment", control: "LIVE", strategy_version_id: fork.id}
      ]
    })
  rescue
    e -> {:raised, Exception.message(e)}
  end

  # The fork's name minus the live version's name, when it extends it
  # ("<live> [Exit: 10m Channel]" -> "[Exit: 10m Channel]").
  @doc false
  def change(live_name, fork_name) do
    if String.starts_with?(fork_name, live_name) and fork_name != live_name,
      do: fork_name |> String.replace_prefix(live_name, "") |> String.trim(),
      else: fork_name
  end

  defp ny_date(%NaiveDateTime{} = at),
    do: at |> DateTime.from_naive!("Etc/UTC") |> ny_date()

  defp ny_date(%DateTime{} = at),
    do: at |> DateTime.shift_zone!(@session_tz) |> DateTime.to_date()
end
