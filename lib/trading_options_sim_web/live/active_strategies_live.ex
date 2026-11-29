defmodule TradingOptionsSimWeb.ActiveStrategiesLive do
  @moduledoc """
  Lists every currently-active `StrategyVersion`, with one symbol chip
  per target-pool member — ported to match `trading_live`'s own
  `StrategyMonitorLive` chip design exactly (confirmed by reading that
  module directly), not just scoped-down as before.

  **One chip per target-pool member, not per open `SimRun`** — a member
  with no open position still gets a chip showing "Flat" (or "Last exit
  ..." if it has trade history), matching `trading_live`'s own layout.
  Confirmed live 2026-09-15 this distinction matters: the previous
  open-runs-only design left a `trading_hours_policy: "regular_hours_only"`
  version showing nothing at all outside market hours, which read as
  either "broken" or "still trading" depending on what an operator
  expected — a chip that's visibly present and says "Flat" removes that
  ambiguity.

  Chip coloring mirrors `trading_live`'s own `symbol_chip/1` precedence
  exactly, scoped down to what this app actually has (no pending-order
  or disabled-symbol concept):
    * Outer border/text color: green (`running?`) when a `ContractMonitor`
      is currently alive for this member's resolved contract, dim gray
      otherwise (monitor never started, or died/was killed) — **not**
      keyed on the exchange session being open or closed, same as
      `trading_live`.
    * The exchange session's own OPEN/CLOSED/UNMAPPED state is a
      separate, plain-text inline label next to the symbol (green/red/
      dim gray respectively) — computed the same way
      `ContractMonitor.session_open?/1` gates transmission, but read
      independently here purely for display.
    * "Flat" (dim gray) vs. "Position: Long/Short" (green/red by
      direction) vs. "Last exit $price ±pnl" (green/red/gray by realized
      P&L sign) — mutually exclusive per chip, same precedence
      `trading_live`'s own template uses.

  The bottom summary strip (`Realized`/`Net`/`Fills`/`W`/`L`) is
  `trading_live`'s own `performance_strip/1`, minus the Paper/Live
  prefix — this app has no live/paper distinction to label (see
  `Sim.today_stats_for_version/1`'s own doc for why "today," not
  cumulative).

  Stage pills (All / Discovery / Quarantine / Test Portfolio) filter the
  list by `lifecycle_stage` via `?stage=`, same URL shape as
  `StrategyVersionsLive`'s filter. Each pill's count is the number of
  *active* versions in that stage, unlike the header's
  `stage_counts_strip`, which counts every version. Retired versions
  are never active, so there is no Retired pill.

  An open position's chip also shows the contract held (its OCC symbol)
  and unrealized P&L at the option's current mark, and the card's strip
  totals the version's unrealized P&L -- the same numbers
  `StrategyVersionDetailLive.position_view/3` computes for the version
  page (quote mid when there's a two-sided book, else the model price;
  (mark - entry) x 100 x contracts, sign-flipped for a short, before
  commission). Matches what trading_live's dashboard shows since its PR
  #272. Positions here are per contract monitor and run, so the chip
  never has trading_live's underlying-vs-OCC lookup problem.

  Each version card also has a Deactivate button
  (`SimActivator.deactivate/1` — same action `StrategyVersionsLive`'s
  own button performs).
  """

  use TradingOptionsSimWeb, :live_view

  alias TradingOptionsSimWeb.StrategySearch

  alias TradingOptionsSim.ContractMonitor
  alias TradingOptionsSim.LiveImprovements
  alias TradingOptionsSimWeb.LiveImprovementsComponents
  alias TradingOptionsSim.ExchangeSessionCache
  alias TradingOptionsSim.Sim
  alias TradingOptionsSim.SimActivator
  alias TradingOptionsSimWeb.StrategyVersionDetailLive

  @refresh_ms :timer.seconds(5)

  @stage_filters [
    {"discovery", "Discovery"},
    {"quarantine", "Quarantine"},
    {"test_portfolio", "Test Portfolio"}
  ]
  @stages Enum.map(@stage_filters, &elem(&1, 0))

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: :timer.send_interval(@refresh_ms, self(), :refresh)

    {:ok,
     socket
     |> assign(:page_title, "Active Strategies")
     |> assign(:search, "")
     |> assign(:stage_filter, nil)
     |> assign_async(:live_improvements, fn ->
       {:ok, %{live_improvements: LiveImprovements.summary().live}}
     end)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    stage_filter = if params["stage"] in @stages, do: params["stage"]
    {:noreply, socket |> assign(:stage_filter, stage_filter) |> load_active_versions()}
  end

  @impl true
  def handle_info(:refresh, socket) do
    {:noreply, load_active_versions(socket)}
  end

  @impl true
  # Shared search box (<.search_box>): strategy name or UUID fragment,
  # see TradingOptionsSimWeb.StrategySearch. Applied inside the load step
  # so it survives the periodic refresh.
  def handle_event("search", %{"q" => q}, socket) do
    {:noreply, socket |> assign(:search, q) |> load_active_versions()}
  end

  def handle_event("deactivate", %{"id" => id}, socket) do
    version = Sim.get_strategy_version!(id)
    {:ok, count} = SimActivator.deactivate(version)

    {:noreply,
     socket
     |> put_flash(:info, "Deactivated — #{count} monitor(s) stopped")
     |> load_active_versions()}
  end

  # Operator "min delay" per strategy row; same path as the detail page
  # (Sim.set_entry_delay_override/2 saves and broadcasts to running
  # monitors). Blank clears the override.
  def handle_event(
        "set_entry_delay_minutes",
        %{"version_id" => id, "entry_delay_minutes" => raw},
        socket
      ) do
    case Sim.set_entry_delay_override(Sim.get_strategy_version!(id), raw) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           StrategyVersionDetailLive.entry_delay_flash(updated.entry_delay_minutes)
         )
         |> load_active_versions()}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, StrategyVersionDetailLive.entry_delay_error())}
    end
  end

  defp load_active_versions(socket) do
    all_active = Sim.list_active_strategy_versions()

    active_versions =
      all_active
      |> filter_stage(socket.assigns.stage_filter)
      |> StrategySearch.filter(
        socket.assigns.search,
        &{&1.strategy.name, [&1.id, &1.strategy_id]}
      )
      |> Enum.map(fn version ->
        monitors = Map.new(ContractMonitor.monitors_for_version(version.id))

        members =
          version
          |> target_pool_members()
          |> Enum.map(&build_chip(version, monitors, &1))
          |> Enum.sort_by(& &1.member.symbol)

        {delay, delay_source} = TradingOptionsSim.EntryDelay.effective(version)

        %{
          version: version,
          members: members,
          entry_delay: delay,
          entry_delay_source: delay_source,
          entry_delay_active?:
            Enum.any?(members, &match?(%{snapshot: %{entry_delay_active?: true}}, &1)),
          today_stats: Sim.today_stats_for_version(version),
          unrealized: total_unrealized(members)
        }
      end)

    socket
    |> assign(:active_versions, active_versions)
    |> assign(:active_stage_counts, Enum.frequencies_by(all_active, & &1.lifecycle_stage))
    |> assign(:stage_counts, Sim.strategy_version_stage_counts())
  end

  defp filter_stage(versions, nil), do: versions
  defp filter_stage(versions, stage), do: Enum.filter(versions, &(&1.lifecycle_stage == stage))

  defp stage_path(nil), do: ~p"/active_strategies"
  defp stage_path(stage), do: ~p"/active_strategies?stage=#{stage}"

  defp target_pool_members(%{target_pool_id: nil}), do: []

  defp target_pool_members(version) do
    version.target_pool_id |> Sim.get_target_pool!() |> Map.fetch!(:target_pool_members)
  end

  # Same "always derive from ONE live snapshot read" reasoning
  # StrategyVersionDetailLive's own build_member_entry/3 documents —
  # ported here rather than shared, matching this app's existing
  # per-LiveView-helper convention (see e.g. RunsLive/ActiveStrategiesLive's
  # own separate format_expiry/format_price copies before those were
  # promoted to CoreComponents; a session-wide review already tracked
  # further consolidation as a follow-up, not done piecemeal here).
  # The monitor is found by symbol among the version's running monitors,
  # not by rebuilding its contract from the leg config: an atm_offset /
  # dte_target contract is resolved from spot at activation, so a rebuilt
  # key never matches. Until 2026-09-29 this page did rebuild it, and every
  # such member showed Flat and not running with its position open (the
  # version page had the same bug, fixed 2026-09-24).
  defp build_chip(version, monitors, member) do
    pid = Map.get(monitors, member.symbol)
    snapshot = pid && fetch_snapshot(pid)

    run =
      if snapshot && snapshot.position_open? do
        version |> Sim.list_open_sim_runs() |> Enum.find(&(&1.symbol == member.symbol))
      end

    fill = if(run, do: entry_fill(run))

    %{
      member: member,
      position: run && StrategyVersionDetailLive.position_view(run, snapshot, fill),
      running?: not is_nil(snapshot),
      snapshot: snapshot,
      run: run,
      entry_fill: fill,
      fallback_direction: version.direction,
      last_closed_run: if(is_nil(run), do: Sim.last_closed_sim_run(version, member.symbol)),
      session_open?: session_open(member.exchange)
    }
  end

  # nil when no open position has a mark yet.
  defp total_unrealized(members) do
    case for(%{position: %{unrealized: u}} <- members, is_number(u), do: u) do
      [] -> nil
      values -> Enum.sum(values)
    end
  end

  defp entry_fill(run) do
    run |> Sim.list_sim_fills() |> Enum.find(&(&1.kind == "entry"))
  end

  defp fetch_snapshot(pid) do
    ContractMonitor.snapshot(pid)
  catch
    :exit, _reason -> nil
  end

  defp session_open(nil), do: nil

  defp session_open(exchange) do
    case ExchangeSessionCache.fetch(exchange) do
      nil -> nil
      session -> TradingCore.MarketHours.open?(session, DateTime.utc_now())
    end
  end

  defp stage_filters, do: @stage_filters

  defp chip_class(%{running?: true}), do: "border-success/40 text-success"
  defp chip_class(_chip), do: "border-base-content/15 text-base-content/40"

  defp session_class(true), do: "text-success"
  defp session_class(false), do: "text-error"
  defp session_class(nil), do: "text-base-content/30"

  defp session_label(true), do: "OPEN"
  defp session_label(false), do: "CLOSED"
  defp session_label(nil), do: "UNMAPPED"

  defp position_direction_class(nil, _direction), do: "text-base-content/30"
  defp position_direction_class(_run, "short"), do: "text-error/70"
  defp position_direction_class(_run, _direction), do: "text-success/70"

  defp pnl_class(nil), do: "text-base-content/60"

  defp pnl_class(pnl) do
    case Decimal.compare(pnl, Decimal.new(0)) do
      :gt -> "text-success"
      :lt -> "text-error"
      :eq -> "text-base-content/60"
    end
  end

  defp pnl_sign(pnl) do
    case Decimal.compare(pnl, Decimal.new(0)) do
      :lt -> "-"
      _ -> "+"
    end
  end

  defp format_price(nil), do: "—"
  defp format_price(%Decimal{} = price), do: "$#{Decimal.round(price, 2)}"

  defp format_qty(qty), do: to_string(qty)

  defp signed_money(value) when is_number(value) do
    sign = if value < 0, do: "-", else: "+"
    "#{sign}$#{:erlang.float_to_binary(abs(value / 1), decimals: 2)}"
  end

  defp signed_class(value) when is_number(value) and value > 0, do: "text-success"
  defp signed_class(value) when is_number(value) and value < 0, do: "text-error"
  defp signed_class(_value), do: "text-base-content/60"

  defp format_pct(nil), do: ""

  defp format_pct(pct),
    do: " (#{if pct < 0, do: "", else: "+"}#{:erlang.float_to_binary(pct / 1, decimals: 1)}%)"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <div class="flex items-center gap-4 mb-6">
        <h1 class="text-2xl font-bold uppercase tracking-wide">Active Strategies</h1>
        <.stage_counts_strip counts={@stage_counts} />
        <.search_box query={@search} />
        <div class="flex gap-1 ml-auto">
          <.link patch={stage_path(nil)} class={filter_link_class(@stage_filter, nil)}>
            All {@active_stage_counts |> Map.values() |> Enum.sum()}
          </.link>
          <.link
            :for={{stage, label} <- stage_filters()}
            patch={stage_path(stage)}
            class={filter_link_class(@stage_filter, stage)}
          >
            {label} {Map.get(@active_stage_counts, stage, 0)}
          </.link>
        </div>
      </div>

      <.async_result :let={entries} assign={@live_improvements}>
        <:loading>
          <p class="mb-6 font-data text-xs uppercase tracking-wide text-base-content/40">
            Comparing live versions with their forks…
          </p>
        </:loading>
        <:failed>
          <p class="mb-6 text-xs text-base-content/40">Live improvements unavailable right now.</p>
        </:failed>
        <LiveImprovementsComponents.panel entries={entries} />
      </.async_result>

      <div :if={@active_versions == []} class="border border-base-300 p-8 text-center">
        <p class="font-data text-sm uppercase tracking-wide text-base-content/40">
          {if @stage_filter || @search != "",
            do: "No active strategy versions match this filter",
            else: "No strategy versions are currently active"}
        </p>
      </div>

      <div :if={@active_versions != []} class="flex flex-col gap-px bg-base-300">
        <div :for={entry <- @active_versions} class="bg-base-100 p-4">
          <div class="flex items-center gap-2 mb-3">
            <span class="signal-dot relative w-2 h-2 rounded-full bg-success"></span>
            <.link
              navigate={~p"/strategy_versions/#{entry.version.id}"}
              class="font-bold uppercase tracking-wide hover:text-primary"
            >
              <h2 class="inline">
                {entry.version.strategy.name}
                <span class="text-base-content/40">v{entry.version.version}</span>
              </h2>
            </.link>
            <.copy_uuid_button
              id={"copy-version-id-#{entry.version.id}"}
              value={entry.version.id}
              title="Copy version ID"
            />
            <.lifecycle_badge stage={entry.version.lifecycle_stage} />
            <%!-- Read-only here; tags are added/removed on /strategy_versions. --%>
            <span
              :for={tag <- entry.version.tags}
              class="px-1.5 py-0.5 border border-secondary/40 text-secondary bg-secondary/10 text-[11px] uppercase tracking-wide font-data"
            >
              {tag.name}
            </span>
            <span class="font-data text-xs text-base-content/40">
              {length(entry.members)} members
            </span>
            <form
              id={"entry-delay-form-#{entry.version.id}"}
              phx-submit="set_entry_delay_minutes"
              class="inline-flex items-center gap-1 font-data text-[11px]"
              title="Skip new entries for the first N minutes after the exchange opens. Exits are never delayed."
            >
              <input type="hidden" name="version_id" value={entry.version.id} />
              <input
                type="number"
                name="entry_delay_minutes"
                min="0"
                step="1"
                value={entry.version.entry_delay_minutes}
                placeholder={entry.entry_delay}
                aria-label="Min delay override (minutes)"
                class="input input-xs w-14 font-data text-[11px]"
              />
              <span class="text-base-content/40 uppercase">min delay</span>
              <span class="text-base-content/40">
                = {entry.entry_delay} ({StrategyVersionDetailLive.entry_delay_source_label(
                  entry.entry_delay_source
                )})
              </span>
              <span
                :if={entry.entry_delay_active?}
                class="px-1 border border-warning/40 text-warning bg-warning/10 uppercase"
              >
                delay active
              </span>
            </form>
            <button
              type="button"
              phx-click="deactivate"
              phx-value-id={entry.version.id}
              data-confirm="Deactivate this version? Any open position will be flattened and every running monitor stopped."
              class="px-1.5 py-0.5 border border-error/40 text-error bg-error/10 text-[11px] uppercase tracking-wide hover:bg-error/20"
            >
              Deactivate
            </button>
          </div>

          <div class="flex flex-wrap gap-2">
            <div
              :for={chip <- entry.members}
              class={[
                "inline-flex flex-col gap-0.5 px-1.5 py-1 border text-[11px] font-data uppercase tracking-wide",
                chip_class(chip)
              ]}
            >
              <div class="inline-flex items-center gap-1">
                <span>{chip.member.symbol}</span>
                <span class="text-base-content/40">{chip.member.exchange || "—"}</span>
                <span class={session_class(chip.session_open?)}>
                  {session_label(chip.session_open?)}
                </span>
              </div>

              <span
                :if={is_nil(chip.run)}
                class={[
                  "normal-case tracking-normal",
                  position_direction_class(nil, chip.fallback_direction)
                ]}
              >
                Flat
              </span>
              <span
                :if={chip.run}
                class={position_direction_class(chip.run, chip.run.direction)}
              >
                Position: {String.capitalize(chip.run.direction)}
              </span>
              <span :if={chip.run} class="text-base-content/50 normal-case tracking-normal">
                Entry {format_price(chip.run.entry_price)}
                <span :if={chip.entry_fill}>× {format_qty(chip.entry_fill.quantity)}</span>
              </span>
              <span
                :if={chip.position}
                class="whitespace-pre select-all text-base-content/40 normal-case tracking-normal"
                title="Contract held (OCC symbol): click to select"
              >{chip.position.occ || chip.position.contract}</span>
              <span
                :if={chip.position && is_number(chip.position.unrealized)}
                class={["normal-case tracking-normal", signed_class(chip.position.unrealized)]}
                title={"Unrealized P&L at the #{chip.position.mark_basis} mark, before commission"}
              >
                Unrl {signed_money(chip.position.unrealized)}{format_pct(chip.position.unrealized_pct)}
              </span>

              <span
                :if={is_nil(chip.run) && chip.last_closed_run}
                class={["normal-case tracking-normal", pnl_class(chip.last_closed_run.realized_pnl)]}
              >
                Last exit {format_price(chip.last_closed_run.exit_price)} {pnl_sign(
                  chip.last_closed_run.realized_pnl || Decimal.new(0)
                )}{format_price(
                  chip.last_closed_run.realized_pnl && Decimal.abs(chip.last_closed_run.realized_pnl)
                )}
              </span>
            </div>
          </div>

          <div
            :if={entry.today_stats}
            class="mt-2 flex flex-wrap items-center gap-3 font-data text-[11px] uppercase tracking-wide text-base-content/60 border-t border-base-300 pt-2"
          >
            <span class={pnl_class(entry.today_stats.realized_pnl_gross)}>
              Realized {format_price(entry.today_stats.realized_pnl_gross)}
            </span>
            <span
              :if={entry.today_stats.realized_pnl_net}
              class={pnl_class(entry.today_stats.realized_pnl_net)}
            >
              Net {format_price(entry.today_stats.realized_pnl_net)}
            </span>
            <span
              :if={entry.unrealized}
              class={signed_class(entry.unrealized)}
              title="Unrealized P&L of this version's open positions, before commission"
            >
              Unrealized {signed_money(entry.unrealized)}
            </span>
            <span
              id={"trades-#{entry.version.id}"}
              title={"#{entry.today_stats.fill_count} executions today: #{entry.today_stats.buy_fills} buys, #{entry.today_stats.sell_fills} sells. A trade is one completed round trip; scratch = gross P&L within ±1% of the premium paid."}
            >
              Trades {entry.today_stats.n_trades} (<span class="text-success">W {entry.today_stats.n_wins}</span>
              · <span class="text-base-content/60">S {entry.today_stats.n_scratch}</span>
              · <span class="text-error">L {entry.today_stats.n_losses}</span>)
              <span :if={entry.today_stats.open_positions > 0}>
                · {entry.today_stats.open_positions} open
              </span>
            </span>
          </div>
          <div
            :if={is_nil(entry.today_stats)}
            class="mt-2 font-data text-[11px] uppercase tracking-wide text-base-content/30 border-t border-base-300 pt-2"
          >
            No fills yet today
            <span :if={entry.unrealized} class={["ml-3", signed_class(entry.unrealized)]}>
              Unrealized {signed_money(entry.unrealized)}
            </span>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
