defmodule TradingOptionsSim.Sim do
  @moduledoc """
  The Sim context — strategies, versions, lifecycle transitions, target
  pools, and tags. See `OPTIONS_SIM_ARCHITECTURE_PLAN.md` §2/§3/§3a.
  """

  import Ecto.Query

  require Logger

  alias TradingOptionsSim.{RegimeEdge, Repo}

  alias TradingOptionsSim.Sim.{
    ApiToken,
    ExchangeSession,
    PerformanceSnapshot,
    SimFill,
    SimRun,
    SimRunLeg,
    SimRunStopLadder,
    Strategy,
    StrategyVersion,
    Tag,
    TargetPool,
    TargetPoolMember
  }

  # --- Stop ladder -------------------------------------------------------------

  @doc """
  Writes closed `StopLadder` rungs (the row maps `StopLadder.step/3` and
  `close_all/4` return) as `sim_run_stop_ladder` rows.
  """
  @spec insert_stop_ladder_rows([map()]) :: {non_neg_integer(), nil}
  def insert_stop_ladder_rows([]), do: {0, nil}

  def insert_stop_ladder_rows(rows) do
    now = DateTime.utc_now()

    rows =
      Enum.map(rows, &(&1 |> Map.put(:id, UUIDv7.generate()) |> Map.put(:inserted_at, now)))

    Repo.insert_all(SimRunStopLadder, rows)
  end

  @shadow_exit_reasons ~w(stop_loss take_profit)

  @doc """
  Writes the no-stop, no-target rung's result into a run that closed on
  its stop or target, as `shadow_exit_price` / `shadow_exit_reason` /
  `shadow_r` in its context: what the trade would have done with
  neither. A run that closed any other way is left alone (its shadow is
  its own exit).
  """
  @spec record_shadow_exit(String.t(), map()) :: :ok
  def record_shadow_exit(sim_run_id, row) do
    shadow = %{
      "shadow_exit_price" => row.exit_price && Decimal.to_string(row.exit_price),
      "shadow_exit_reason" => row.exit_reason,
      "shadow_r" => row.r_net
    }

    from(r in SimRun,
      where:
        r.id == ^sim_run_id and r.status == "closed" and r.exit_reason in @shadow_exit_reasons,
      update: [
        set: [context: fragment("coalesce(?, '{}'::jsonb) || ?::jsonb", r.context, ^shadow)]
      ]
    )
    |> Repo.update_all([])

    :ok
  end

  # --- Strategies -----------------------------------------------------------

  def create_strategy(attrs) do
    %Strategy{}
    |> Strategy.changeset(attrs)
    |> Repo.insert()
  end

  def get_strategy!(id), do: Repo.get!(Strategy, id)

  def list_strategies do
    Repo.all(Strategy)
  end

  def set_strategy_notes(%Strategy{} = strategy, notes) do
    strategy
    |> Strategy.notes_changeset(%{notes: notes})
    |> Repo.update()
  end

  # --- Strategy versions ------------------------------------------------------

  # R per $1M capital-hour. The raw ratio is ~1e-4 for a typical options
  # run, which reads as noise in a table; trading_system applies the same
  # 1_000_000 scale to its own equivalent, so the two apps' numbers are
  # eyeball-comparable. The scale travels on the wire as
  # `final_score_scale` and the genuine remaining difference (this app's
  # premium-at-risk vs trading_system's entry notional) travels as
  # `capital_basis` — same name, same scale, explicitly different basis,
  # never a silent factor of 10^6. See 0_SPEC.md.
  @final_score_scale 1_000_000

  @doc false
  def final_score_scale, do: @final_score_scale

  # Bumped whenever a field is added, removed or changes meaning, so a
  # consumer can tell a stale pull from a real change (0_SPEC.md rule 4).
  @metrics_schema_version 1

  @doc false
  def metrics_schema_version, do: @metrics_schema_version

  @doc """
  Sets `tags: []` on the freshly-inserted struct rather than preloading —
  a brand-new version can't have any tags yet, and this avoids a wasted
  round-trip while still satisfying `Serializer.strategy_version/1`'s
  requirement that `:tags` be loaded (was `Ecto.Association.NotLoaded`
  otherwise, since `Repo.insert/1`'s result never preloads associations).
  """
  def create_strategy_version(%Strategy{} = strategy, attrs) do
    %StrategyVersion{}
    |> StrategyVersion.changeset(put_key(attrs, :strategy_id, strategy.id))
    |> Repo.insert()
    |> case do
      {:ok, version} -> {:ok, %{version | tags: []}}
      error -> error
    end
  end

  @doc """
  Forks `source` into a NEW `Strategy` named `name` at version 1, in one
  transaction (each fork gets its own Strategy, like the existing
  "... [Var: ...]" forks). Copies everything except identity, lifecycle
  and activation: direction, option_leg_config, position_sizing, params
  (risk_controls, exit_strategy, holds ...), usage_conditions,
  target_pool_id, overnight_hold, trading_hours_policy and the operator's
  entry_delay_minutes override. `rules` is
  the already-resolved rule tree to use (see `VersionFork`). Lineage:
  `parent_version_id` is the source, `generation` is one more than its.
  The new version starts in `discovery` and inactive; `source` is not
  modified. `notes` is stored on both the strategy and the version;
  `tags` are added by name.
  """
  @spec fork_strategy_version(StrategyVersion.t(), map()) ::
          {:ok, StrategyVersion.t()} | {:error, Ecto.Changeset.t()}
  def fork_strategy_version(%StrategyVersion{} = source, %{name: name, rules: rules} = attrs) do
    notes = Map.get(attrs, :notes)

    Repo.transaction(fn ->
      with {:ok, strategy} <- create_strategy(%{name: name, notes: notes}),
           {:ok, version} <-
             create_strategy_version(strategy, %{
               version: 1,
               parent_version_id: source.id,
               generation: (source.generation || 1) + 1,
               direction: source.direction,
               rules: rules,
               option_leg_config: source.option_leg_config,
               position_sizing: source.position_sizing,
               params: source.params,
               usage_conditions: source.usage_conditions,
               target_pool_id: source.target_pool_id
             }),
           {:ok, version} <-
             update_trading_hours_settings(version, %{
               overnight_hold: source.overnight_hold,
               trading_hours_policy: source.trading_hours_policy,
               entry_delay_minutes: source.entry_delay_minutes
             }),
           {:ok, version} <- set_strategy_version_notes(version, notes),
           {:ok, version} <- add_tags_by_name(version, Map.get(attrs, :tags, [])) do
        Repo.preload(version, [:strategy, :tags], force: true)
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp add_tags_by_name(version, names) do
    Enum.reduce_while(names, {:ok, version}, fn name, {:ok, v} ->
      case add_tag_to_strategy_version_by_name(v, name) do
        {:ok, v} -> {:cont, {:ok, v}}
        error -> {:halt, error}
      end
    end)
  end

  @doc """
  Preloads `:tags` — every real caller either needs it (any path that
  ends up serialized via `TradingOptionsSimWeb.Api.Serializer.strategy_version/1`,
  which requires it loaded) or is unaffected by the extra join (an
  internal re-fetch before a lifecycle/activation update). Was
  previously bare `Repo.get!/2`, with `StrategyVersionsLive` working
  around the gap itself with a manual `Repo.preload(:tags)` call after
  — folded in here instead of leaving every other caller (the API
  controller, every MCP tool) to hit the same `Ecto.Association.NotLoaded`
  crash on serialization.
  """
  def get_strategy_version!(id), do: Repo.get!(StrategyVersion, id) |> Repo.preload(:tags)

  @doc """
  `get_strategy_version!/1` preloaded with everything
  `StrategyVersionDetailLive` needs to render in one query: `:strategy`,
  `:tags`, and `target_pool: :target_pool_members` (the version's own
  target pool may be `nil` — a version can exist before one is set, see
  `SimActivator.activate/1`'s own `:no_target_pool` error clause — so
  this is a plain preload, not an inner join).
  """
  @spec get_strategy_version_detail!(String.t()) :: StrategyVersion.t()
  def get_strategy_version_detail!(id) do
    StrategyVersion
    |> Repo.get!(id)
    |> Repo.preload([:strategy, :tags, target_pool: :target_pool_members])
  end

  @doc """
  Preloads `:tags` — `GetStrategy` (MCP) surfaces each version's tags
  alongside its notes/activation status, matching the detail every other
  version listing (`list_strategy_versions/1`, `ListStrategyVersions` MCP
  tool) already includes.
  """
  def list_strategy_versions_for_strategy(%Strategy{id: strategy_id}) do
    StrategyVersion
    |> where([v], v.strategy_id == ^strategy_id)
    |> order_by([v], asc: v.version)
    |> preload(:tags)
    |> Repo.all()
  end

  @doc """
  Every `StrategyVersion` across every strategy, most-recently-updated
  first, optionally filtered to one `lifecycle_stage` — the Strategy
  Versions page's data source (`StrategyVersion.lifecycle_stages/0`
  covers "discovery"/"quarantine"/"test_portfolio"/"retired", so this
  one function/page also serves as the retired-strategies view, per
  `OPTIONS_SIM_ARCHITECTURE_PLAN.md` §9's UI gaps). Preloads `:strategy`
  and `:tags` since every real use of this list shows both.
  """
  @spec list_strategy_versions(String.t() | nil) :: [StrategyVersion.t()]
  def list_strategy_versions(lifecycle_stage \\ nil) do
    StrategyVersion
    |> maybe_filter_lifecycle_stage(lifecycle_stage)
    |> order_by([v], desc: v.updated_at)
    |> preload([:strategy, :tags])
    |> Repo.all()
  end

  @doc """
  Paginated `StrategyVersion` listing for `/api/v1/versions` and the
  `list_strategy_versions` MCP tool — same filtering/ordering/preloads
  as `list_strategy_versions/1`, bounded by `limit`/`offset` (clamped
  to `@max_page_size`, same as `list_sim_runs_page/2`). Returns
  `{versions, total_count}`.
  """
  @spec list_strategy_versions_page(String.t() | nil, keyword()) ::
          {[StrategyVersion.t()], non_neg_integer()}
  def list_strategy_versions_page(lifecycle_stage \\ nil, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 20) |> clamp_page_size()
    offset = max(Keyword.get(opts, :offset, 0), 0)

    base_query = StrategyVersion |> maybe_filter_lifecycle_stage(lifecycle_stage)

    total_count = base_query |> select([v], count(v.id)) |> Repo.one()

    versions =
      base_query
      |> order_by([v], desc: v.updated_at)
      |> limit(^limit)
      |> offset(^offset)
      |> preload([:strategy, :tags])
      |> Repo.all()

    {versions, total_count}
  end

  defp maybe_filter_lifecycle_stage(query, nil), do: query

  defp maybe_filter_lifecycle_stage(query, stage),
    do: where(query, [v], v.lifecycle_stage == ^stage)

  @doc """
  Total `StrategyVersion` count per `lifecycle_stage`, across every
  strategy — a stable, whole-system orientation number (never scoped to
  `list_strategy_versions/1`'s own `stage_filter`), same purpose as
  `trading_system`'s `Trading.strategy_version_stage_counts/0` (which
  `TradingSystemWeb.TradingComponents.stage_counts_strip/1` renders).
  Returns a plain `%{"discovery" => n, "quarantine" => n, ...}` map —
  a stage with zero rows is simply absent from the map, not `0`; the
  caller (`stage_counts_strip/1`) defaults each key it reads.
  """
  @spec strategy_version_stage_counts() :: %{String.t() => non_neg_integer()}
  def strategy_version_stage_counts do
    StrategyVersion
    |> where([v], is_nil(v.deleted_at))
    |> group_by([v], v.lifecycle_stage)
    |> select([v], {v.lifecycle_stage, count(v.id)})
    |> Repo.all()
    |> Map.new()
  end

  def set_strategy_version_rating(%StrategyVersion{} = version, rating) do
    version
    |> StrategyVersion.rating_changeset(%{rating: rating})
    |> Repo.update()
  end

  def set_strategy_version_notes(%StrategyVersion{} = version, notes) do
    version
    |> StrategyVersion.notes_changeset(%{notes: notes})
    |> Repo.update()
  end

  @doc """
  Sets `trading_hours_policy` and/or `overnight_hold` — `attrs` may
  include either or both keys. See `StrategyVersion.operational_changeset/2`'s
  own doc for why this is a separate, deliberate-exception changeset.
  """
  @spec update_trading_hours_settings(StrategyVersion.t(), map()) ::
          {:ok, StrategyVersion.t()} | {:error, Ecto.Changeset.t()}
  def update_trading_hours_settings(%StrategyVersion{} = version, attrs) do
    version
    |> StrategyVersion.operational_changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Sets (or with `nil`/`""`, clears) the operator's entry delay override
  for `version`, then broadcasts the resulting EFFECTIVE delay to its
  running monitors (`TradingOptionsSim.EntryDelay.broadcast/1`), so the
  change applies without a restart. A negative or non-integer value is
  rejected by `StrategyVersion.operational_changeset/2` and nothing is
  broadcast.
  """
  @spec set_entry_delay_override(StrategyVersion.t(), integer() | String.t() | nil) ::
          {:ok, StrategyVersion.t()} | {:error, Ecto.Changeset.t()}
  def set_entry_delay_override(%StrategyVersion{} = version, minutes) do
    # A form posts a string: trim it, blank clears, and the changeset
    # casts "5" to 5 and rejects anything else.
    minutes = if is_binary(minutes), do: String.trim(minutes), else: minutes
    minutes = if minutes == "", do: nil, else: minutes

    with {:ok, version} <-
           update_trading_hours_settings(version, %{entry_delay_minutes: minutes}) do
      TradingOptionsSim.EntryDelay.broadcast(version)
      {:ok, version}
    end
  end

  @doc """
  Marks `version` as durably active — clears `deactivated_at`, and sets
  `activated_at` to now only on an inactive -> active transition (never
  activated, or deactivated since). Called by `SimActivator.activate/1`
  on every call, including `SimReactivator`'s pass on every app boot;
  an already-active version keeps its original `activated_at`.

  That preservation is load-bearing: `snapshot_version/2` windows a
  version's track record from `activated_at`. Stamping it on every call
  reset every active version's window to the boot instant on each
  restart, so the next `PerformanceSnapshotWorker` run found no closed
  runs and silently skipped them all — confirmed live 2026-09-30: all
  285 active versions had `activated_at` one second after node boot,
  and the 2026-09-29 21:00 UTC run wrote zero snapshots despite 1,914
  runs closing that day. See `StrategyVersion.activated_at`'s own doc
  for why this exists as a persistent field rather than being derived
  from `SimRun` state.

  Re-fetches `version` by id before building the changeset rather than
  trusting the caller's own (possibly stale) struct — confirmed via a
  real bug: `Ecto.Repo.update/2` only emits SQL for fields that differ
  from the struct's own in-memory value, so a caller re-activating with
  a `version` struct loaded before an earlier `deactivate/1` call (which
  writes `deactivated_at` straight to the DB, not to that in-memory
  struct) produced a changeset where `deactivated_at: nil` looked like
  "no change" (`nil -> nil` in memory) and silently never reached the
  UPDATE statement, leaving the DB row's stale `deactivated_at`
  unchanged even though `activated_at` was written correctly.
  """
  @spec mark_activated(StrategyVersion.t()) ::
          {:ok, StrategyVersion.t()} | {:error, Ecto.Changeset.t()}
  def mark_activated(%StrategyVersion{id: id}) do
    current = get_strategy_version!(id)

    activated_at =
      if active?(current),
        do: current.activated_at,
        else: DateTime.utc_now() |> DateTime.truncate(:second)

    current
    |> StrategyVersion.activation_changeset(%{
      activated_at: activated_at,
      deactivated_at: nil
    })
    |> Repo.update()
  end

  defp active?(%StrategyVersion{activated_at: activated_at, deactivated_at: deactivated_at}),
    do: not is_nil(activated_at) and is_nil(deactivated_at)

  @doc """
  Marks `version` as durably deactivated — sets `deactivated_at` to
  now. Called by `SimActivator.deactivate/1` unconditionally (even for
  a version with zero running monitors to stop), so "deactivated" is
  never left stale after an explicit deactivate action.
  """
  @spec mark_deactivated(StrategyVersion.t()) ::
          {:ok, StrategyVersion.t()} | {:error, Ecto.Changeset.t()}
  def mark_deactivated(%StrategyVersion{} = version) do
    version
    |> StrategyVersion.activation_changeset(%{
      deactivated_at: DateTime.utc_now() |> DateTime.truncate(:second)
    })
    |> Repo.update()
  end

  # --- Lifecycle --------------------------------------------------------------
  #
  # Three stages: discovery -> quarantine -> test_portfolio, plus terminal
  # retired (unretireable back to discovery). No "live" stage — see
  # StrategyVersion's own moduledoc.

  @doc """
  Promotes `version` to `to` (one of `"quarantine"`, `"test_portfolio"`,
  or `"discovery"` — the last only valid from `"retired"`, i.e.
  "unretire"). `discovery -> quarantine` requires a `target_pool_id` and
  sets `quarantine_started_at`/resets `quarantine_trading_days`, mirroring
  `trading_system.promote_strategy_version/2`. `quarantine -> test_portfolio`
  sets `test_portfolio_at` (overwritten if the version is downgraded to
  quarantine and promoted again).
  """
  @spec promote_strategy_version(StrategyVersion.t(), String.t()) ::
          {:ok, StrategyVersion.t()}
          | {:error, :invalid_transition}
          | {:error, :no_target_pool}
          | {:error, Ecto.Changeset.t()}
  def promote_strategy_version(
        %StrategyVersion{lifecycle_stage: "discovery", target_pool_id: nil},
        "quarantine"
      ) do
    {:error, :no_target_pool}
  end

  def promote_strategy_version(
        %StrategyVersion{lifecycle_stage: "discovery", target_pool_id: target_pool_id} = version,
        "quarantine"
      )
      when not is_nil(target_pool_id) do
    version
    |> StrategyVersion.lifecycle_stage_changeset(%{
      "lifecycle_stage" => "quarantine",
      "quarantine_started_at" => DateTime.utc_now() |> DateTime.truncate(:second),
      "quarantine_trading_days" => 0
    })
    |> Repo.update()
  end

  def promote_strategy_version(
        %StrategyVersion{lifecycle_stage: "quarantine"} = version,
        "test_portfolio"
      ) do
    version
    |> StrategyVersion.lifecycle_stage_changeset(%{
      "lifecycle_stage" => "test_portfolio",
      "test_portfolio_at" => DateTime.utc_now() |> DateTime.truncate(:second)
    })
    |> Repo.update()
  end

  def promote_strategy_version(
        %StrategyVersion{lifecycle_stage: "retired"} = version,
        "discovery"
      ) do
    # Clear the reason with the stage: a stale "lifecycle_review" on a live
    # version reads as retired in reports and lists it as changed every day.
    version
    |> StrategyVersion.lifecycle_stage_changeset(%{
      "lifecycle_stage" => "discovery",
      "retired_reason" => nil
    })
    |> Repo.update()
  end

  def promote_strategy_version(%StrategyVersion{}, to)
      when to in ["discovery", "quarantine", "test_portfolio", "retired"] do
    {:error, :invalid_transition}
  end

  @doc """
  Downgrades `version` to `to` (`"retired"` from any non-terminal stage,
  or `"quarantine"` from `"test_portfolio"`). `reason` is one of
  `StrategyVersion.retired_reasons/0`, only meaningful for a `"retired"`
  transition.

  Retiring an active version deactivates it first
  (`SimActivator.deactivate/1`: stops its monitors, flattening any open
  position), so a retired version never keeps trading. Every caller gets
  this: the Retire buttons, the API `downgrade` endpoint, the MCP
  `downgrade_version` tool, the quarantine job and `LifecycleReview`.
  A version that is already deactivated keeps its `deactivated_at`.
  """
  @spec downgrade_strategy_version(StrategyVersion.t(), String.t(), String.t()) ::
          {:ok, StrategyVersion.t()}
          | {:error, :invalid_transition}
          | {:error, Ecto.Changeset.t()}
  def downgrade_strategy_version(strategy_version, to, reason \\ "manual")

  def downgrade_strategy_version(
        %StrategyVersion{lifecycle_stage: stage} = version,
        "retired",
        reason
      )
      when stage in ["discovery", "quarantine", "test_portfolio"] do
    version = deactivate_if_active(version)

    version
    |> StrategyVersion.lifecycle_stage_changeset(%{
      "lifecycle_stage" => "retired",
      "retired_reason" => reason
    })
    |> Repo.update()
  end

  def downgrade_strategy_version(
        %StrategyVersion{lifecycle_stage: "test_portfolio"} = version,
        "quarantine",
        _reason
      ) do
    version
    |> StrategyVersion.lifecycle_stage_changeset(%{"lifecycle_stage" => "quarantine"})
    |> Repo.update()
  end

  def downgrade_strategy_version(%StrategyVersion{}, to, _reason)
      when to in ["quarantine", "retired"] do
    {:error, :invalid_transition}
  end

  # Manual retirement (Retire buttons, API, MCP) used to change only the
  # stage, leaving the version's monitors trading until someone
  # deactivated it by hand. Reads activation from the database, since a
  # caller may pass a stale struct. Also deactivates a version marked
  # deactivated that still has running monitors, as the quarantine job
  # and LifecycleReview did when they called deactivate unconditionally.
  defp deactivate_if_active(%StrategyVersion{id: id} = version) do
    current = get_strategy_version!(id)
    active? = current.activated_at && is_nil(current.deactivated_at)

    if active? || TradingOptionsSim.ContractMonitor.monitors_for_version(id) != [] do
      {:ok, _count} = TradingOptionsSim.SimActivator.deactivate(current)
      get_strategy_version!(id)
    else
      %{version | activated_at: current.activated_at, deactivated_at: current.deactivated_at}
    end
  end

  @retired_live_tag "retired-live"

  @doc """
  Records a link to `live_strategy_app`'s own strategy record on a
  `test_portfolio`-stage version — `lifecycle_stage` stays
  `test_portfolio`. Called by the pulling app's own promotion flow
  (e.g. `trading_live`) after it has already built its local record —
  see `OPTIONS_SIM_ARCHITECTURE_PLAN.md` §4 for the corrected pull
  direction (this app never calls out to `trading_live`; `trading_live`
  calls in here).

  `trading_live` unlinks a strategy when it is deactivated and links it
  again when it is reactivated. It can hold several live copies of one
  version, and only the last copy to stop unlinks, so the copy that starts
  again may not be the one linked last. So an unlinked `quarantine` version
  tagged `"retired-live"` is also accepted from any record of the *same
  app*: it is trading live, so it goes back to `test_portfolio` (with its
  original `test_portfolio_at`), even if someone moved it to quarantine by
  hand before the unlink. Any other version outside `test_portfolio` is
  refused.

  Linking always clears `live_unlinked_at` and the `"retired-live"` tag.
  """
  @spec link_live_strategy(StrategyVersion.t(), String.t(), String.t()) ::
          {:ok, StrategyVersion.t()}
          | {:error, :invalid_transition}
          | {:error, Ecto.Changeset.t()}
  def link_live_strategy(%StrategyVersion{id: id}, live_strategy_app, live_strategy_id) do
    Repo.transaction(fn ->
      version = id |> lock_strategy_version!() |> Repo.preload(:tags)
      retired_tag = Enum.find(version.tags, &(&1.name == @retired_live_tag))

      with :ok <- check_linkable(version, retired_tag, live_strategy_app),
           {:ok, linked} <-
             version
             |> StrategyVersion.link_live_strategy_changeset(%{
               "lifecycle_stage" => "test_portfolio",
               "live_strategy_app" => live_strategy_app,
               "live_strategy_id" => live_strategy_id,
               "live_strategy_active" => true,
               "live_linked_at" => linked_at(version, live_strategy_app, live_strategy_id),
               "live_unlinked_at" => nil
             })
             |> Repo.update(),
           {:ok, _} <- remove_retired_live_tag(linked, retired_tag) do
        get_strategy_version!(id)
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  # Linking and unlinking re-read the row under a lock, so neither decides
  # on, or overwrites, a change committed after the caller loaded its struct.
  # NO KEY: doesn't block inserts that reference the version (sim_runs).
  defp lock_strategy_version!(id) do
    Repo.one!(from v in StrategyVersion, where: v.id == ^id, lock: "FOR NO KEY UPDATE")
  end

  defp check_linkable(%StrategyVersion{lifecycle_stage: "test_portfolio"}, _tag, _app), do: :ok

  defp check_linkable(
         %StrategyVersion{
           lifecycle_stage: "quarantine",
           live_strategy_app: app,
           live_strategy_active: false
         },
         %Tag{},
         app
       ),
       do: :ok

  defp check_linkable(%StrategyVersion{}, _tag, _app), do: {:error, :invalid_transition}

  defp remove_retired_live_tag(version, nil), do: {:ok, version}

  defp remove_retired_live_tag(version, tag),
    do: remove_tag_from_strategy_version(version, tag.id)

  # A repeat link to the same live record (trading_live re-links its
  # strategies, e.g. on restart) keeps the original time, so
  # `live_linked_at` means "first linked", not "last re-linked". A link to
  # a different app or record starts a new link and takes the current time.
  defp linked_at(
         %StrategyVersion{
           live_strategy_app: app,
           live_strategy_id: id,
           live_linked_at: %DateTime{} = at
         },
         app,
         id
       ),
       do: at

  defp linked_at(%StrategyVersion{}, _app, _id), do: DateTime.utc_now()

  @doc """
  Unlinks `version` from whichever `live_strategy_app` it was linked to
  — called when that app kills/deletes/unpromotes the strategy it was
  linked to. `{:error, :not_linked}` if `live_strategy_active` is
  already `false`. Leaves `live_strategy_app`/`live_strategy_id`/
  `live_linked_at` in place as history — see
  `StrategyVersion.unlink_live_strategy_changeset/2`'s own doc.

  The live app retiring a strategy also ends its time in the test
  portfolio here: a `test_portfolio` version goes back to `quarantine`,
  and every unlinked version is tagged `"#{@retired_live_tag}"`. It keeps
  paper trading so its results after retirement can be followed (from
  `live_unlinked_at`). The automatic retirement jobs skip any version
  with a `live_strategy_id`, which unlinking keeps, so it is not retired
  for losing. All three changes commit together or not at all.
  `link_live_strategy/3` undoes them if the same live app links again.
  """
  @spec unlink_live_strategy(StrategyVersion.t()) ::
          {:ok, StrategyVersion.t()} | {:error, :not_linked} | {:error, Ecto.Changeset.t()}
  def unlink_live_strategy(%StrategyVersion{id: id}) do
    Repo.transaction(fn ->
      version = lock_strategy_version!(id)

      with :ok <- check_linked(version),
           {:ok, unlinked} <-
             version
             |> StrategyVersion.unlink_live_strategy_changeset(%{
               "live_strategy_active" => false,
               "live_unlinked_at" => DateTime.utc_now()
             })
             |> Repo.update(),
           {:ok, demoted} <- demote_after_live_retirement(unlinked),
           {:ok, _tagged} <- add_tag_to_strategy_version_by_name(demoted, @retired_live_tag) do
        get_strategy_version!(demoted.id)
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp check_linked(%StrategyVersion{live_strategy_active: true}), do: :ok
  defp check_linked(%StrategyVersion{}), do: {:error, :not_linked}

  defp demote_after_live_retirement(%StrategyVersion{lifecycle_stage: "test_portfolio"} = v),
    do: downgrade_strategy_version(v, "quarantine")

  defp demote_after_live_retirement(%StrategyVersion{} = v), do: {:ok, v}

  @doc "Tag put on a version when the live app retires (unlinks) the strategy built from it."
  @spec retired_live_tag() :: String.t()
  def retired_live_tag, do: @retired_live_tag

  # --- Quarantine eligibility (§2, "Difference from trading_system") --------

  # v1 fixed thresholds — no AppSettings-style runtime-configurable
  # schema exists in this app yet (trading_system's own version of these
  # is operator-tunable; not needed until there's real closed-run
  # history to tune against, per §2's own deferral note). Intentionally
  # much simpler than trading_system's real gates (no regime buckets, no
  # target-pool exclusion list, no expectancy_r-normalized check) — this
  # is a proportionate v1 for an app with no live-money consequence of
  # its own; trading_live's own gates are the real backstop before
  # capital follows a linked version.
  @quarantine_min_closed_runs 20
  @quarantine_min_realized_pnl Decimal.new(0)
  @quarantine_max_trading_days 20
  @quarantine_max_loss_ratio Decimal.new("2.0")

  # No automatic retirement before a version has traded on this many
  # distinct days (user's choice, 2026-10-22). Calendar age doesn't
  # count: a version 120 days old that traded on 14 of them is kept.
  # Before this, LifecycleReview retired discovery losers after only 3
  # sessions -- 49 of its first 51 retirements had fewer than 15.
  @min_trading_days_to_retire 15

  # Versions with this tag are never retired automatically, by job 3
  # below or by LifecycleReview: the control and arms of a running A/B
  # experiment, which must keep trading on the same dates until it reads
  # out (first use: the 2026-10-27 options exit test, whose controls are
  # quarantine versions past the floor). Remove the tag at readout.
  @experiment_hold_tag "Experiment-Hold"

  @doc """
  Job 1 of the daily quarantine-eligibility check
  (`TradingOptionsSim.Sim.Workers.QuarantineEligibilityWorker`):
  increments `quarantine_trading_days` for every `quarantine`-stage
  version with at least one run that closed on `trading_date`, and
  stamps `quarantine_last_counted_date` on every quarantine version
  regardless (so a version with no run that day still records it was
  checked). `quarantine_last_counted_date != trading_date` guards
  against double-counting on an Oban retry — ported from
  `TradingSystem.Trading.update_quarantine_trading_days/1`'s identical
  idempotency guard.
  """
  @spec update_quarantine_trading_days(Date.t()) :: :ok
  def update_quarantine_trading_days(trading_date) do
    quarantine_versions =
      StrategyVersion
      |> where([v], v.lifecycle_stage == "quarantine")
      |> where(
        [v],
        is_nil(v.quarantine_last_counted_date) or v.quarantine_last_counted_date != ^trading_date
      )
      |> Repo.all()

    if quarantine_versions != [] do
      version_ids = Enum.map(quarantine_versions, & &1.id)

      versions_with_close_today =
        SimRun
        |> where([r], r.strategy_version_id in ^version_ids)
        |> where([r], r.status == "closed")
        |> where([r], is_nil(r.excluded_reason))
        |> entered()
        |> where([r], fragment("?::date", r.exit_at) == ^trading_date)
        |> select([r], r.strategy_version_id)
        |> distinct(true)
        |> Repo.all()
        |> MapSet.new()

      Enum.each(quarantine_versions, fn version ->
        attrs =
          if MapSet.member?(versions_with_close_today, version.id) do
            %{
              "quarantine_trading_days" => version.quarantine_trading_days + 1,
              "quarantine_last_counted_date" => trading_date
            }
          else
            %{"quarantine_last_counted_date" => trading_date}
          end

        version
        |> StrategyVersion.lifecycle_stage_changeset(attrs)
        |> Repo.update!()
      end)
    end

    :ok
  end

  @doc """
  Job 2: auto-promotes every `discovery`-stage version with a
  `target_pool_id` set, at least `#{@quarantine_min_closed_runs}` closed
  runs, and non-negative total `realized_pnl` (strictly `>= 0`, matching
  `@quarantine_min_realized_pnl`) into `quarantine`. A version with no
  `target_pool_id` is skipped (stays in `discovery`, eligible again next
  run) — same gap `trading_system`'s own job closes for a version that
  slipped in before a pool was required; nothing here promotes an
  unscoped version into a stage where `lifecycle_stage_changeset/2`'s
  own "frozen while quarantined" rule would make fixing it require a
  fork.

  Never promotes an always-long control (strategy name contains
  "Control"), nor an arm of a running or ready `TrackExperiment`
  experiment (`reject_experiment_arms/1`).
  """
  @spec auto_promote_eligible_discovery_versions() :: {:ok, [StrategyVersion.t()]}
  def auto_promote_eligible_discovery_versions do
    discovery_version_ids =
      StrategyVersion
      |> join(:inner, [v], s in assoc(v, :strategy))
      |> where([v], v.lifecycle_stage == "discovery")
      |> where([v], not is_nil(v.target_pool_id))
      # Always-long controls are baselines, not candidates: a lucky
      # stretch shouldn't move one into quarantine. Same name match as
      # auto_retire_failing_quarantine_versions/0 and LifecycleReview.
      |> where([_v, s], not ilike(s.name, "%Control%"))
      |> select([v], v.id)
      |> Repo.all()
      # An arm's stage stays put while its experiment runs.
      |> reject_experiment_arms()

    eligible_ids =
      discovery_version_ids
      |> Enum.filter(fn version_id ->
        stats = closed_run_stats(version_id)

        stats.closed_count >= @quarantine_min_closed_runs and
          Decimal.compare(stats.total_realized_pnl, @quarantine_min_realized_pnl) != :lt
      end)

    promoted =
      Enum.map(eligible_ids, fn version_id ->
        version = get_strategy_version!(version_id)
        {:ok, promoted_version} = promote_strategy_version(version, "quarantine")
        promoted_version
      end)

    {:ok, promoted}
  end

  @doc """
  Job 3: auto-retires (`reason: "failed_quarantine"`) every
  `quarantine`-stage version that has run at least
  `#{@quarantine_max_trading_days}` trading days AND whose losses
  outweigh its wins by more than `#{@quarantine_max_loss_ratio}}`x
  (`total_loss / total_win > #{@quarantine_max_loss_ratio}`, skipped —
  not retired — when `total_win` is zero, since a ratio against zero
  wins is undefined rather than infinitely bad: a version with zero
  wins and zero losses so far has nothing to judge yet, and one with
  losses but literally no wins is a `total_win: 0` edge case this
  simple v1 gate deliberately leaves for a human to look at rather than
  auto-retiring on a division by zero). Both conditions must hold —
  tenure alone (a version still net-positive after 20 days) is not a
  failure; magnitude alone (one bad early day) is not either. Ordered
  after jobs 1/2 in `run_quarantine_eligibility_check/1` for the same
  reason `trading_system`'s own worker runs its 3 jobs in sequence:
  job 1 must land today's day-count before this job judges tenure
  against it.

  Never retires a version linked to trading_live, an always-long
  control (strategy name contains "Control"), one tagged
  `"#{@experiment_hold_tag}"` (a running experiment), or an arm of a
  running or ready `TrackExperiment` experiment
  (`TrackExperiment.protected_version_ids/0`), nor one that has traded on
  fewer than `#{@min_trading_days_to_retire}` distinct days in its life
  (`enough_trading_days_to_retire?/1`).
  """
  @spec auto_retire_failing_quarantine_versions() :: {:ok, [StrategyVersion.t()]}
  def auto_retire_failing_quarantine_versions do
    quarantine_version_ids =
      StrategyVersion
      |> join(:inner, [v], s in assoc(v, :strategy))
      |> where([v], v.lifecycle_stage == "quarantine")
      |> where([v], v.quarantine_trading_days >= @quarantine_max_trading_days)
      # Never retire a version promoted to trading_live automatically.
      |> where([v], is_nil(v.live_strategy_id))
      # Always-long controls are the baselines every strategy is judged
      # against, and they are expected to lose a little (theta plus
      # commission). Same name match as LifecycleReview.
      |> where([_v, s], not ilike(s.name, "%Control%"))
      |> where([v], v.id not in subquery(experiment_hold_version_ids()))
      |> select([v], v.id)
      |> Repo.all()
      # Arms of a running experiment are judged by it, not by this job.
      # The Experiment-Hold tag above is kept during the transition.
      |> reject_experiment_arms()

    # A failing version that is profitable in one regime is NOT retired
    # here: TradingOptionsSim.LifecycleReview forks it with that regime
    # gate and deactivates it instead.
    # quarantine_trading_days only counts days in quarantine with a close,
    # but it can be edited by hand, so the lifetime floor is checked
    # directly as well.
    failing_ids =
      Enum.filter(quarantine_version_ids, fn version_id ->
        enough_trading_days_to_retire?(version_id) and quarantine_failing?(version_id) and
          is_nil(best_regime_cell(version_id))
      end)

    # A version with a proven edge in one regime (RegimeEdge: corrected
    # session-clustered lower bound > 0) is kept, not retired. Shared rule
    # with trading_system and trading_live, 2026-11-21.
    edges = regime_edge(failing_ids)

    {kept, failing_ids} =
      Enum.split_with(failing_ids, &match?(%{has_edge: true}, Map.get(edges, &1)))

    for id <- kept do
      Logger.info(
        "Quarantine job 3: kept_for_regime_edge #{id}: " <>
          RegimeEdge.describe(hd(edges[id].edges))
      )
    end

    retired =
      Enum.map(failing_ids, fn version_id ->
        # downgrade_strategy_version/3 deactivates the version first
        # (stopping its monitors and flattening any open position).
        # Before #165, 01a11669-f009 (retired at 07:00 on 2026-11-06) kept
        # trading all day, and the restart that evening left two of its
        # positions open with no monitor, since the reactivator skips
        # retired versions.
        version = get_strategy_version!(version_id)

        {:ok, retired_version} =
          downgrade_strategy_version(version, "retired", "failed_quarantine")

        retired_version
      end)

    {:ok, retired}
  end

  @doc """
  Runs jobs 1-3 in order for `trading_date` (defaults to yesterday, UTC
  — same default `trading_system`'s own
  `run_quarantine_eligibility_check/1` uses, and for the identical
  reason: a version's `quarantine_trading_days` should only ever
  advance for a fully-closed trading day, and this check runs early
  enough in the UTC day — see the `Oban.Plugins.Cron` entry in
  `config.exs` — that "today" (UTC) has not traded yet). Job 1's
  day-count update must land before job 3's tenure check reads it —
  see that job's own doc.
  """
  @spec run_quarantine_eligibility_check(Date.t()) :: :ok
  def run_quarantine_eligibility_check(trading_date \\ Date.add(Date.utc_today(), -1)) do
    update_quarantine_trading_days(trading_date)
    auto_promote_eligible_discovery_versions()
    auto_retire_failing_quarantine_versions()
    :ok
  end

  # Closed-run realized_pnl breakdown for one version — total (win +
  # loss combined, can be negative), and win/loss split as separate
  # non-negative totals (win: sum of positive realized_pnl; loss: sum
  # of |negative realized_pnl|) so callers can compute a loss ratio
  # without re-deriving the split themselves.
  defp closed_run_stats(version_id) do
    closed_runs =
      SimRun
      |> where([r], r.strategy_version_id == ^version_id)
      |> where([r], r.status == "closed")
      |> where([r], is_nil(r.excluded_reason))
      |> entered()
      |> select([r], {r.realized_pnl, r.realized_pnl_net})
      |> Repo.all()

    Enum.reduce(
      closed_runs,
      %{
        closed_count: 0,
        total_realized_pnl: Decimal.new(0),
        total_win: Decimal.new(0),
        total_loss: Decimal.new(0),
        total_win_net: Decimal.new(0),
        total_loss_net: Decimal.new(0)
      },
      fn {gross, net}, acc ->
        pnl = gross || Decimal.new(0)
        # Net of commissions where known; the gross figure otherwise.
        net = net || pnl

        acc
        |> Map.update!(:closed_count, &(&1 + 1))
        |> Map.update!(:total_realized_pnl, &Decimal.add(&1, pnl))
        |> add_win_loss(pnl, :total_win, :total_loss)
        |> add_win_loss(net, :total_win_net, :total_loss_net)
      end
    )
  end

  defp add_win_loss(acc, pnl, win_key, loss_key) do
    case Decimal.compare(pnl, Decimal.new(0)) do
      :lt -> Map.update!(acc, loss_key, &Decimal.add(&1, Decimal.abs(pnl)))
      _ -> Map.update!(acc, win_key, &Decimal.add(&1, pnl))
    end
  end

  @doc """
  The quarantine failure test (job 3), on NET P&L after commissions:
  losses more than `#{@quarantine_max_loss_ratio}`x wins, or losses with
  no wins at all. Before 2026-10-03 this used gross P&L, so a version
  losing only to commissions never failed, and a version with losses
  but zero wins was skipped as a division by zero.
  """
  @spec quarantine_failing?(String.t()) :: boolean()
  def quarantine_failing?(version_id) do
    %{total_win_net: win, total_loss_net: loss} = closed_run_stats(version_id)

    cond do
      Decimal.compare(win, 0) == :gt ->
        Decimal.compare(Decimal.div(loss, win), @quarantine_max_loss_ratio) == :gt

      true ->
        Decimal.compare(loss, 0) == :gt
    end
  end

  @doc "Distinct days a version must have traded on before it can be retired automatically."
  @spec min_trading_days_to_retire() :: pos_integer()
  def min_trading_days_to_retire, do: @min_trading_days_to_retire

  @doc "Tag that exempts a version from automatic retirement while an experiment runs."
  @spec experiment_hold_tag() :: String.t()
  def experiment_hold_tag, do: @experiment_hold_tag

  @doc """
  Drops the ids of versions that are arms of a running or ready
  `TrackExperiment` experiment (`TrackExperiment.protected_version_ids/0`).
  Used next to the `#{@experiment_hold_tag}` tag wherever that tag exempts
  a version.
  """
  @spec reject_experiment_arms([Ecto.UUID.t()]) :: [Ecto.UUID.t()]
  def reject_experiment_arms([]), do: []

  def reject_experiment_arms(ids) do
    protected = TrackExperiment.protected_version_ids()
    Enum.reject(ids, &MapSet.member?(protected, &1))
  end

  defp experiment_hold_version_ids do
    from svt in "strategy_version_tags",
      join: t in Tag,
      on: t.id == svt.tag_id,
      where: t.name == ^@experiment_hold_tag,
      select: svt.strategy_version_id
  end

  @doc """
  `%{version_id => days}`: the number of distinct exit dates with a
  closed, entered, non-excluded run, per version. Versions that never
  traded are absent (read them as 0).
  """
  @spec trading_days([String.t()]) :: %{String.t() => non_neg_integer()}
  def trading_days([]), do: %{}

  def trading_days(version_ids) do
    SimRun
    |> where([r], r.strategy_version_id in ^version_ids and r.status == "closed")
    |> where([r], is_nil(r.excluded_reason))
    |> entered()
    |> group_by([r], r.strategy_version_id)
    |> select([r], {r.strategy_version_id, count(fragment("DISTINCT (?)::date", r.exit_at))})
    |> Repo.all()
    |> Map.new()
  end

  @doc "Whether `version_id` has traded on enough distinct days to be retired automatically."
  @spec enough_trading_days_to_retire?(String.t()) :: boolean()
  def enough_trading_days_to_retire?(version_id),
    do: Map.get(trading_days([version_id]), version_id, 0) >= @min_trading_days_to_retire

  # A regime cell needs this much evidence before it saves a losing
  # version (user's choice, 2026-10-03): >= 15 trades over >= 2 sessions
  # with positive NET P&L.
  @regime_cell_min_trades 15
  @regime_cell_min_sessions 2

  @doc """
  The trend x vol regime cell where `version_id` has been profitable,
  or `nil`. Closed, entered, non-excluded runs are grouped by the regime
  recorded at entry (`entry_snapshot` regime_trend_ordinal /
  regime_vol_ordinal, -1/0/1). A cell qualifies with at least
  #{@regime_cell_min_trades} trades, at least #{@regime_cell_min_sessions}
  distinct exit dates and positive net P&L (commissions in; gross where
  net is unknown). The best by net P&L per trade is returned as
  `%{trend: t, vol: v, n: n, sessions: s, net: net, per_trade: x}`.
  Trades with no recorded regime are ignored.
  """
  @spec best_regime_cell(String.t()) :: map() | nil
  def best_regime_cell(version_id) do
    SimRun
    |> where([r], r.strategy_version_id == ^version_id and r.status == "closed")
    |> where([r], is_nil(r.excluded_reason))
    |> entered()
    |> where([r], fragment("jsonb_exists(?, 'regime_trend_ordinal')", r.entry_snapshot))
    |> where([r], fragment("jsonb_exists(?, 'regime_vol_ordinal')", r.entry_snapshot))
    |> group_by([r], [
      fragment("(?->>'regime_trend_ordinal')::int", r.entry_snapshot),
      fragment("(?->>'regime_vol_ordinal')::int", r.entry_snapshot)
    ])
    |> select([r], %{
      trend: fragment("(?->>'regime_trend_ordinal')::int", r.entry_snapshot),
      vol: fragment("(?->>'regime_vol_ordinal')::int", r.entry_snapshot),
      n: count(r.id),
      sessions: count(fragment("DISTINCT (?)::date", r.exit_at)),
      net: sum(coalesce(r.realized_pnl_net, r.realized_pnl))
    })
    |> Repo.all()
    |> Enum.filter(fn cell ->
      cell.n >= @regime_cell_min_trades and cell.sessions >= @regime_cell_min_sessions and
        cell.net != nil and Decimal.compare(cell.net, 0) == :gt
    end)
    |> Enum.map(&Map.put(&1, :per_trade, Decimal.div(&1.net, &1.n)))
    |> Enum.max_by(&Decimal.to_float(&1.per_trade), fn -> nil end)
  end

  # A run closed without ever filling an entry (`manual_no_entry`, left
  # by SimActivator.deactivate/1 on a flat monitor) is not a trade: no
  # position, no P&L. Every count/score of closed runs goes through this
  # so a deactivation can't pad a promotion gate's run count, a
  # quarantine day count, or a snapshot's loss column.
  defp entered(query), do: where(query, [r], not is_nil(r.entry_at))

  # --- Target pools -------------------------------------------------------

  def create_target_pool(attrs) do
    %TargetPool{}
    |> TargetPool.changeset(attrs)
    |> Repo.insert()
  end

  def get_target_pool!(id), do: Repo.get!(TargetPool, id) |> Repo.preload(:target_pool_members)

  def list_target_pools do
    Repo.all(TargetPool)
  end

  def add_target_pool_member(%TargetPool{} = pool, attrs) do
    %TargetPoolMember{}
    |> TargetPoolMember.changeset(put_key(attrs, :target_pool_id, pool.id))
    |> Repo.insert()
  end

  def list_target_pool_members(%TargetPool{id: target_pool_id}) do
    TargetPoolMember
    |> where([m], m.target_pool_id == ^target_pool_id)
    |> Repo.all()
  end

  # --- Tags ---------------------------------------------------------------

  @doc "Upserts a `Tag` by exact name match, per `Tag`'s own moduledoc."
  def get_or_create_tag(name) do
    trimmed = String.trim(name)

    case Repo.get_by(Tag, name: trimmed) do
      nil ->
        %Tag{}
        |> Tag.changeset(%{name: trimmed})
        |> Repo.insert()

      tag ->
        {:ok, tag}
    end
  end

  def list_tags do
    Repo.all(Tag)
  end

  @doc """
  Deletes `tag` outright — removes it from every `StrategyVersion`/
  `SimRun` it's currently applied to (both join tables cascade via
  `on_delete: :delete_all`, per their own migrations) rather than
  leaving it dangling on any of them. Settings' tag management screen
  is the one real caller; this is a destructive, unrecoverable action
  by design (re-creating a tag by the same name afterward is a new
  row, with no memory of what it used to be applied to).
  """
  @spec delete_tag(Tag.t()) :: {:ok, Tag.t()} | {:error, Ecto.Changeset.t()}
  def delete_tag(%Tag{} = tag) do
    Repo.delete(tag)
  end

  @doc "Replaces `version`'s full tag set with `tag_ids` — an empty list clears every tag."
  def put_strategy_version_tags(%StrategyVersion{} = version, tag_ids) do
    tags = Repo.all(from t in Tag, where: t.id in ^tag_ids)

    version
    |> Repo.preload(:tags)
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.put_assoc(:tags, tags)
    |> Repo.update()
  end

  @doc "Get-or-creates `tag_name` and unions it onto `version`'s existing tags — a no-op if already present."
  def add_tag_to_strategy_version_by_name(%StrategyVersion{} = version, tag_name) do
    with {:ok, tag} <- get_or_create_tag(tag_name) do
      version = Repo.preload(version, :tags)
      existing_ids = Enum.map(version.tags, & &1.id)

      if tag.id in existing_ids do
        {:ok, version}
      else
        put_strategy_version_tags(version, existing_ids ++ [tag.id])
      end
    end
  end

  @doc "Removes one tag from `version`'s tag set by id — a no-op if it isn't currently applied."
  @spec remove_tag_from_strategy_version(StrategyVersion.t(), String.t()) ::
          {:ok, StrategyVersion.t()} | {:error, Ecto.Changeset.t()}
  def remove_tag_from_strategy_version(%StrategyVersion{} = version, tag_id) do
    version = Repo.preload(version, :tags)
    remaining_ids = version.tags |> Enum.reject(&(&1.id == tag_id)) |> Enum.map(& &1.id)
    put_strategy_version_tags(version, remaining_ids)
  end

  @doc "Replaces `run`'s full tag set with `tag_ids` — an empty list clears every tag. Mirrors `put_strategy_version_tags/2`."
  def put_run_tags(%SimRun{} = run, tag_ids) do
    tags = Repo.all(from t in Tag, where: t.id in ^tag_ids)

    run
    |> Repo.preload(:tags)
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.put_assoc(:tags, tags)
    |> Repo.update()
  end

  @doc "Get-or-creates `tag_name` and unions it onto `run`'s existing tags — a no-op if already present. Mirrors `add_tag_to_strategy_version_by_name/2`."
  def add_tag_to_run_by_name(%SimRun{} = run, tag_name) do
    with {:ok, tag} <- get_or_create_tag(tag_name) do
      run = Repo.preload(run, :tags)
      existing_ids = Enum.map(run.tags, & &1.id)

      if tag.id in existing_ids do
        {:ok, run}
      else
        put_run_tags(run, existing_ids ++ [tag.id])
      end
    end
  end

  # --- Sim runs / fills -----------------------------------------------------

  @doc "Opens a new `SimRun` for `version` against the resolved contract in `attrs`."
  def open_sim_run(%StrategyVersion{} = version, attrs) do
    %SimRun{}
    |> SimRun.changeset(put_key(attrs, :strategy_version_id, version.id))
    |> Repo.insert()
  end

  @doc """
  Preloads `:tags` — same reasoning as `get_strategy_version!/1`'s own
  doc: every real caller either needs it for serialization or is
  unaffected by the extra join. `RunsLive` previously worked around the
  gap itself with a manual `Repo.preload(:tags)` call.
  """
  def get_sim_run!(id), do: Repo.get!(SimRun, id) |> Repo.preload(:tags)

  @doc """
  Persists a moved stop-loss / take-profit for an open run (ratchet or
  trailing stop), so a restarted monitor resumes from it. A missing run
  is logged and ignored: the monitor keeps the level in memory either way.

  So is a database that can't take the write. A trailing stop moves on
  most ticks, and on 2026-11-02 a pool exhaustion raised here inside 29
  monitors at once; each crashed mid-position and restarted flat. The
  next move persists the stop again, so a missed write costs nothing.
  """
  @spec update_sim_run_risk_levels(String.t(), Decimal.t() | nil, Decimal.t() | nil) ::
          :ok | {:error, term()}
  def update_sim_run_risk_levels(run_id, stop_loss_price, take_profit_price) do
    do_update_sim_run_risk_levels(run_id, stop_loss_price, take_profit_price)
  rescue
    error in DBConnection.ConnectionError ->
      Logger.warning(
        "Sim: update_sim_run_risk_levels: run #{run_id} not written, " <>
          "database unavailable: #{Exception.message(error)}"
      )

      {:error, :db_unavailable}
  end

  defp do_update_sim_run_risk_levels(run_id, stop_loss_price, take_profit_price) do
    with %SimRun{} = run <- Repo.get(SimRun, run_id),
         {:ok, _run} <-
           run
           |> SimRun.risk_levels_changeset(%{
             stop_loss_price: stop_loss_price,
             take_profit_price: take_profit_price
           })
           |> Repo.update() do
      :ok
    else
      nil ->
        Logger.warning("Sim: update_sim_run_risk_levels: run #{run_id} not found")
        {:error, :not_found}

      {:error, changeset} ->
        Logger.error("Sim: update_sim_run_risk_levels failed: #{inspect(changeset.errors)}")
        {:error, changeset}
    end
  end

  @doc "Records the entry fill: creates the `entry`-kind `SimFill` and stamps `SimRun`'s own entry fields together."
  def record_entry_fill(%SimRun{} = run, fill_attrs, run_entry_attrs) do
    Repo.transaction(fn ->
      with {:ok, fill} <- create_sim_fill(run, Map.put(fill_attrs, :kind, "entry")),
           {:ok, run} <- SimRun.entry_changeset(run, run_entry_attrs) |> Repo.update() do
        {fill, run}
      else
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  @doc """
  Records a multi-leg combo's entry in one transaction: one `entry`
  `SimFill` per leg (each carrying its `leg_index`), one `SimRunLeg` row
  per leg with its entry price, and the run's own entry fields (its
  `entry_price` is the combo's NET price). All or nothing, so a combo can
  never be left half-entered. See `TradingOptionsSim.ComboMonitor`.
  """
  def record_combo_entry_fills(%SimRun{} = run, leg_fills, leg_rows, run_entry_attrs) do
    Repo.transaction(fn ->
      with {:ok, fills} <-
             insert_all_ok(leg_fills, &create_sim_fill(run, Map.put(&1, :kind, "entry"))),
           {:ok, _legs} <- insert_all_ok(leg_rows, &create_sim_run_leg(run, &1)),
           {:ok, run} <- SimRun.entry_changeset(run, run_entry_attrs) |> Repo.update() do
        {fills, run}
      else
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  @doc """
  Records a combo's exit in one transaction: one `exit` `SimFill` per
  leg, each leg's `exit_price`, and the run's exit fields.
  `leg_exit_prices` maps `leg_index` to that leg's exit fill price.
  """
  def record_combo_exit_fills(%SimRun{} = run, leg_fills, leg_exit_prices, run_exit_attrs) do
    Repo.transaction(fn ->
      with {:ok, fills} <-
             insert_all_ok(leg_fills, &create_sim_fill(run, Map.put(&1, :kind, "exit"))),
           :ok <- set_leg_exit_prices(run, leg_exit_prices),
           {:ok, run} <- SimRun.exit_changeset(run, run_exit_attrs) |> Repo.update() do
        {fills, run}
      else
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  @doc "A combo run's legs, in `leg_index` order."
  def list_sim_run_legs(%SimRun{id: run_id}) do
    SimRunLeg
    |> where([l], l.sim_run_id == ^run_id)
    |> order_by([l], asc: l.leg_index)
    |> Repo.all()
  end

  defp insert_all_ok(items, insert) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case insert.(item) do
        {:ok, row} -> {:cont, {:ok, [row | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  defp create_sim_run_leg(%SimRun{} = run, attrs) do
    %SimRunLeg{}
    |> SimRunLeg.changeset(put_key(attrs, :sim_run_id, run.id))
    |> Repo.insert()
  end

  defp set_leg_exit_prices(%SimRun{} = run, leg_exit_prices) do
    Enum.each(leg_exit_prices, fn {leg_index, price} ->
      SimRunLeg
      |> where([l], l.sim_run_id == ^run.id and l.leg_index == ^leg_index)
      |> Repo.update_all(set: [exit_price: price, updated_at: DateTime.utc_now()])
    end)
  end

  @doc "Records the exit fill: creates the `exit`-kind `SimFill` and closes the run."
  def record_exit_fill(%SimRun{} = run, fill_attrs, run_exit_attrs) do
    Repo.transaction(fn ->
      with {:ok, fill} <- create_sim_fill(run, Map.put(fill_attrs, :kind, "exit")),
           {:ok, run} <- SimRun.exit_changeset(run, run_exit_attrs) |> Repo.update() do
        {fill, run}
      else
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  defp create_sim_fill(%SimRun{} = run, attrs) do
    %SimFill{}
    |> SimFill.changeset(put_key(attrs, :sim_run_id, run.id))
    |> Repo.insert()
  end

  # R's denominator is premium at risk for every LONG run (a short uses
  # its margin, compute_short_risk_at_entry/6), including those
  # with a stop from params["risk_controls"] (written at entry since
  # 2026-09-25, and moved by params["exit_strategy"]). Premium at risk is
  # the standard convention for a defined-risk long option (its max loss
  # is the premium paid) and is known for every closed run. Switching
  # stopped runs to (entry_price - stop_loss_price) * multiplier *
  # quantity would put runs with and without stops on different R
  # scales, so it is deliberately not done; revisit only together with
  # the perf contract (0_SPEC.md).
  @doc """
  The `expectancy_r`/`lcb95`/`ucb95` R-multiple denominator for one
  entry fill: premium at risk. See the comment above for why a stop
  doesn't change it.
  """
  @spec compute_risk_at_entry(Decimal.t(), integer(), integer()) :: Decimal.t()
  def compute_risk_at_entry(entry_price, multiplier, quantity) do
    entry_price |> Decimal.mult(multiplier) |> Decimal.mult(quantity)
  end

  @naked_base_pct Decimal.new("0.20")
  @naked_min_pct Decimal.new("0.10")

  @doc """
  The R denominator for a SHORT (naked, single-leg) option entry: the
  Reg-T initial margin a broker holds against it, not the premium.

  The premium is what a short collects, not what it risks: a short
  stopped at 100% loses one premium, and an unstopped one can lose many.
  Using the premium as the denominator inflated short R and per-capital
  scores (`final_score`, `pnl_bps_h`) against longs, whose premium IS
  their capital. With the margin, R on both sides means net P&L per
  dollar of capital committed.

  Per share, the standard naked equity/ETF option requirement (FINRA
  4210 / CBOE): premium + max(20% × underlying − out-of-the-money
  amount, 10% × underlying for a call or 10% × strike for a put), then
  × multiplier × quantity. IBKR can charge more (house margin,
  leveraged ETFs); this is the regulatory floor, which is the
  conventional and reproducible choice.

  `underlying` is the spot price at the entry tick. When it is missing,
  the strike stands in for it (the OTM amount is then 0), which
  overstates the margin of a far-OTM short slightly rather than
  understating it.
  """
  @spec compute_short_risk_at_entry(
          Decimal.t(),
          Decimal.t(),
          String.t(),
          Decimal.t() | nil,
          integer(),
          integer()
        ) :: Decimal.t()
  def compute_short_risk_at_entry(entry_price, strike, right, underlying, multiplier, quantity) do
    spot = underlying || strike

    {otm, minimum} =
      case right do
        "C" -> {Decimal.max(Decimal.sub(strike, spot), 0), Decimal.mult(@naked_min_pct, spot)}
        "P" -> {Decimal.max(Decimal.sub(spot, strike), 0), Decimal.mult(@naked_min_pct, strike)}
      end

    requirement =
      @naked_base_pct
      |> Decimal.mult(spot)
      |> Decimal.sub(otm)
      |> Decimal.max(minimum)

    entry_price
    |> Decimal.add(requirement)
    |> Decimal.mult(multiplier)
    |> Decimal.mult(quantity)
  end

  @doc """
  The label for what `risk_at_entry` (R's and capital's denominator)
  measures on a version's runs: `"premium_at_risk"` for a long,
  `"reg_t_margin"` for a short (see `compute_short_risk_at_entry/6`).
  Short runs entered before this landed were backfilled to the margin
  basis on 2026-10-17, keeping the old premium figure in
  `context["risk_at_entry_premium_basis"]`.

  Given a whole version, a multi-leg combo is `"max_loss"`: its
  `risk_at_entry` is the structure's defined maximum loss
  (`Combo.risk_at_entry/4`), not margin on a naked short.
  """
  @spec r_denominator(StrategyVersion.t() | String.t() | nil) :: String.t()
  def r_denominator(%StrategyVersion{option_leg_config: config, direction: direction}) do
    if TradingOptionsSim.Combo.combo?(config || %{}),
      do: "max_loss",
      else: r_denominator(direction)
  end

  def r_denominator("short"), do: "reg_t_margin"
  def r_denominator(_long), do: "premium_at_risk"

  @churn_max_hold_time_seconds 90
  @churn_max_reopen_gap_seconds 120

  @doc """
  Flags the immediately-prior closed run for `{strategy_version_id,
  symbol}` as churn if `new_run` (just opened) is a flatten-and-reopen
  of it — held for under #{@churn_max_hold_time_seconds}s, then
  reopened within #{@churn_max_reopen_gap_seconds}s of that close.
  Mirrors `trading_system`'s own `maybe_mark_prior_run_as_churn/2`
  (confirmed by reading that function directly), scoped by `symbol`
  instead of `strategy_target_id` — this app has no separate targets
  table, one target-pool member's `symbol` is the closest equivalent.

  A no-op if no such prior run exists, or if it's already flagged (an
  already-churned run isn't re-marked, and doesn't cascade — only the
  ONE immediately-prior run is ever checked, matching the source
  implementation's own `limit(1)`).
  """
  @spec maybe_mark_prior_run_as_churn(String.t(), SimRun.t()) :: :ok
  def maybe_mark_prior_run_as_churn(strategy_version_id, %SimRun{} = new_run) do
    cutoff = DateTime.add(DateTime.utc_now(), -@churn_max_reopen_gap_seconds, :second)

    prior_run =
      SimRun
      |> where([r], r.strategy_version_id == ^strategy_version_id)
      |> where([r], r.symbol == ^new_run.symbol)
      |> where([r], r.status == "closed")
      |> where([r], r.id != ^new_run.id)
      |> where([r], not r.is_churn)
      |> where([r], not is_nil(r.exit_at) and r.exit_at >= ^cutoff)
      |> where(
        [r],
        not is_nil(r.entry_at) and
          fragment("EXTRACT(EPOCH FROM (? - ?))", r.exit_at, r.entry_at) <
            @churn_max_hold_time_seconds
      )
      |> order_by([r], desc: r.exit_at)
      |> limit(1)
      |> Repo.one()

    if prior_run do
      {:ok, _run} = prior_run |> SimRun.churn_changeset() |> Repo.update()
    end

    :ok
  end

  @doc """
  Closes `run` with no entry ever having been filled — no `SimFill` row
  is created (there's nothing to record a fill for), just
  `SimRun.close_without_entry_changeset/2` flipping `status`/`exit_at`/
  `exit_reason`. The one real caller is
  `SimActivator.deactivate/1`'s handling of a monitor that was still
  flat when it was stopped — see that function's own doc for why
  `trading_live` has no equivalent case to mirror here.
  """
  @spec close_run_without_entry(SimRun.t(), String.t()) ::
          {:ok, SimRun.t()} | {:error, Ecto.Changeset.t()}
  def close_run_without_entry(%SimRun{} = run, exit_reason) do
    run
    |> SimRun.close_without_entry_changeset(%{
      exit_at: DateTime.utc_now(),
      exit_reason: exit_reason
    })
    |> Repo.update()
  end

  def list_open_sim_runs(%StrategyVersion{id: strategy_version_id}) do
    SimRun
    |> where([r], r.strategy_version_id == ^strategy_version_id and r.status == "open")
    |> Repo.all()
  end

  @doc """
  The open run that holds a position on one contract of a version (the
  latest entry if, against expectation, there are several), or `nil`.
  `ContractMonitor.init/1` reads it so a monitor restarted by its
  supervisor resumes the position it held instead of starting flat.
  """
  @spec open_entered_run_for_contract(
          String.t(),
          {String.t(), String.t(), Decimal.t(), String.t()}
        ) ::
          %SimRun{} | nil
  def open_entered_run_for_contract(strategy_version_id, {symbol, expiry, strike, right}) do
    SimRun
    |> where([r], r.strategy_version_id == ^strategy_version_id and r.status == "open")
    |> where([r], not is_nil(r.entry_at))
    |> where([r], r.symbol == ^symbol and r.expiry == ^expiry and r.strike == ^strike)
    |> where([r], r.right == ^right)
    |> order_by([r], desc: r.entry_at)
    |> limit(1)
    |> Repo.one()
  end

  @doc """
  The open multi-leg run that holds a position on `symbol` for a version
  (the latest entry if there are several), or `nil`. `ComboMonitor`
  reads it so a restarted monitor resumes the position it held.
  """
  @spec open_entered_combo_run(String.t(), String.t()) :: %SimRun{} | nil
  def open_entered_combo_run(strategy_version_id, symbol) do
    SimRun
    |> where([r], r.strategy_version_id == ^strategy_version_id and r.status == "open")
    |> where([r], not is_nil(r.entry_at) and not is_nil(r.structure) and r.symbol == ^symbol)
    |> order_by([r], desc: r.entry_at)
    |> limit(1)
    |> Repo.one()
  end

  @doc """
  Open runs with an entry made before `entered_before`, oldest first.
  `EodCloser` compares them with the runs its monitors hold to find
  positions no monitor holds.
  """
  @spec list_open_entered_runs(DateTime.t()) :: [%SimRun{}]
  def list_open_entered_runs(entered_before) do
    SimRun
    |> where([r], r.status == "open" and not is_nil(r.entry_at))
    |> where([r], r.entry_at < ^entered_before)
    |> order_by([r], asc: r.entry_at)
    |> Repo.all()
  end

  @doc "`true` when the run exists and is open (a deleted run is not)."
  @spec sim_run_open?(String.t()) :: boolean()
  def sim_run_open?(run_id) do
    SimRun |> where([r], r.id == ^run_id and r.status == "open") |> Repo.exists?()
  end

  @doc """
  Excludes closed runs from every score, gate and lifecycle decision,
  recording `reason` (one of `SimRun.excluded_reasons/0`). The runs stay
  in place and still show in run lists -- only scoring skips them.
  They are deliberately NOT counted as churn: `excluded_count` and
  `scored_runs_coverage` measure trading behaviour, and a data outage
  must not fail a version's churn gate.
  Returns `{:ok, count}`; `{:error, :invalid_reason}` for an unknown
  reason. Already-excluded runs keep their original reason.
  """
  @spec exclude_runs([String.t()], String.t()) ::
          {:ok, non_neg_integer()} | {:error, :invalid_reason}
  def exclude_runs(run_ids, reason) when is_list(run_ids) do
    if reason in SimRun.excluded_reasons() do
      {count, _} =
        SimRun
        |> where([r], r.id in ^run_ids and r.status == "closed" and is_nil(r.excluded_reason))
        |> Repo.update_all(set: [excluded_reason: reason, updated_at: DateTime.utc_now(:second)])

      {:ok, count}
    else
      {:error, :invalid_reason}
    end
  end

  @doc """
  The most recently closed `SimRun` for `version`/`symbol`, or `nil` if
  none exists — `StrategyVersionDetailLive`'s "last closed" summary for
  a member with no currently-open run. `nil` `exit_price`/`realized_pnl`
  (a run closed via `close_run_without_entry/2`, never filled) is a real
  outcome, not something this filters out — the caller decides how to
  render it.
  """
  @spec last_closed_sim_run(StrategyVersion.t(), String.t()) :: SimRun.t() | nil
  def last_closed_sim_run(%StrategyVersion{id: strategy_version_id}, symbol) do
    SimRun
    |> where(
      [r],
      r.strategy_version_id == ^strategy_version_id and r.symbol == ^symbol and
        r.status == "closed"
    )
    |> order_by([r], desc: r.exit_at)
    |> limit(1)
    |> preload(:sim_fills)
    |> Repo.one()
  end

  @doc """
  The most recently closed `SimRun` for `version`/`symbol` that actually
  held a position (`entry_at` set), or `nil`. Unlike
  `last_closed_sim_run/2`, a run closed by `close_run_without_entry/2`
  is skipped: the contract roll and every reactivation close the
  waiting run that way, and counting that as an exit armed the full
  re-entry cooldown on a version that never traded (drift-to-breadth
  v3's SPY leg sat out all of 2026-11-25 behind a 24 h cooldown started
  by the 13:00 roll). `ContractMonitor.seed_last_exit_at/2` reads this.
  """
  @spec last_exited_sim_run(StrategyVersion.t(), String.t()) :: SimRun.t() | nil
  def last_exited_sim_run(%StrategyVersion{id: strategy_version_id}, symbol) do
    SimRun
    |> where(
      [r],
      r.strategy_version_id == ^strategy_version_id and r.symbol == ^symbol and
        r.status == "closed" and not is_nil(r.entry_at)
    )
    |> order_by([r], desc: r.exit_at)
    |> limit(1)
    |> Repo.one()
  end

  @doc """
  Every `SimRun` across every strategy version, most-recently-opened
  first, optionally filtered to one `status` (`"open"` or `"closed"`) —
  the Runs page's data source. Preloads `strategy_version` (through to
  `strategy`) since every real use of this list needs to show which
  strategy/version a run belongs to, not just the run's own contract
  fields — and `:tags`, since the Runs page also renders per-run tag
  chips.
  """
  @spec list_sim_runs(String.t() | nil) :: [SimRun.t()]
  def list_sim_runs(status \\ nil) do
    SimRun
    |> maybe_filter_status(status)
    |> order_by([r], desc: r.inserted_at)
    |> preload([:tags, :sim_fills, :legs, strategy_version: :strategy])
    |> Repo.all()
  end

  @doc """
  Paginated `SimRun` listing for `/api/v1/runs` and the `list_sim_runs`
  MCP tool — same filtering/ordering/preloads as `list_sim_runs/1`, but
  bounded by `limit`/`offset` rather than returning every matching row
  unconditionally. `limit` is clamped to `@max_page_size` (100) so a
  caller can't force an unbounded query; `offset` defaults to `0`.
  Returns `{runs, total_count}` — `total_count` is the count of every
  matching row (ignoring `limit`/`offset`), so a caller can compute
  whether more pages remain without a second round trip.

  `strategy_version_id:` (optional) limits the page to one version's
  runs; a value that isn't a UUID matches nothing.
  """
  @spec list_sim_runs_page(String.t() | nil, keyword()) :: {[SimRun.t()], non_neg_integer()}
  def list_sim_runs_page(status \\ nil, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 20) |> clamp_page_size()
    offset = max(Keyword.get(opts, :offset, 0), 0)

    base_query =
      SimRun
      |> maybe_filter_status(status)
      |> maybe_filter_version(Keyword.get(opts, :strategy_version_id))

    total_count = base_query |> select([r], count(r.id)) |> Repo.one()

    runs =
      base_query
      |> order_by([r], desc: r.inserted_at)
      |> limit(^limit)
      |> offset(^offset)
      |> preload([:tags, :sim_fills, strategy_version: :strategy])
      |> Repo.all()

    {runs, total_count}
  end

  @runs_page_fields [
    :id,
    :strategy_version_id,
    :symbol,
    :expiry,
    :strike,
    :right,
    :multiplier,
    :direction,
    :structure,
    :status,
    :entry_at,
    :entry_price,
    :exit_at,
    :exit_price,
    :exit_reason,
    :realized_pnl,
    :realized_pnl_net,
    :inserted_at
  ]

  @doc """
  One page of runs for the `/runs` page, newest first: `{runs, total}`,
  where `total` counts every run matching `status` and `search`.

  Everything happens in the database, so a page costs the same however
  many runs exist. Until 2026-09-29 the page loaded every run (14,850,
  ~170 MB with snapshots and fills, 1.2 s) every 5 seconds per open tab
  and filtered in memory.

    * `search` matches like `TradingOptionsSimWeb.StrategySearch`: the
      strategy name (case-insensitive substring), or, for a query of 6+
      hex/dash characters, a fragment of the run, version or strategy id.
    * Only the columns the page shows are loaded, not the entry/exit
      snapshots or context. Fills are preloaded because
      `TradeCost.summary/2` needs them (fees, spread paid).
    * `per_page` is clamped to 1..100; `page` starts at 1.
  """
  @spec runs_page(keyword()) :: {[SimRun.t()], non_neg_integer()}
  def runs_page(opts \\ []) do
    per_page = opts |> Keyword.get(:per_page, 50) |> clamp_page_size()
    page = max(Keyword.get(opts, :page, 1), 1)

    base =
      from(r in SimRun,
        join: v in assoc(r, :strategy_version),
        join: s in assoc(v, :strategy),
        as: :strategy
      )
      |> maybe_filter_status(Keyword.get(opts, :status))
      |> maybe_search_runs(Keyword.get(opts, :search))

    total = base |> select([r], count(r.id)) |> Repo.one()

    runs =
      base
      |> order_by([r], desc: r.inserted_at, desc: r.id)
      |> limit(^per_page)
      |> offset(^((page - 1) * per_page))
      |> select([r], struct(r, ^@runs_page_fields))
      |> Repo.all()
      |> Repo.preload([:tags, :sim_fills, :legs, strategy_version: :strategy])

    {runs, total}
  end

  @uuid_fragment ~r/\A[0-9a-f-]{6,}\z/

  defp maybe_search_runs(query, search) do
    case search |> to_string() |> String.trim() |> String.downcase() do
      "" ->
        query

      q ->
        pattern = "%" <> escape_like(q) <> "%"

        if Regex.match?(@uuid_fragment, q) do
          where(
            query,
            [r, strategy: s],
            ilike(s.name, ^pattern) or ilike(type(r.id, :string), ^pattern) or
              ilike(type(r.strategy_version_id, :string), ^pattern) or
              ilike(type(s.id, :string), ^pattern)
          )
        else
          where(query, [strategy: s], ilike(s.name, ^pattern))
        end
    end
  end

  defp escape_like(q), do: String.replace(q, ~r/([\\%_])/, "\\\\\\1")

  defp maybe_filter_status(query, nil), do: query
  defp maybe_filter_status(query, status), do: where(query, [r], r.status == ^status)

  defp maybe_filter_version(query, nil), do: query

  defp maybe_filter_version(query, version_id) do
    case Ecto.UUID.cast(version_id) do
      {:ok, uuid} -> where(query, [r], r.strategy_version_id == ^uuid)
      :error -> where(query, false)
    end
  end

  @max_page_size 100

  defp clamp_page_size(limit) when is_integer(limit) and limit > 0,
    do: min(limit, @max_page_size)

  defp clamp_page_size(_limit), do: 20

  @doc """
  Every currently-active `StrategyVersion` (`activated_at` set,
  `deactivated_at` nil — see those fields' own doc for why this is a
  durable flag rather than derived from `SimRun` state), preloaded with
  `:strategy` and its own currently-open runs (via the `:sim_runs`
  association, `:where`-scoped in the preload query rather than a
  second `list_open_sim_runs/1` round trip per version) — the Active
  Strategies page's data source.

  Also excludes `lifecycle_stage == "retired"` — `downgrade_strategy_version/3`
  only flips `lifecycle_stage`, it does not itself deactivate, so a
  version retired without first being deactivated would otherwise still
  show here as "active" on the page an operator lands on first.

  **Not** "has an open `SimRun`" — a version stays in this list while
  flat (its last position closed via a rule-triggered exit, watching
  for the next entry) exactly as long as while it holds an open
  position; `sim_runs` is simply `[]` for a flat-but-active version.
  Confirmed live 2026-09-15 this distinction matters: under the old
  "has an open run" definition, a version that went flat right before
  an app restart had its monitor silently and permanently lost (nothing
  marked it "still active" for `SimReactivator` to find), even though
  the operator never deactivated it.
  """
  @spec list_active_strategy_versions() :: [StrategyVersion.t()]
  def list_active_strategy_versions do
    StrategyVersion
    |> where(
      [v],
      not is_nil(v.activated_at) and is_nil(v.deactivated_at) and
        v.lifecycle_stage != "retired"
    )
    |> preload([:strategy, :tags, sim_runs: ^from(r in SimRun, where: r.status == "open")])
    |> Repo.all()
  end

  @doc """
  A `MapSet` of every currently-active `StrategyVersion.id` (same
  `activated_at`/`deactivated_at` definition as
  `list_active_strategy_versions/0`) — the cheap, single-query
  membership check `StrategyVersionsLive`'s activate/deactivate button
  needs per row, without paying `list_active_strategy_versions/0`'s own
  full preload cost when only a yes/no per row is needed.
  """
  @spec active_strategy_version_ids() :: MapSet.t(String.t())
  def active_strategy_version_ids do
    StrategyVersion
    |> where([v], not is_nil(v.activated_at) and is_nil(v.deactivated_at))
    |> select([v], v.id)
    |> Repo.all()
    |> MapSet.new()
  end

  @doc """
  Open positions per version, as `%{strategy_version_id => count}`: open
  runs with an entry fill. A flat monitor's open run (no `entry_at`
  yet) is a monitor waiting to enter, not a position, so it isn't
  counted. Versions with none are absent. One grouped query for the
  whole Strategy Versions list.
  """
  @spec open_position_counts() :: %{String.t() => pos_integer()}
  def open_position_counts do
    SimRun
    |> where([r], r.status == "open" and not is_nil(r.entry_at))
    |> group_by([r], r.strategy_version_id)
    |> select([r], {r.strategy_version_id, count(r.id)})
    |> Repo.all()
    |> Map.new()
  end

  def list_sim_fills(%SimRun{id: sim_run_id}) do
    SimFill
    |> where([f], f.sim_run_id == ^sim_run_id)
    |> order_by([f], asc: f.filled_at)
    |> Repo.all()
  end

  @doc """
  Sums every fill's `commission` for `run` — `nil` (never coerced to
  zero) if `run` has no fills yet, or if any fill's own `commission` is
  `nil` (not yet estimated, or predates this feature) — mirrors
  `trading_system`'s own `total_run_commission/1` (confirmed by reading
  its `Trading.close_run/3` directly): understating a run's real cost by
  silently treating an unknown commission as free is worse than just
  saying "unknown." Uses `run.sim_fills` directly when already preloaded
  (e.g. `list_sim_runs/1`'s own `:sim_fills` preload, for a page showing
  many runs at once) rather than always issuing its own query.
  """
  @spec total_run_commission(SimRun.t()) :: Decimal.t() | nil
  def total_run_commission(%SimRun{sim_fills: %Ecto.Association.NotLoaded{}} = run) do
    total_run_commission(%{run | sim_fills: list_sim_fills(run)})
  end

  def total_run_commission(%SimRun{} = run) do
    run.sim_fills
    |> case do
      [] ->
        nil

      fills ->
        if Enum.any?(fills, &is_nil(&1.commission)) do
          nil
        else
          Enum.reduce(fills, Decimal.new(0), &Decimal.add(&2, &1.commission))
        end
    end
  end

  @doc """
  Every closed `SimRun` for `version`, grouped by
  `context["regime_label"]` (see the `add_context_to_sim_runs`
  migration's own comment — `"regime_label"` is one of `context`'s
  first, exploratory keys, not yet a real column). A run with no
  `regime_label` (never captured, or `trading_signal` was unreachable at
  entry — see `ContractMonitor.entry_context/1`'s own doc) groups under
  the literal string `"uncategorized"`, a real, visible bucket key
  rather than a silently-dropped row — mirrors
  `TradingLive.PerformanceMetrics.expectancy_by_regime/1`'s identical
  choice (confirmed by reading that function directly).

  Grouping happens in Elixir after a full fetch, not a SQL `GROUP BY` —
  same choice `trading_live`'s own regime rollup makes at comparable
  data volumes (an unindexed JSON key isn't worth a `GROUP BY` until
  `regime_label` is promoted to its own column, per the migration's own
  note on when that's worth doing).
  """
  @spec closed_runs_by_regime(StrategyVersion.t()) :: %{String.t() => [SimRun.t()]}
  def closed_runs_by_regime(%StrategyVersion{id: strategy_version_id}) do
    SimRun
    |> where([r], r.strategy_version_id == ^strategy_version_id and r.status == "closed")
    |> where([r], is_nil(r.excluded_reason))
    |> entered()
    |> Repo.all()
    |> Enum.group_by(&(&1.context["regime_label"] || "uncategorized"))
  end

  @doc """
  The `limit` most recent `SimFill`s across every `SimRun` belonging to
  `version`, most-recent-first, preloaded with `:sim_run` — a "recent
  fills" panel's data source (`StrategyVersionDetailLive`), showing
  every entry/exit fill for the version regardless of which target-pool
  member/contract it belongs to, not just whichever one the operator
  happens to be looking at. `SimFill` has no direct
  `strategy_version_id` of its own (it belongs to a `SimRun`, which
  belongs to the version), hence the join rather than a plain `where`.
  """
  @spec list_recent_fills_for_version(StrategyVersion.t(), pos_integer()) :: [SimFill.t()]
  def list_recent_fills_for_version(%StrategyVersion{id: strategy_version_id}, limit \\ 15) do
    SimFill
    |> join(:inner, [f], r in SimRun, on: f.sim_run_id == r.id)
    |> where([f, r], r.strategy_version_id == ^strategy_version_id)
    |> order_by([f], desc: f.filled_at)
    |> limit(^limit)
    |> preload([f, r], sim_run: {r, :legs})
    |> Repo.all()
  end

  @doc """
  Total count of every `SimFill` across every `SimRun` belonging to
  `version` — pairs with `list_recent_fills_for_version/2`'s own
  `limit`-bounded list so the Recent Fills panel can show "N of TOTAL"
  rather than leaving the operator unable to tell whether the 15 shown
  are everything or just the most recent slice of a much longer history.
  """
  @spec count_fills_for_version(StrategyVersion.t()) :: non_neg_integer()
  def count_fills_for_version(%StrategyVersion{id: strategy_version_id}) do
    SimFill
    |> join(:inner, [f], r in SimRun, on: f.sim_run_id == r.id)
    |> where([f, r], r.strategy_version_id == ^strategy_version_id)
    |> select([f], count(f.id))
    |> Repo.one()
  end

  # --- Candidate metrics (Candidates page) -----------------------------------
  #
  # v1 of trading_system's own Trading.full_universe_version_metrics/2 +
  # CandidateGates, scaled to this app's much smaller data volume and
  # data model — see CandidateGates's own moduledoc for the full mapping
  # from trading_system's nine gates to this app's equivalents, and
  # Sim.compute_risk_at_entry/3's own doc for why expectancy_r here is a
  # real R-multiple (entry-premium-at-risk denominator) rather than a
  # placeholder.

  @candidate_lifecycle_stages ~w(discovery quarantine)

  # The ONE definition of a run's R in this app: realized_pnl_net over
  # premium at risk (compute_risk_at_entry/3). Every R aggregate --
  # expectancy_r, scored_total_r, daily R, the regime buckets -- reads it
  # from here, so they cannot drift onto different formulas.
  defmacrop r_multiple(r) do
    quote do
      fragment("? / ?", unquote(r).realized_pnl_net, unquote(r).risk_at_entry)
    end
  end

  # Closed runs that HAVE an R: a net P&L, a non-zero risk_at_entry (a
  # run closed via close_run_without_entry/2 has neither) and both ends
  # of the trade. Churn and exclusion are NOT filtered here --
  # expectancy_by_regime/1's all_trades view needs them.
  defp with_r(query) do
    query
    |> where([r], r.status == "closed")
    |> where([r], not is_nil(r.realized_pnl_net))
    |> where([r], not is_nil(r.risk_at_entry) and r.risk_at_entry != 0)
    |> where([r], not is_nil(r.entry_at) and not is_nil(r.exit_at))
  end

  # The scored population: with_r/1 minus churn and excluded runs. This
  # is what n_closes / scored_runs / scored_total_r / expectancy_r count.
  defp scored(query),
    do: query |> with_r() |> where([r], not r.is_churn and is_nil(r.excluded_reason))

  @doc """
  One metrics row per non-deleted `discovery`/`quarantine`-stage
  `StrategyVersion` — everything `CandidateGates.evaluate/2` and
  `CandidatesLive` need, computed fresh from live `SimRun`/`SimFill`
  data on every call (deliberately NOT a `PerformanceSnapshot` read —
  that table is a once-daily historical rollup; a candidate-triage page
  needs current state). Mirrors `trading_system`'s own
  `full_universe_version_metrics/2` (confirmed by reading that function
  directly): one grouped SQL query for the statistical core
  (n/expectancy_r/lcb95/ucb95/realized_pnl, `is_churn`-excluded), then a
  handful of narrower per-version-id queries joined together in Elixir.

  No `limit`/`offset` — this app's version count is nowhere near
  `trading_system`'s ~900+, so returning the whole discovery+quarantine
  population in one call (matching that page's own `@fetch_limit: 5000`
  "just fetch everything" approach at its scale) needs no pagination
  here either.

  `stages` defaults to the candidate stages. Pass other lifecycle stages
  (e.g. `["test_portfolio"]`) to keep evaluating versions on the same
  metrics and `CandidateGates` after promotion, since they keep paper
  trading there. The row shape is the same for every stage.
  """
  @spec full_universe_version_metrics([String.t()]) :: [map()]
  def full_universe_version_metrics(stages \\ @candidate_lifecycle_stages) do
    versions =
      StrategyVersion
      |> where([v], is_nil(v.deleted_at))
      |> where([v], v.lifecycle_stage in ^stages)
      |> preload([:strategy, :tags, :target_pool])
      |> Repo.all()

    version_metrics_rows(versions)
  end

  @doc """
  The `full_universe_version_metrics/1` row for one version, whatever its
  lifecycle stage, so the version detail page can show its gates without
  computing every other version's row. `nil` for a deleted version.
  """
  @spec version_metrics(Ecto.UUID.t()) :: map() | nil
  def version_metrics(version_id) do
    StrategyVersion
    |> where([v], v.id == ^version_id and is_nil(v.deleted_at))
    |> preload([:strategy, :tags, :target_pool])
    |> Repo.all()
    |> version_metrics_rows()
    |> List.first()
  end

  defp version_metrics_rows(versions) do
    version_ids = Enum.map(versions, & &1.id)
    stats_by_id = expectancy_r_stats_by_version(version_ids)
    commission_by_id = avg_commission_by_version(version_ids)
    exit_histogram_by_id = exit_reason_histogram_by_version(version_ids)
    session_by_id = session_stats_by_version(version_ids)
    cost_by_id = session_cost_stats_by_version(version_ids)
    computed_through = DateTime.utc_now()
    last_traded_by_id = last_traded_on_by_version(version_ids)
    excluded_by_id = excluded_run_stats_by_version(version_ids)

    Enum.map(versions, fn version ->
      stats =
        Map.get(stats_by_id, version.id, %{
          n_closes: 0,
          expectancy_r: nil,
          lcb95: nil,
          sd_r: nil,
          realized_pnl: nil,
          realized_pnl_gross: nil,
          capital_hours: nil,
          avg_hold_seconds: nil,
          scored_total_r: nil,
          first_traded_on: nil,
          final_score: nil
        })

      excluded = Map.get(excluded_by_id, version.id, %{count: 0, pnl: Decimal.new(0)})
      avg_commission = Map.get(commission_by_id, version.id)

      session =
        Map.get(session_by_id, version.id, %{
          n_sessions: 0,
          mean_daily_r: nil,
          sd_daily_r: nil
        })

      cost =
        Map.get(cost_by_id, version.id, %{
          mean_daily_r_mid: nil,
          sd_daily_r_mid: nil,
          mean_daily_r_touch: nil,
          sd_daily_r_touch: nil,
          cost_share: nil,
          quote_fill_share: nil
        })

      %{
        strategy_version_id: version.id,
        strategy_id: version.strategy_id,
        strategy_name: version.strategy.name,
        version: version.version,
        lifecycle_stage: version.lifecycle_stage,
        direction: version.direction,
        rules: version.rules,
        rating: version.rating,
        tags: version.tags,
        target_pool_id: version.target_pool_id,
        target_pool_name: version.target_pool && version.target_pool.name,
        quarantine_trading_days: version.quarantine_trading_days || 0,
        # Population — what was counted. These four are constant per row
        # and are the reason the contract exists: a consumer joining
        # these rows to trading_system's must be able to see, from the
        # payload alone, that the two expectancy_r columns are not the
        # same quantity. See 0_SPEC.md.
        basis: "net",
        churn: "excluded",
        r_denominator: r_denominator(version),
        capital_basis: r_denominator(version),
        n_closes: stats.n_closes,
        excluded_count: excluded.count,
        excluded_pnl: excluded.pnl,
        first_traded_on: stats.first_traded_on,
        last_traded_on: Map.get(last_traded_by_id, version.id),

        # Per-trade statistics
        expectancy_r: stats.expectancy_r,
        sd_r: stats.sd_r,
        total_r: total_r(stats.n_closes, stats.expectancy_r),

        # Per-session statistics
        n_sessions: session.n_sessions,
        mean_daily_r: session.mean_daily_r,
        sd_daily_r: session.sd_daily_r,
        # This app's addition (2026-10-22, from trading_live's review):
        # the same per-session grain on two more cost bases, as (mean, sd)
        # sufficient statistics like the net pair above. _mid is before
        # costs (mid-to-mid), _touch pays the full half-spread on every
        # fill plus commission. cost_share is the share of mid-to-mid R
        # the simulated costs take; quote_fill_share is how much of the
        # evidence had a real quote. See session_cost_stats_by_version/1.
        mean_daily_r_mid: cost.mean_daily_r_mid,
        sd_daily_r_mid: cost.sd_daily_r_mid,
        mean_daily_r_touch: cost.mean_daily_r_touch,
        sd_daily_r_touch: cost.sd_daily_r_touch,
        cost_share: cost.cost_share,
        quote_fill_share: cost.quote_fill_share,

        # Money
        realized_pnl: stats.realized_pnl,
        realized_pnl_gross: stats.realized_pnl_gross,
        # This app's additions: return on premium in plain units, not R,
        # so a reader doesn't have to know R's denominator here. Named
        # for their basis so neither can be mistaken for an equities
        # field (0_SPEC.md rule 3).
        return_on_premium_pct: return_on_premium_pct(stats.expectancy_r),
        pnl_bps_h: pnl_bps_per_hour(stats.realized_pnl, stats.capital_hours),

        # Cost. "measured" rather than "estimated": unlike
        # trading_system's notional-slippage fallback, required_r here
        # derives from REAL per-fill commissions (avg_commission_by_version/1).
        # The label is what makes that advantage legible to a consumer
        # comparing the two apps.
        avg_commission: avg_commission,
        required_r: required_r(avg_commission),
        cost_basis: "measured",
        cost_margin: cost_margin(stats.expectancy_r, avg_commission, stats.n_closes),

        # Capital
        capital_hours: stats.capital_hours,
        avg_hold_seconds: stats.avg_hold_seconds,
        scored_runs: stats.n_closes,
        scored_runs_coverage: scored_runs_coverage(stats.n_closes, excluded.count),
        scored_total_r: stats.scored_total_r,
        scored_expectancy_r: stats.expectancy_r,
        final_score: stats.final_score,
        final_score_scale: @final_score_scale,

        # Gates
        exit_reason_histogram: Map.get(exit_histogram_by_id, version.id, %{}),

        # Envelope (0_SPEC.md rule 4) -- lets a consumer tell a stale
        # pull from a real change.
        schema_version: @metrics_schema_version,
        computed_through: computed_through,

        # Derived. All four are divisions of fields already in this row;
        # shipped from one place rather than letting four consumers each
        # implement them. sr_annual is a Sharpe in R UNITS, not an
        # account Sharpe -- it equals the account Sharpe only where risk
        # per trade is a constant fraction of equity and positions do
        # not overlap. It is a signal-quality measure.
        sr_trade: ratio(stats.expectancy_r, stats.sd_r),
        t_trade: t_trade(stats.expectancy_r, stats.sd_r, stats.n_closes),
        sr_session: ratio(session.mean_daily_r, session.sd_daily_r),
        sr_annual: sr_annual(session.mean_daily_r, session.sd_daily_r),

        # Bounds. ucb95/ucb90 are deliberately NOT here (0_SPEC.md):
        # both are pure derivations of (expectancy_r, sd_r, n_closes),
        # all three of which are in this row, and no consumer of a
        # metrics payload reads an upper bound. The retirement criterion
        # that does (ucb90 < 0) runs off its own query and is untouched.
        lcb95: stats.lcb95
      }
    end)
  end

  @doc """
  Per-version expectancy in R, bucketed by the regime label stamped at
  entry (`context["regime_label"]`, e.g. `"calm|up"`). Mirrors
  trading_system's `Trading.expectancy_by_regime/1` so both apps report
  regime buckets the same way.

  Options: `version_id:` (one version) or `stage:` (a
  `StrategyVersion.lifecycle_stages/0` value, used only without
  `version_id`). A blank value counts as not given.
  With neither, every non-deleted version with at least one closed run.
  Returns `{:ok, rows}`, `{:error, :not_found}` or
  `{:error, :invalid_stage}`.

  Each row has `buckets` (sorted by `n`, largest first) and a `total`.
  A run with no label goes in `"uncategorized"`, never dropped. Each
  bucket's top-level stats use the SAME scored population and R as
  `full_universe_version_metrics/0` (`scored/1`, `r_multiple/1`: net of
  measured costs, premium-at-risk denominator, churn and excluded runs
  out), so a version's buckets sum to its `scored_runs` and
  `scored_total_r`, and `total` equals them. `all_trades` nests the same
  stats over every closed run with an R, churn and excluded included.

  Stats: `n` (never nil), `n_sessions` (distinct UTC exit dates, the
  metrics' session grain), `total_r`, `expectancy_r`, `sd_r`, `lcb90`,
  `realized_pnl_net`, `win_rate` (net P&L > 0). `expectancy_r`, `sd_r`
  and `lcb90` are nil below n = 2. `lcb90` is a ONE-SIDED 90% bound
  (`TradingCore.Stats.lower_bound/4` at `:p90`, z = 1.2816), so it is
  not comparable with the metrics' `lcb95`.

  Grouped in SQL. No index: the all-versions query is one sequential
  scan of sim_runs (~157 ms over 26k runs on 2026-10-07), and the
  one-version query uses the existing strategy_version_id index.
  """
  @spec expectancy_by_regime(keyword()) ::
          {:ok, [map()]} | {:error, :not_found | :invalid_stage}
  def expectancy_by_regime(opts \\ []) do
    with {:ok, versions} <- regime_versions(opts) do
      ids = Enum.map(versions, & &1.id)

      scored_buckets = regime_stats(ids, :scored, :regime)
      all_buckets = regime_stats(ids, :all, :regime)
      scored_totals = regime_stats(ids, :scored, :total)
      all_totals = regime_stats(ids, :all, :total)

      rows =
        Enum.map(versions, fn v ->
          labels =
            Map.get(all_buckets, v.id, %{})
            |> Map.keys()
            |> Enum.concat(Map.get(scored_buckets, v.id, %{}) |> Map.keys())
            |> Enum.uniq()

          buckets =
            labels
            |> Enum.map(fn label ->
              regime_bucket(
                get_in(scored_buckets, [v.id, label]),
                get_in(all_buckets, [v.id, label])
              )
              |> Map.put(:regime_label, label)
            end)
            |> Enum.sort_by(&{-&1.n, &1.regime_label})

          %{
            strategy_version_id: v.id,
            strategy_name: v.strategy.name,
            lifecycle_stage: v.lifecycle_stage,
            direction: v.direction,
            r_denominator: r_denominator(v),
            target_pool_name: v.target_pool && v.target_pool.name,
            buckets: buckets,
            total:
              regime_bucket(
                get_in(scored_totals, [v.id, :total]),
                get_in(all_totals, [v.id, :total])
              )
          }
        end)

      {:ok, rows}
    end
  end

  defp regime_versions(opts) do
    base =
      StrategyVersion |> where([v], is_nil(v.deleted_at)) |> preload([:strategy, :target_pool])

    case {blank_to_nil(opts[:version_id]), blank_to_nil(opts[:stage])} do
      {id, _stage} when is_binary(id) ->
        with {:ok, uuid} <- Ecto.UUID.cast(id),
             %StrategyVersion{} = v <- base |> where([v], v.id == ^uuid) |> Repo.one() do
          {:ok, [v]}
        else
          _ -> {:error, :not_found}
        end

      {nil, stage} when is_nil(stage) or is_binary(stage) ->
        if stage && stage not in StrategyVersion.lifecycle_stages(),
          do: {:error, :invalid_stage},
          else: {:ok, versions_with_closed_runs(base, stage)}

      _ ->
        {:error, :invalid_stage}
    end
  end

  defp versions_with_closed_runs(base, stage) do
    closed = from(r in SimRun, where: r.status == "closed", select: r.strategy_version_id)

    base
    |> where([v], v.id in subquery(closed))
    |> then(fn q -> if stage, do: where(q, [v], v.lifecycle_stage == ^stage), else: q end)
    |> order_by([v], asc: v.inserted_at)
    |> Repo.all()
  end

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  # %{version_id => %{regime_label | :total => stats}} for one population
  # (:scored | :all) and grain (:regime | :total), in one grouped query.
  defp regime_stats([], _population, _grain), do: %{}

  defp regime_stats(version_ids, population, grain) do
    query =
      SimRun
      |> where([r], r.strategy_version_id in ^version_ids)
      |> then(if population == :scored, do: &scored/1, else: &with_r/1)

    query =
      case grain do
        :regime ->
          query
          |> group_by([r], [
            r.strategy_version_id,
            fragment("COALESCE(?->>'regime_label', 'uncategorized')", r.context)
          ])
          |> select([r], %{
            strategy_version_id: r.strategy_version_id,
            key: fragment("COALESCE(?->>'regime_label', 'uncategorized')", r.context)
          })

        :total ->
          query
          |> group_by([r], r.strategy_version_id)
          |> select([r], %{strategy_version_id: r.strategy_version_id, key: "total"})
      end

    query
    |> select_merge([r], %{
      n: count(r.id),
      n_sessions: fragment("COUNT(DISTINCT (? AT TIME ZONE 'UTC')::date)", r.exit_at),
      total_r: sum(r_multiple(r)),
      mean: avg(r_multiple(r)),
      stddev: fragment("stddev_samp(?)", r_multiple(r)),
      realized_pnl_net: sum(r.realized_pnl_net),
      wins: filter(count(r.id), r.realized_pnl_net > 0)
    })
    |> Repo.all()
    |> Enum.reduce(%{}, fn row, acc ->
      key = if grain == :total, do: :total, else: row.key
      put_in(acc, [Access.key(row.strategy_version_id, %{}), key], regime_bucket_stats(row))
    end)
  end

  defp regime_bucket_stats(row) do
    {mean, sd, lcb} =
      if row.n >= 2 do
        sd = row.stddev || Decimal.new(0)
        lcb = TradingCore.Stats.lower_bound(row.mean, sd, row.n, :p90)
        {row.mean, row.stddev, lcb}
      else
        {nil, nil, nil}
      end

    %{
      n: row.n,
      n_sessions: row.n_sessions,
      total_r: row.total_r,
      expectancy_r: mean,
      sd_r: sd,
      lcb90: lcb,
      realized_pnl_net: row.realized_pnl_net,
      win_rate: row.wins / row.n
    }
  end

  @doc """
  The regime-edge test (`TradingOptionsSim.RegimeEdge`) for each of
  `version_ids`, over each version's whole life. Computed on demand,
  never stored: the numbers move daily.

  Population and R are the metrics' own (`scored/1`, `r_multiple/1`):
  net P&L over premium at risk, churn and excluded runs out. A session
  is the UTC ENTRY date (trading_system's grain for this test; the
  regime label is also stamped at entry).

  Returns `%{version_id => %{version_id, has_edge, label_basis: "entry",
  r_basis: "net", window: %{start, end}, overall, k, edges, buckets}}`.
  `overall` is the same per-session statistic over every regime. A
  version with no scored runs is absent.
  """
  @spec regime_edge([String.t()]) :: %{String.t() => map()}
  def regime_edge([]), do: %{}

  def regime_edge(version_ids) do
    SimRun
    |> where([r], r.strategy_version_id in ^version_ids)
    |> scored()
    |> group_by([r], [
      r.strategy_version_id,
      fragment("COALESCE(?->>'regime_label', 'uncategorized')", r.context),
      fragment("(? AT TIME ZONE 'UTC')::date", r.entry_at)
    ])
    |> select([r], %{
      strategy_version_id: r.strategy_version_id,
      regime_label: fragment("COALESCE(?->>'regime_label', 'uncategorized')", r.context),
      day: fragment("(? AT TIME ZONE 'UTC')::date", r.entry_at),
      n: count(r.id),
      mean_r: avg(r_multiple(r))
    })
    |> Repo.all()
    |> Enum.group_by(& &1.strategy_version_id)
    |> Map.new(fn {version_id, rows} -> {version_id, regime_edge_row(version_id, rows)} end)
  end

  defp regime_edge_row(version_id, rows) do
    result =
      rows
      |> Enum.group_by(& &1.regime_label)
      |> Enum.map(fn {label, days} -> session_stats(days) |> Map.put(:regime_label, label) end)
      |> RegimeEdge.evaluate()

    overall =
      rows
      |> Enum.group_by(& &1.day)
      |> Enum.map(fn {_day, rs} ->
        n = rs |> Enum.map(& &1.n) |> Enum.sum()
        %{n: n, mean_r: Enum.reduce(rs, 0.0, &(&2 + to_float(&1.mean_r) * &1.n)) / n}
      end)
      |> session_stats()

    days = Enum.map(rows, & &1.day)

    %{
      version_id: version_id,
      has_edge: result.has_edge,
      label_basis: "entry",
      r_basis: "net",
      window: %{start: Enum.min(days, Date), end: Enum.max(days, Date)},
      overall: overall,
      k: result.k,
      z: result.z,
      edges: result.edges,
      buckets: result.buckets,
      all_buckets: result.all_buckets
    }
  end

  @doc "The ids among `version_ids` with a regime edge (see `regime_edge/1`)."
  @spec regime_edge_version_ids([String.t()]) :: MapSet.t(String.t())
  def regime_edge_version_ids(version_ids) do
    version_ids
    |> regime_edge()
    |> Enum.filter(fn {_id, r} -> r.has_edge end)
    |> MapSet.new(fn {id, _r} -> id end)
  end

  # Per-session rows (`%{n, mean_r}`) -> closes, sessions, and the mean
  # and sample sd of the session means.
  defp session_stats(days) do
    means = Enum.map(days, &to_float(&1.mean_r))
    s = length(means)
    mean = Enum.sum(means) / s

    sd =
      if s >= 2,
        do: :math.sqrt(Enum.reduce(means, 0.0, &(&2 + (&1 - mean) ** 2)) / (s - 1)),
        else: nil

    %{
      n_closes: days |> Enum.map(& &1.n) |> Enum.sum(),
      n_sessions: s,
      mean_session_r: mean,
      sd_session_r: sd
    }
  end

  @empty_regime_stats %{
    n: 0,
    n_sessions: 0,
    total_r: nil,
    expectancy_r: nil,
    sd_r: nil,
    lcb90: nil,
    realized_pnl_net: nil,
    win_rate: nil
  }

  # A label can hold only churned/excluded runs, so the scored side may
  # be empty while all_trades isn't.
  defp regime_bucket(scored, all) do
    Map.put(scored || @empty_regime_stats, :all_trades, all || @empty_regime_stats)
  end

  # n/expectancy_r/lcb95/ucb95/realized_pnl/capital_hours/total_net_r/
  # final_score/avg_hold_seconds, grouped by strategy_version_id —
  # excludes is_churn runs and any run missing risk_at_entry (a run
  # closed via close_run_without_entry/2 never received an entry fill,
  # so it has no risk_at_entry, no entry_price, nothing to divide by;
  # same "closed but never traded" case this app already models
  # elsewhere).
  #
  # `handoff_prompts/perf_contract/0_SPEC.md` is the authority on every
  # field name, unit and population here — do not re-derive a definition
  # in this file. An earlier version of this comment asserted that these
  # names "match trading_system's own equivalent ... so an operator sees
  # one vocabulary," and that claim is what allowed two silent drifts:
  #
  #   * final_score was this app's raw total_r/capital_hours while
  #     trading_system scaled the same ratio by 1_000_000 — a factor of
  #     10^6 under one name. Both now apply @final_score_scale and ship
  #     it as a field.
  #   * capital_hours uses risk_at_entry (premium at risk) here and
  #     entry notional there. That difference is real and permanent —
  #     options have no stop-distance denominator to borrow — so it is
  #     LABELLED via capital_basis rather than reconciled.
  #
  # The same applies to R itself: compute_risk_at_entry/3 is the full
  # premium, where the equities apps use |entry - stop| * qty. Hence
  # r_denominator on every row.
  #
  # capital_hours/total_net_r/avg_hold_seconds are computed from this
  # SAME query/population as expectancy_r — one grouped SQL call —
  # deliberately, so final_score's numerator and denominator can never
  # drift onto different run populations the way summing them in two
  # separate passes would risk. risk_at_entry itself is this app's one,
  # already-settled "capital consumed" figure (premium-at-risk — see
  # compute_risk_at_entry/3's own doc), so unlike trading_system's
  # options-notional ambiguity there is no second convention to pick
  # here.
  defp expectancy_r_stats_by_version(version_ids) do
    SimRun
    |> where([r], r.strategy_version_id in ^version_ids)
    |> scored()
    |> group_by([r], r.strategy_version_id)
    |> select([r], %{
      strategy_version_id: r.strategy_version_id,
      n: count(r.id),
      mean: avg(r_multiple(r)),
      stddev: fragment("stddev_samp(?)", r_multiple(r)),
      realized_pnl: sum(r.realized_pnl_net),
      scored_total_r: sum(r_multiple(r)),
      capital_hours:
        sum(
          fragment(
            "? * EXTRACT(EPOCH FROM (? - ?)) / 3600",
            r.risk_at_entry,
            r.exit_at,
            r.entry_at
          )
        ),
      avg_hold_seconds: avg(fragment("EXTRACT(EPOCH FROM (? - ?))", r.exit_at, r.entry_at)),
      realized_pnl_gross: sum(r.realized_pnl),
      first_traded_on: min(fragment("(? AT TIME ZONE 'UTC')::date", r.exit_at))
    })
    |> Repo.all()
    |> Map.new(fn row ->
      stats =
        if row.n >= 2 and row.mean do
          stddev = row.stddev || Decimal.new(0)
          {lcb, _ucb} = TradingCore.Stats.bounds(row.mean, stddev, row.n, :p95)

          %{
            expectancy_r: row.mean,
            sd_r: row.stddev,
            lcb95: lcb && Decimal.to_float(lcb)
          }
        else
          # sd_r is nil below 2 closes for the same reason lcb95 is:
          # stddev_samp of one observation is undefined, and a bound
          # built on it would be a fabricated number.
          %{expectancy_r: row.mean, sd_r: nil, lcb95: nil}
        end

      stats =
        Map.merge(stats, %{
          n_closes: row.n,
          realized_pnl: row.realized_pnl,
          realized_pnl_gross: row.realized_pnl_gross,
          capital_hours: row.capital_hours,
          avg_hold_seconds: row.avg_hold_seconds,
          scored_total_r: row.scored_total_r,
          first_traded_on: row.first_traded_on,
          final_score: final_score(row.scored_total_r, row.capital_hours)
        })

      {row.strategy_version_id, stats}
    end)
  end

  # Per-session statistics (0_SPEC.md "The two grains"). Intraday trades
  # on one session share a regime and a gap, so per-trade standard
  # errors are overstated; aggregating to the session handles that by
  # construction, with no intraclass-correlation constant to assume.
  #
  # The population is deliberately IDENTICAL to
  # expectancy_r_stats_by_version/1's — closed, not churn, non-nil
  # realized_pnl_net, non-nil non-zero risk_at_entry, non-nil
  # entry_at/exit_at. That is what makes the spec's
  # `sum(daily_r) == total_r` identity hold, and it extends to a third
  # pair the same one-population discipline that already keeps
  # final_score's numerator and denominator from drifting apart.
  #
  # The grain is the UTC CALENDAR DATE of exit_at — the date a close
  # settled on, matching trading_system's strategy_run_daily
  # .trading_date convention. Matching it deliberately is worth more
  # than being cleverer than it in one app.
  #
  # There is no daily rollup TABLE here on purpose: performance_snapshots
  # is an append-only whole-history recompute with no per-date grain and
  # no R fields, so it cannot serve this. A subquery is enough until
  # there is a measured query-cost reason it is not.
  defp session_stats_by_version(version_ids) do
    daily =
      SimRun
      |> where([r], r.strategy_version_id in ^version_ids)
      |> scored()
      |> group_by([r], [
        r.strategy_version_id,
        fragment("(? AT TIME ZONE 'UTC')::date", r.exit_at)
      ])
      |> select([r], %{
        strategy_version_id: r.strategy_version_id,
        d: fragment("(? AT TIME ZONE 'UTC')::date", r.exit_at),
        daily_r: sum(r_multiple(r))
      })

    from(x in subquery(daily),
      group_by: x.strategy_version_id,
      select: %{
        strategy_version_id: x.strategy_version_id,
        n_sessions: count(x.d),
        mean_daily_r: avg(x.daily_r),
        sd_daily_r: fragment("stddev_samp(?)", x.daily_r)
      }
    )
    |> Repo.all()
    |> Map.new(fn row ->
      # sd_daily_r is nil below 2 sessions, matching the n >= 2 guard
      # expectancy_r_stats_by_version/1 already applies to lcb95.
      sd = if row.n_sessions >= 2, do: row.sd_daily_r, else: nil

      {row.strategy_version_id,
       %{n_sessions: row.n_sessions, mean_daily_r: row.mean_daily_r, sd_daily_r: sd}}
    end)
  end

  # --- Cost bases (this app's addition to 0_SPEC.md's per-session grain) ---
  #
  # The published R (`r_multiple/1`) is NET: fills already give up the
  # spread (a worked fill crosses `worked_spread_fraction` of it, a forced
  # exit the full half-spread) and realized_pnl_net takes out commission.
  # Asking "is there an edge before costs?" needs the trade measured
  # mid-to-mid, and "does it survive a pessimistic fill?" needs every fill
  # at the touch. Both are rebuilt per run from what each SimFill already
  # recorded, over the SAME scored population as the net R:
  #
  #   r_mid   = (realized_pnl + slippage) / risk_at_entry
  #   r_touch = (realized_pnl + slippage - half_spread - commission) / risk_at_entry
  #
  # slippage is sum(fill_slippage * qty) * multiplier -- fill_slippage is
  # the per-share distance from the quote mid, always against the trade --
  # and half_spread is sum((fill_ask - fill_bid) / 2 * qty) * multiplier.
  # A fill with no quote (fill_basis "model_price") has neither, so it
  # counts as mid in both; quote_fill_share says how much of a version's
  # evidence that covers.
  defp run_cost_r(version_ids) do
    fill_costs =
      from f in SimFill,
        group_by: f.sim_run_id,
        select: %{
          sim_run_id: f.sim_run_id,
          slippage:
            sum(
              fragment(
                "COALESCE(NULLIF(?->>'fill_slippage', '')::numeric, 0) * ?",
                f.pricing_snapshot,
                f.quantity
              )
            ),
          half_spread:
            sum(
              fragment(
                "COALESCE((NULLIF(?->>'fill_ask', '')::numeric - NULLIF(?->>'fill_bid', '')::numeric) / 2, 0) * ?",
                f.pricing_snapshot,
                f.pricing_snapshot,
                f.quantity
              )
            ),
          commission: sum(coalesce(f.commission, 0)),
          fills: count(f.id),
          quote_fills:
            fragment("COUNT(*) FILTER (WHERE ?->>'fill_basis' = 'quote')", f.pricing_snapshot)
        }

    SimRun
    |> where([r], r.strategy_version_id in ^version_ids)
    |> scored()
    |> join(:left, [r], c in subquery(fill_costs), on: c.sim_run_id == r.id)
    |> select([r, c], %{
      strategy_version_id: r.strategy_version_id,
      d: fragment("(? AT TIME ZONE 'UTC')::date", r.exit_at),
      r_net: r_multiple(r),
      r_mid:
        fragment(
          "(COALESCE(?, ?) + COALESCE(?, 0) * ?) / ?",
          r.realized_pnl,
          r.realized_pnl_net,
          c.slippage,
          r.multiplier,
          r.risk_at_entry
        ),
      r_touch:
        fragment(
          "(COALESCE(?, ?) + (COALESCE(?, 0) - COALESCE(?, 0)) * ? - COALESCE(?, 0)) / ?",
          r.realized_pnl,
          r.realized_pnl_net,
          c.slippage,
          c.half_spread,
          r.multiplier,
          c.commission,
          r.risk_at_entry
        ),
      fills: coalesce(c.fills, 0),
      quote_fills: coalesce(c.quote_fills, 0)
    })
  end

  # Per-session sufficient statistics on the mid and touch bases, plus the
  # share of mid-to-mid R the costs consume. Same grain and date as
  # session_stats_by_version/1, so mean_daily_r and mean_daily_r_mid are
  # directly comparable.
  defp session_cost_stats_by_version(version_ids) do
    daily =
      from x in subquery(run_cost_r(version_ids)),
        group_by: [x.strategy_version_id, x.d],
        select: %{
          strategy_version_id: x.strategy_version_id,
          d: x.d,
          r_mid: sum(x.r_mid),
          r_touch: sum(x.r_touch),
          r_net: sum(x.r_net),
          fills: sum(x.fills),
          quote_fills: sum(x.quote_fills)
        }

    from(x in subquery(daily),
      group_by: x.strategy_version_id,
      select: %{
        strategy_version_id: x.strategy_version_id,
        n_sessions: count(x.d),
        mean_daily_r_mid: avg(x.r_mid),
        sd_daily_r_mid: fragment("stddev_samp(?)", x.r_mid),
        mean_daily_r_touch: avg(x.r_touch),
        sd_daily_r_touch: fragment("stddev_samp(?)", x.r_touch),
        total_r_mid: sum(x.r_mid),
        total_r_net: sum(x.r_net),
        fills: sum(x.fills),
        quote_fills: sum(x.quote_fills)
      }
    )
    |> Repo.all()
    |> Map.new(fn row ->
      two? = row.n_sessions >= 2

      {row.strategy_version_id,
       %{
         mean_daily_r_mid: float_or_nil(row.mean_daily_r_mid),
         sd_daily_r_mid: if(two?, do: float_or_nil(row.sd_daily_r_mid)),
         mean_daily_r_touch: float_or_nil(row.mean_daily_r_touch),
         sd_daily_r_touch: if(two?, do: float_or_nil(row.sd_daily_r_touch)),
         cost_share: cost_share(row.total_r_mid, row.total_r_net),
         quote_fill_share: ratio(float_or_nil(row.quote_fills), float_or_nil(row.fills))
       }}
    end)
  end

  # Share of the before-costs edge the costs take: 0.4 means costs ate 40%
  # of mid-to-mid R. Only meaningful when there was an edge to eat, so nil
  # unless total_r_mid > 0.
  defp cost_share(mid, net) do
    mid = float_or_nil(mid)
    net = float_or_nil(net)
    if is_float(mid) and is_float(net) and mid > 0, do: (mid - net) / mid
  end

  defp float_or_nil(nil), do: nil
  defp float_or_nil(x), do: to_float(x)

  @doc """
  The per-session evidence for one version, oldest first: one map per UTC
  exit date with `date`, `n` (closes), and that session's summed R on
  three bases -- `r_mid` (before costs, mid-to-mid), `r_net` (as
  simulated: worked fills plus commission, the published R) and
  `r_touch` (every fill at the touch, plus commission). Same scored
  population and grain as `full_universe_version_metrics/0`'s
  per-session fields, so the list's `r_net` sums to that row's `total_r`.
  Attached to `PromotionExport` so a promotion carries its own evidence.
  """
  @spec session_evidence(String.t()) :: [map()]
  def session_evidence(version_id) do
    from(x in subquery(run_cost_r([version_id])),
      group_by: x.d,
      order_by: x.d,
      select: %{
        date: x.d,
        n: count(x.d),
        r_mid: sum(x.r_mid),
        r_net: sum(x.r_net),
        r_touch: sum(x.r_touch)
      }
    )
    |> Repo.all()
    |> Enum.map(fn row ->
      %{
        row
        | r_mid: float_or_nil(row.r_mid),
          r_net: float_or_nil(row.r_net),
          r_touch: float_or_nil(row.r_touch)
      }
    end)
  end

  # Shared guard for every derived ratio: a nil or zero denominator is
  # "not computable", never a number. Ratios are floats -- these are
  # descriptive statistics, not money.
  defp ratio(nil, _d), do: nil
  defp ratio(_n, nil), do: nil

  defp ratio(numerator, denominator) do
    d = to_float(denominator)
    if d == 0.0, do: nil, else: to_float(numerator) / d
  end

  defp t_trade(_mean, _sd, n) when is_nil(n) or n < 2, do: nil

  defp t_trade(mean, sd, n) do
    case ratio(mean, sd) do
      nil -> nil
      sr -> sr * :math.sqrt(n)
    end
  end

  @trading_days_per_year 252

  defp sr_annual(mean_daily_r, sd_daily_r) do
    case ratio(mean_daily_r, sd_daily_r) do
      nil -> nil
      sr -> sr * :math.sqrt(@trading_days_per_year)
    end
  end

  defp to_float(%Decimal{} = d), do: Decimal.to_float(d)
  defp to_float(n) when is_number(n), do: n / 1

  # total_r is the SUM of per-run R, and the spec's first reconciliation
  # identity is `total_r == n_closes * expectancy_r`. Deriving it from
  # exactly that product rather than a second SUM in SQL makes the
  # identity true by construction instead of by coincidence.
  defp total_r(0, _expectancy_r), do: nil
  defp total_r(_n_closes, nil), do: nil
  defp total_r(n_closes, expectancy_r), do: Decimal.mult(expectancy_r, n_closes)

  # The cost floor expectancy_r must clear, in R units: two fills
  # (entry + exit) per closed run at the measured average commission.
  # cost_margin is expectancy_r - required_r, so the two must stay on
  # one definition of "round trip" -- hence both read this function.
  defp required_r(nil), do: nil
  defp required_r(avg_commission_r), do: Decimal.mult(avg_commission_r, 2)

  # What fraction of this version's closed runs made it into the scored
  # population. 1.0 means nothing was excluded as churn/no-entry.
  defp scored_runs_coverage(0, 0), do: nil

  defp scored_runs_coverage(n_closes, excluded_count) do
    total = n_closes + excluded_count
    if total == 0, do: nil, else: n_closes / total
  end

  # Guards the divisor: near-zero capital_hours (a handful of seconds of
  # dollar-hours) with non-zero total_net_r can otherwise produce an
  # enormous, meaningless ratio that sorts to one end of /candidates and
  # looks like a signal. nil renders as "—", not a number to rank on.
  # Matches trading_system's own guard on the same divisor.
  @min_capital_hours Decimal.new("0.01")

  @doc """
  Average net return per trade as a percent of the premium paid:
  `expectancy_r * 100`. R here is `realized_pnl_net / premium at
  risk`, so this is the same number in plainer units. A stop doesn't
  change the denominator, so a wider stop can't make it look better.
  """
  def return_on_premium_pct(nil), do: nil
  def return_on_premium_pct(expectancy_r), do: to_float(expectancy_r) * 100

  @doc """
  Net realized P&L per dollar of premium at risk per hour held, in basis
  points: `realized_pnl / capital_hours * 10_000`. Same run population
  and capital_hours as `final_score`, so the two differ only in R versus
  dollars. nil below the same capital-hours floor as `final_score`.
  """
  def pnl_bps_per_hour(nil, _capital_hours), do: nil
  def pnl_bps_per_hour(_realized_pnl, nil), do: nil

  def pnl_bps_per_hour(realized_pnl, capital_hours) do
    hours = to_float(capital_hours)

    if hours < Decimal.to_float(@min_capital_hours),
      do: nil,
      else: to_float(realized_pnl) / hours * 10_000
  end

  defp final_score(_scored_total_r, nil), do: nil

  defp final_score(scored_total_r, capital_hours) do
    if Decimal.compare(capital_hours, @min_capital_hours) == :lt do
      nil
    else
      scored_total_r |> Decimal.div(capital_hours) |> Decimal.mult(@final_score_scale)
    end
  end

  # This app's own cost basis for gate E/cost_margin — average REAL
  # estimated commission per closed run (TradingCore.Costs.IBKR, see
  # ContractMonitor.estimate_commission/3), expressed in R-units by
  # dividing through the same average risk_at_entry used for
  # expectancy_r, rather than trading_system's more complex required_r/
  # notional-slippage-estimate fallback — this app already has real
  # per-fill commission data, a more direct cost floor than an
  # estimated-slippage guess.
  defp avg_commission_by_version(version_ids) do
    SimRun
    |> where([r], r.strategy_version_id in ^version_ids)
    |> where([r], r.status == "closed")
    |> where([r], not r.is_churn and is_nil(r.excluded_reason))
    |> where([r], not is_nil(r.risk_at_entry) and r.risk_at_entry != 0)
    |> join(:inner, [r], f in SimFill, on: f.sim_run_id == r.id)
    |> where([r, f], not is_nil(f.commission))
    |> group_by([r], r.strategy_version_id)
    |> select([r, f], %{
      strategy_version_id: r.strategy_version_id,
      avg_commission_r: avg(fragment("? / ?", f.commission, r.risk_at_entry))
    })
    |> Repo.all()
    |> Map.new(fn row -> {row.strategy_version_id, row.avg_commission_r} end)
  end

  # Gate E's own basis: expectancy_r minus the average per-fill
  # commission (in R-units, summed across both legs) — nil (never
  # coerced to zero) whenever either input is missing, same
  # "understating cost by guessing is worse than saying unknown"
  # posture this module already uses elsewhere.
  defp cost_margin(nil, _avg_commission_r, _n_closes), do: nil
  defp cost_margin(_expectancy_r, nil, _n_closes), do: nil
  defp cost_margin(_expectancy_r, _avg_commission_r, 0), do: nil

  defp cost_margin(expectancy_r, avg_commission_r, _n_closes) do
    # avg_commission_r is per-fill; two fills (entry + exit) per closed
    # run, so double it for a whole-round-trip cost estimate.
    Decimal.sub(expectancy_r, Decimal.mult(avg_commission_r, 2))
  end

  defp exit_reason_histogram_by_version(version_ids) do
    SimRun
    |> where([r], r.strategy_version_id in ^version_ids)
    |> where([r], r.status == "closed")
    |> where([r], not r.is_churn and is_nil(r.excluded_reason))
    |> where([r], not is_nil(r.exit_reason))
    |> group_by([r], [r.strategy_version_id, r.exit_reason])
    |> select([r], {r.strategy_version_id, r.exit_reason, count(r.id)})
    |> Repo.all()
    |> Enum.group_by(fn {version_id, _reason, _count} -> version_id end)
    |> Map.new(fn {version_id, rows} ->
      {version_id, Map.new(rows, fn {_id, reason, count} -> {reason, count} end)}
    end)
  end

  defp last_traded_on_by_version(version_ids) do
    SimRun
    |> where([r], r.strategy_version_id in ^version_ids)
    |> where([r], r.status == "closed")
    |> where([r], not is_nil(r.exit_at))
    |> entered()
    |> group_by([r], r.strategy_version_id)
    |> select([r], {r.strategy_version_id, max(r.exit_at)})
    |> Repo.all()
    |> Map.new()
  end

  # Churn + never-entered-fill exclusions, for the Churn column and
  # gate C's own denominator — mirrors expectancy_r_stats_by_version/1's
  # own is_churn filter, just counting the complement instead.
  defp excluded_run_stats_by_version(version_ids) do
    SimRun
    |> where([r], r.strategy_version_id in ^version_ids)
    |> where([r], r.status == "closed")
    |> where([r], r.is_churn)
    |> group_by([r], r.strategy_version_id)
    |> select([r], %{
      strategy_version_id: r.strategy_version_id,
      count: count(r.id),
      pnl: sum(r.realized_pnl_net)
    })
    |> Repo.all()
    |> Map.new(fn row ->
      {row.strategy_version_id, %{count: row.count, pnl: row.pnl || Decimal.new(0)}}
    end)
  end

  # --- Performance snapshots --------------------------------------------------
  #
  # v1 of trading_system's own StrategyPerformanceSnapshot, scaled down —
  # see PerformanceSnapshot's own moduledoc for what's ported and what's
  # deliberately deferred.

  @snapshot_lifecycle_stages ~w(discovery quarantine test_portfolio)

  @doc """
  Snapshots every non-deleted version currently in `discovery`,
  `quarantine`, or `test_portfolio` — `retired` is excluded (a retired
  version's track record doesn't change; there's nothing new to
  compute) — writing one `PerformanceSnapshot` row per version that has
  at least one closed run in its window (see `snapshot_version/2` — a
  version with none is a no-op, not an all-nil row). Called by
  `TradingOptionsSim.Sim.Workers.PerformanceSnapshotWorker`, same
  "delegator + counts" shape `trading_system`'s own
  `snapshot_all_active_versions/0` uses.

  `missed` counts the skipped versions that nonetheless closed a
  (non-excluded) run in the 24 hours before `computed_at` — a version
  that just traded should always have something to snapshot, so a
  non-zero `missed` means the window itself is wrong. That is exactly
  how a restart re-stamping `activated_at` showed up on 2026-09-29: the
  job completed, `skipped` looked like ordinary untraded versions, and
  nothing flagged that every version had been skipped. A version
  deactivated in that same 24 hours (a `manual`/`manual_no_entry` close
  — what `SimActivator.deactivate/1` leaves behind) is not counted: its
  earlier runs rightly fall outside the window its re-activation starts.
  """
  @spec snapshot_all_active_versions() :: %{
          snapshotted: non_neg_integer(),
          skipped: non_neg_integer(),
          missed: non_neg_integer()
        }
  def snapshot_all_active_versions do
    computed_at = DateTime.utc_now()

    counts =
      StrategyVersion
      |> where([v], is_nil(v.deleted_at))
      |> where([v], v.lifecycle_stage in @snapshot_lifecycle_stages)
      |> Repo.all()
      |> Enum.reduce(%{snapshotted: 0, skipped: 0, skipped_ids: []}, fn version, acc ->
        case snapshot_version(version, computed_at) do
          {:ok, _snapshot} ->
            Map.update!(acc, :snapshotted, &(&1 + 1))

          :ok ->
            %{acc | skipped: acc.skipped + 1, skipped_ids: [version.id | acc.skipped_ids]}
        end
      end)

    counts
    |> Map.delete(:skipped_ids)
    |> Map.put(:missed, count_recently_traded(counts.skipped_ids, computed_at))
  end

  defp count_recently_traded([], _computed_at), do: 0

  defp count_recently_traded(version_ids, computed_at) do
    since = DateTime.add(computed_at, -24, :hour)

    recent_closes =
      SimRun
      |> where([r], r.strategy_version_id in ^version_ids and r.status == "closed")
      |> where([r], r.exit_at >= ^since and r.exit_at <= ^computed_at)

    deactivated =
      recent_closes
      |> where([r], r.exit_reason in ["manual", "manual_no_entry"])
      |> select([r], r.strategy_version_id)

    recent_closes
    |> where([r], is_nil(r.excluded_reason))
    |> where([r], r.strategy_version_id not in subquery(deactivated))
    |> select([r], count(r.strategy_version_id, :distinct))
    |> Repo.one()
  end

  @doc """
  Computes and persists one `PerformanceSnapshot` for `version`, over
  `version.activated_at` (or `inserted_at`, if never activated) through
  `computed_at` — "this version's whole track record to date", the same
  cumulative-since-X window `trading_system`'s own
  `snapshot_version_mode/5` uses (confirmed by reading that function
  directly), not a single calendar day.

  A no-op (`:ok`, writes nothing) when there are no closed runs in that
  window — same choice `trading_system` makes, avoiding an all-nil row
  for a version that hasn't traded yet.
  """
  @spec snapshot_version(StrategyVersion.t(), DateTime.t()) ::
          {:ok, PerformanceSnapshot.t()} | :ok
  def snapshot_version(%StrategyVersion{} = version, computed_at \\ DateTime.utc_now()) do
    period_start = version.activated_at || version.inserted_at

    closed_runs =
      SimRun
      |> where([r], r.strategy_version_id == ^version.id and r.status == "closed")
      |> where([r], is_nil(r.excluded_reason))
      |> entered()
      |> where([r], r.exit_at >= ^period_start)
      |> preload(:sim_fills)
      |> Repo.all()

    if closed_runs == [] do
      :ok
    else
      %PerformanceSnapshot{}
      |> PerformanceSnapshot.changeset(%{
        strategy_version_id: version.id,
        lifecycle_stage: version.lifecycle_stage,
        period_start: period_start,
        period_end: computed_at,
        computed_at: computed_at,
        n_trades: length(closed_runs),
        n_wins: Enum.count(closed_runs, &won?/1),
        n_losses: Enum.count(closed_runs, &(!won?(&1))),
        win_rate: win_rate(closed_runs),
        realized_pnl_gross: sum_decimal(closed_runs, & &1.realized_pnl),
        realized_pnl_net: sum_decimal_if_all_present(closed_runs, & &1.realized_pnl_net),
        total_commission: sum_decimal_if_all_present(closed_runs, &total_run_commission/1)
      })
      |> Repo.insert()
    end
  end

  defp won?(%SimRun{realized_pnl: nil}), do: false

  defp won?(%SimRun{realized_pnl: pnl}), do: Decimal.compare(pnl, Decimal.new(0)) == :gt

  # Only ever called with a non-empty list — snapshot_version/2's own
  # empty-list branch short-circuits to :ok before this is reached.
  defp win_rate(closed_runs) do
    wins = Enum.count(closed_runs, &won?/1)
    Decimal.div(Decimal.new(wins), Decimal.new(length(closed_runs)))
  end

  defp sum_decimal(items, fun) do
    Enum.reduce(items, Decimal.new(0), fn item, acc ->
      Decimal.add(acc, fun.(item) || Decimal.new(0))
    end)
  end

  # nil (never coerced to zero) if any item's own value is nil — same
  # "understating cost/pnl by guessing zero is worse than saying
  # unknown" posture total_run_commission/1 already uses.
  defp sum_decimal_if_all_present(items, fun) do
    values = Enum.map(items, fun)

    if Enum.any?(values, &is_nil/1) do
      nil
    else
      Enum.reduce(values, Decimal.new(0), &Decimal.add(&2, &1))
    end
  end

  @doc "Every `PerformanceSnapshot` for `version`, most-recent-first."
  @spec list_performance_snapshots(StrategyVersion.t()) :: [PerformanceSnapshot.t()]
  def list_performance_snapshots(%StrategyVersion{id: strategy_version_id}) do
    PerformanceSnapshot
    |> where([s], s.strategy_version_id == ^strategy_version_id)
    |> order_by([s], desc: s.period_end)
    |> Repo.all()
  end

  @doc """
  Live (never persisted) today-so-far stats for `version` — the
  `ActiveStrategiesLive` summary strip's data source, same fields
  `snapshot_version/2` computes (`n_trades`/`n_wins`/`n_losses`/
  `realized_pnl_gross`/`realized_pnl_net`/`total_commission`) but for
  "today" specifically rather than a version's whole
  `activated_at`-to-now history, mirroring `trading_live`'s own
  `performance_strip/1` ("today's fills," not cumulative). `fill_count`
  is every fill the version made today, including the entry fill of a
  position still open — so a version that only entered today still gets
  a strip (with zero closed trades) instead of the "No fills yet today"
  empty state. `nil` only when there were no fills and no closes today.
  """
  @spec today_stats_for_version(StrategyVersion.t()) :: map() | nil
  def today_stats_for_version(%StrategyVersion{} = version) do
    today_start = Date.utc_today() |> DateTime.new!(~T[00:00:00])

    closed_runs =
      SimRun
      |> where([r], r.strategy_version_id == ^version.id and r.status == "closed")
      |> where([r], r.exit_at >= ^today_start)
      |> entered()
      |> preload(:sim_fills)
      |> Repo.all()

    fills_by_action =
      SimFill
      |> join(:inner, [f], r in SimRun, on: r.id == f.sim_run_id)
      |> where([f, r], r.strategy_version_id == ^version.id and f.filled_at >= ^today_start)
      |> group_by([f], f.action)
      |> select([f], {f.action, count(f.id)})
      |> Repo.all()
      |> Map.new()

    fill_count = fills_by_action |> Map.values() |> Enum.sum()

    if closed_runs == [] and fill_count == 0 do
      nil
    else
      outcomes = Enum.frequencies_by(closed_runs, &trade_outcome/1)

      open_positions =
        SimRun
        |> where([r], r.strategy_version_id == ^version.id and r.status == "open")
        |> entered()
        |> Repo.aggregate(:count)

      %{
        n_trades: length(closed_runs),
        n_wins: Map.get(outcomes, :win, 0),
        n_scratch: Map.get(outcomes, :scratch, 0),
        n_losses: Map.get(outcomes, :loss, 0),
        open_positions: open_positions,
        fill_count: fill_count,
        buy_fills: Map.get(fills_by_action, "buy", 0),
        sell_fills: Map.get(fills_by_action, "sell", 0),
        realized_pnl_gross: sum_decimal(closed_runs, & &1.realized_pnl),
        realized_pnl_net: sum_decimal_if_all_present(closed_runs, & &1.realized_pnl_net),
        total_commission: sum_decimal_if_all_present(closed_runs, &total_run_commission/1)
      }
    end
  end

  # A round trip whose gross P&L is within this percent of the premium
  # paid at entry counts as a scratch (roughly break-even), not a win or a
  # loss. A $0.00 trade that only lost its commission is a scratch.
  @scratch_band_pct Decimal.new("1.0")

  @doc """
  Classifies a closed round trip for the Active Strategies strip:
  `:scratch` when |gross P&L| <= #{@scratch_band_pct}% of the premium
  paid at entry (entry price x multiplier x quantity), otherwise `:win`
  for a positive gross P&L and `:loss` for a negative one. Gross, not
  net: commission is the cost of trading, not the trade's outcome, so a
  break-even trade stays a scratch whatever its fees. A run with no
  realized P&L or entry price counts as `:loss`, matching `won?/1`.

  Display only: `PerformanceSnapshot` keeps its existing win/loss split.
  """
  @spec trade_outcome(SimRun.t()) :: :win | :scratch | :loss
  def trade_outcome(%SimRun{realized_pnl: nil}), do: :loss
  def trade_outcome(%SimRun{entry_price: nil}), do: :loss

  def trade_outcome(%SimRun{} = run) do
    premium =
      run.entry_price
      |> Decimal.mult(run.multiplier || 100)
      |> Decimal.mult(entry_quantity(run))

    band = premium |> Decimal.mult(@scratch_band_pct) |> Decimal.div(100)

    cond do
      Decimal.compare(Decimal.abs(run.realized_pnl), band) != :gt -> :scratch
      Decimal.compare(run.realized_pnl, 0) == :gt -> :win
      true -> :loss
    end
  end

  defp entry_quantity(%SimRun{sim_fills: fills}) when is_list(fills) do
    case Enum.find(fills, &(&1.kind == "entry")) do
      %{quantity: q} when is_integer(q) and q > 0 -> q
      _ -> 1
    end
  end

  defp entry_quantity(_run), do: 1

  # --- API tokens -----------------------------------------------------------
  #
  # Backs both /api/v1 (TradingOptionsSimWeb.ApiAuthPlug) and this app's
  # MCP server — one token type for both surfaces, per
  # OPTIONS_SIM_ARCHITECTURE_PLAN.md §4a.

  @doc "Generates and persists a new `ApiToken`. Returns `{:ok, {raw_token, token}}` — `raw_token` is shown to the caller exactly once."
  @spec create_api_token(String.t(), [String.t()]) ::
          {:ok, {String.t(), ApiToken.t()}} | {:error, Ecto.Changeset.t()}
  def create_api_token(label, scopes) do
    {raw, changeset} = ApiToken.generate(label, scopes)

    case Repo.insert(changeset) do
      {:ok, token} -> {:ok, {raw, token}}
      {:error, changeset} -> {:error, changeset}
    end
  end

  @doc "Verifies a raw Bearer token string and, if valid, bumps `last_used_at` and returns the `ApiToken`."
  @spec verify_api_token(String.t()) :: {:ok, ApiToken.t()} | :error
  def verify_api_token(raw_token) do
    with {:ok, token} <- ApiToken.verify(raw_token) do
      token
      |> Ecto.Changeset.change(last_used_at: DateTime.utc_now() |> DateTime.truncate(:second))
      |> Repo.update()
    end
  end

  def revoke_api_token(%ApiToken{} = token) do
    token
    |> Ecto.Changeset.change(revoked_at: DateTime.utc_now() |> DateTime.truncate(:second))
    |> Repo.update()
  end

  @doc "Lists every `ApiToken`, newest first. Includes revoked tokens (a management panel shows status, not just active ones)."
  @spec list_api_tokens() :: [ApiToken.t()]
  def list_api_tokens do
    ApiToken
    |> order_by([t], desc: t.inserted_at)
    |> Repo.all()
  end

  def get_api_token!(id), do: Repo.get!(ApiToken, id)

  # --- Exchange hours (§5c) ---------------------------------------------

  @doc """
  `ExchangeTradingHours.close_before_minutes` for whichever session
  `exchange` maps to, or `nil` if unmapped. An uncached DB query: hot
  paths read it through
  `TradingOptionsSim.ExchangeSessionCache.fetch_close_before_minutes/1`
  instead. It used to be called directly by `EodCloser`, which was fine
  while only `EodCloser`'s own tick used it; once
  `ContractMonitor.closing_soon?/1` asked the same question on every
  tick, the per-tick query exhausted the DB pool (2026-12-09).
  """
  @spec get_close_before_minutes(String.t()) :: integer() | nil
  def get_close_before_minutes(exchange) do
    ExchangeSession
    |> where([es], es.exchange == ^exchange)
    |> join(:inner, [es], eth in assoc(es, :exchange_trading_hours))
    |> select([_es, eth], eth.close_before_minutes)
    |> Repo.one()
  end

  # --- Cron/Oban health (System Performance page) ---------------------------

  @cron_workers [
    TradingOptionsSim.Sim.Workers.QuarantineEligibilityWorker,
    TradingOptionsSim.Sim.Workers.ContractRollWorker,
    TradingOptionsSim.Sim.Workers.PerformanceSnapshotWorker,
    TradingOptionsSim.Sim.Workers.ExperimentSnapshotWorker
  ]

  # Jobs sitting in one of these states are pending/stuck work, not
  # historical record — same list `trading_system`'s own
  # `oban_pending_job_count/0` uses.
  @stuck_job_states ~w(available scheduled retryable executing)

  @doc """
  One row per cron-scheduled worker (`config.exs`'s `Oban.Plugins.Cron`
  crontab — currently just `QuarantineEligibilityWorker`), each with its
  most recent `Oban.Job` (any state) and, separately, its most recent
  two successfully-`completed` jobs — so a caller can tell "ran recently
  but keeps failing" apart from "hasn't run at all," and can see the gap
  between the last two runs (a worker whose `last_success` looks recent
  can still be broken if `second_last_success` reveals the prior run was
  much earlier than the schedule implies). Ported from
  `TradingSystem.Trading.cron_worker_health/0` — same shape, same
  `Oban.Worker.to_string/1` requirement (not `Kernel.to_string/1`: Oban
  strips the `"Elixir."` prefix before writing `oban_jobs.worker`, so a
  bare `to_string/1` here would silently match nothing).
  """
  @spec cron_worker_health() :: [
          %{
            worker: module(),
            last_job: Oban.Job.t() | nil,
            last_success: Oban.Job.t() | nil,
            second_last_success: Oban.Job.t() | nil
          }
        ]
  def cron_worker_health do
    Enum.map(@cron_workers, fn worker ->
      worker_name = Oban.Worker.to_string(worker)

      last_job =
        Oban.Job
        |> where([j], j.worker == ^worker_name)
        |> order_by([j], desc: j.inserted_at)
        |> limit(1)
        |> Repo.one()

      [last_success, second_last_success] =
        case Oban.Job
             |> where([j], j.worker == ^worker_name and j.state == "completed")
             |> order_by([j], desc: j.completed_at)
             |> limit(2)
             |> Repo.all() do
          [first, second] -> [first, second]
          [first] -> [first, nil]
          [] -> [nil, nil]
        end

      %{
        worker: worker,
        last_job: last_job,
        last_success: last_success,
        second_last_success: second_last_success
      }
    end)
  end

  @doc "Count of Oban jobs currently available/scheduled/retryable/executing, across all queues."
  @spec oban_pending_job_count() :: non_neg_integer()
  def oban_pending_job_count do
    Oban.Job
    |> where([j], j.state in ^@stuck_job_states)
    |> Repo.aggregate(:count)
  end

  # Puts `value` under whichever key type `attrs` already uses (string or
  # atom) — `Ecto.Changeset.cast/3` raises on a map with BOTH string and
  # atom keys, which a plain `Map.put(attrs, :some_atom_key, value)` would
  # produce whenever the caller is a controller action (string-keyed
  # request params), even though every caller in this module that builds
  # attrs by hand (tests, fixtures) uses atom keys. Empty/all-numeric-key
  # maps default to atom, matching every existing atom-keyed caller.
  defp put_key(attrs, key, value) when is_map(attrs) do
    if Enum.any?(Map.keys(attrs), &is_binary/1) do
      Map.put(attrs, Atom.to_string(key), value)
    else
      Map.put(attrs, key, value)
    end
  end
end
