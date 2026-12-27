defmodule TradingOptionsSimWeb.StrategyVersionDetailLive do
  @moduledoc """
  Per-strategy-version detail page — reached by clicking a version's
  name on `ActiveStrategiesLive` or `StrategyVersionsLive`. Shows the
  entry/exit rule JSON, position sizing, tags (with inline add/remove),
  notes, and one row per target-pool member with its resolved contract
  (if a `SimRun` exists), live signal values, and position/last-fill
  status — this app's counterpart to `trading_live`'s
  `StrategyDetailLive`.

  Deliberately narrower than that page in a few ways specific to this
  app's architecture, not an oversight:

    * No IBKR reconcile / portfolio-risk-guardian sections — this is a
      simulator with no real broker positions to reconcile against and
      no cross-strategy risk system.
    * No stop-loss/take-profit exit-levels table — levels exist only for
      versions with `params["risk_controls"]` (set at entry, moved by
      `params["exit_strategy"]`; see `ContractMonitor`), and are stored
      on each `SimRun` rather than shown here.
    * One row per target-pool member (underlying), not per `SimRun` —
      a target pool member is always an underlying; the specific option
      contract for it is resolved at activation time (see
      `SimActivator.start_for_member/3`), so this matches
      `trading_live`'s own per-symbol layout with the resolved contract
      shown inline when a run exists for it.
    * No per-signal-key "last updated" timestamp — `ContractMonitor`
      doesn't track one (see its own `snapshot/1`), so only the current
      value is shown.

  Polls at `@refresh_ms` while mounted, same "only while this page is
  open" scoping `trading_live`'s own detail page documents — the list
  pages' own slower polls are unaffected.
  """

  use TradingOptionsSimWeb, :live_view

  alias TradingOptionsSim.Combo
  alias TradingOptionsSim.LiveImprovements
  alias TradingOptionsSimWeb.LiveImprovementsComponents
  alias TradingOptionsSim.ContractMonitor
  alias TradingOptionsSim.CandidateGates
  alias TradingOptionsSim.Sim.VersionPerformance
  alias TradingOptionsSim.Sim
  alias TradingOptionsSim.SimActivator

  @refresh_ms :timer.seconds(2)
  # Gate metrics run several aggregate queries and only move when a trade
  # closes, so they refresh far less often than the 2s live view.
  @gates_refresh_ms :timer.seconds(60)

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    if connected?(socket), do: :timer.send_interval(@refresh_ms, self(), :refresh)

    {:ok,
     socket
     |> assign(:editing_notes?, false)
     |> assign(:all_tags, Sim.list_tags())
     |> load_version(id)
     |> assign_live_improvements()}
  end

  # Only a version trading_live runs now has improvement candidates;
  # computed off the mount path (LiveImprovements caches it for 15 min).
  defp assign_live_improvements(
         %{assigns: %{version: %{live_strategy_active: true, id: id}}} = socket
       ),
       do:
         assign_async(socket, :live_improvements, fn ->
           {:ok, %{live_improvements: LiveImprovements.for_version(id)}}
         end)

  defp assign_live_improvements(socket),
    do: assign(socket, :live_improvements, Phoenix.LiveView.AsyncResult.ok(nil))

  @impl true
  def handle_info(:refresh, %{assigns: %{editing_notes?: true}} = socket) do
    {:noreply, load_version(socket, socket.assigns.version.id)}
  end

  def handle_info(:refresh, socket) do
    {:noreply, load_version(socket, socket.assigns.version.id)}
  end

  @impl true
  def handle_event("activate", _params, socket) do
    socket =
      case SimActivator.activate(socket.assigns.version) do
        {:ok, pids, []} ->
          put_flash(socket, :info, "Activated — #{length(pids)} monitor(s) running")

        {:ok, pids, unsubscribed_symbols} ->
          put_flash(
            socket,
            :error,
            "Activated — #{length(pids)} monitor(s) running, but live data subscription failed for #{Enum.join(unsubscribed_symbols, ", ")} — check trading_hub connectivity"
          )

        {:error, :no_target_pool} ->
          put_flash(socket, :error, "Can't activate — this version has no target pool set")

        {:error, :unsupported_leg_config} ->
          put_flash(
            socket,
            :error,
            "Can't activate — option_leg_config isn't a supported fixed_strike/fixed selection"
          )
      end

    {:noreply, load_version(socket, socket.assigns.version.id)}
  end

  def handle_event("deactivate", _params, socket) do
    {:ok, count} = SimActivator.deactivate(socket.assigns.version)

    {:noreply,
     socket
     |> put_flash(:info, "Deactivated — #{count} monitor(s) stopped")
     |> load_version(socket.assigns.version.id)}
  end

  def handle_event("retire", _params, socket) do
    socket =
      case Sim.downgrade_strategy_version(socket.assigns.version, "retired") do
        {:ok, _retired} -> put_flash(socket, :info, "Retired")
        {:error, _reason} -> put_flash(socket, :error, "Could not retire this version")
      end

    {:noreply, load_version(socket, socket.assigns.version.id)}
  end

  # The next stage is recomputed here, never taken from the client, so
  # the button can only ever make the one valid forward transition.
  def handle_event("promote", _params, socket) do
    version = socket.assigns.version

    socket =
      case next_stage(version) do
        nil ->
          put_flash(socket, :error, "No further promotion from #{version.lifecycle_stage}")

        to ->
          case Sim.promote_strategy_version(version, to) do
            {:ok, _promoted} -> put_flash(socket, :info, "Promoted to #{to}")
            {:error, _reason} -> put_flash(socket, :error, "Could not promote to #{to}")
          end
      end

    {:noreply, load_version(socket, socket.assigns.version.id)}
  end

  def handle_event("unretire", _params, socket) do
    socket =
      case Sim.promote_strategy_version(socket.assigns.version, "discovery") do
        {:ok, _unretired} -> put_flash(socket, :info, "Unretired — back to discovery")
        {:error, _reason} -> put_flash(socket, :error, "Could not unretire this version")
      end

    {:noreply, load_version(socket, socket.assigns.version.id)}
  end

  # Operator "min delay": Sim.set_entry_delay_override/2 saves it and
  # broadcasts the effective delay to this version's running monitors.
  # Blank clears the override (falls back to the version param, then the
  # app default).
  def handle_event("set_entry_delay_minutes", %{"entry_delay_minutes" => raw}, socket) do
    version = socket.assigns.version

    case Sim.set_entry_delay_override(version, raw) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> load_version(version.id)
         |> put_flash(:info, entry_delay_flash(updated.entry_delay_minutes))}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, entry_delay_error())}
    end
  end

  def handle_event("edit_notes", _params, socket) do
    {:noreply, assign(socket, :editing_notes?, true)}
  end

  def handle_event("cancel_notes", _params, socket) do
    {:noreply, assign(socket, :editing_notes?, false)}
  end

  def handle_event("save_notes", %{"notes" => notes}, socket) do
    case Sim.set_strategy_version_notes(socket.assigns.version, blank_to_nil(notes)) do
      {:ok, _updated} ->
        {:noreply,
         socket
         |> assign(:editing_notes?, false)
         |> put_flash(:info, "Notes saved")
         |> load_version(socket.assigns.version.id)}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "Could not save notes")}
    end
  end

  def handle_event("add_tag", %{"tag_name" => tag_name}, socket) do
    case String.trim(tag_name) do
      "" ->
        {:noreply, socket}

      trimmed ->
        case Sim.add_tag_to_strategy_version_by_name(socket.assigns.version, trimmed) do
          {:ok, _updated} ->
            {:noreply,
             socket
             |> assign(:all_tags, Sim.list_tags())
             |> load_version(socket.assigns.version.id)}

          {:error, _reason} ->
            {:noreply, put_flash(socket, :error, "Could not add tag")}
        end
    end
  end

  def handle_event("remove_tag", %{"tag_id" => tag_id}, socket) do
    case Sim.remove_tag_from_strategy_version(socket.assigns.version, tag_id) do
      {:ok, _updated} -> {:noreply, load_version(socket, socket.assigns.version.id)}
      {:error, _changeset} -> {:noreply, put_flash(socket, :error, "Could not remove tag")}
    end
  end

  # The one valid forward step, or nil. discovery -> quarantine needs a
  # target pool (Sim.promote_strategy_version/2 refuses otherwise);
  # test_portfolio is the last stage here (going live is a trading_live
  # link, not a stage), and retired leaves only via Unretire.
  defp next_stage(%{lifecycle_stage: "discovery", target_pool_id: pool}) when not is_nil(pool),
    do: "quarantine"

  defp next_stage(%{lifecycle_stage: "quarantine"}), do: "test_portfolio"
  defp next_stage(_version), do: nil

  defp promote_confirm("quarantine"),
    do:
      "Promote to quarantine? This starts the quarantine clock. After 20 trading days a " <>
        "version whose losses outweigh its wins is retired automatically overnight."

  defp promote_confirm("test_portfolio"),
    do:
      "Promote to test_portfolio? This marks it proven and eligible for promotion into " <>
        "trading_live."

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp assign_entry_delay(socket, version, members) do
    {minutes, source} = TradingOptionsSim.EntryDelay.effective(version)

    socket
    |> assign(:entry_delay_minutes, minutes)
    |> assign(:entry_delay_source, source)
    |> assign(:entry_delay_active?, entry_delay_active?(members))
  end

  @doc false
  def entry_delay_flash(nil), do: "Min delay override cleared"
  def entry_delay_flash(n), do: "Min delay set to #{n} min"

  @doc false
  def entry_delay_error, do: "Min delay must be a whole number of minutes, 0 or more"

  @doc false
  def entry_delay_source_label(:override), do: "operator override"
  def entry_delay_source_label(:version), do: "version params"
  def entry_delay_source_label(:default), do: "app default"

  # Any running monitor still inside the window. All of a version's
  # monitors share one delay, but members can sit on different exchanges.
  defp entry_delay_active?(members),
    do: Enum.any?(members, &match?(%{snapshot: %{entry_delay_active?: true}}, &1))

  defp load_version(socket, id) do
    version = Sim.get_strategy_version_detail!(id)

    members =
      version.target_pool
      |> case do
        nil -> []
        pool -> pool.target_pool_members
      end
      |> Enum.map(&build_member_entry(version, &1))
      |> Enum.sort_by(& &1.member.symbol)

    is_active? = not is_nil(version.activated_at) and is_nil(version.deactivated_at)

    socket
    |> assign(:version, version)
    |> assign(:members, members)
    |> assign_entry_delay(version, members)
    |> assign(:capital_in_use, capital_in_use(members))
    |> assign(:is_active?, is_active?)
    |> assign(:recent_fills, Sim.list_recent_fills_for_version(version))
    |> assign(:total_fill_count, Sim.count_fills_for_version(version))
    |> maybe_assign_gates(version)
  end

  # Recomputes on first load, when the stage changes (the tenure gate
  # depends on it) and otherwise at most every @gates_refresh_ms.
  defp maybe_assign_gates(socket, version) do
    now = System.monotonic_time(:millisecond)
    %{assigns: assigns} = socket

    stale? =
      Map.get(assigns, :gates_stage) != version.lifecycle_stage or
        now - Map.get(assigns, :gates_loaded_at, now - @gates_refresh_ms) >= @gates_refresh_ms

    if stale? do
      row = Sim.version_metrics(version.id)

      socket
      |> assign(:gate_row, row)
      |> assign(:gates, row && CandidateGates.evaluate(row))
      |> assign(:gates_stage, version.lifecycle_stage)
      |> assign(:gates_loaded_at, now)
      |> assign(:perf_sessions, VersionPerformance.by_session(version.id))
      |> assign(:perf_symbols, VersionPerformance.by_symbol(version.id))
      |> assign(:perf_regimes, VersionPerformance.by_regime(version.id))
      |> assign(:perf_symbol_regimes, VersionPerformance.by_symbol_regime(version.id))
    else
      socket
    end
  end

  # Always derives this member's state from ONE live read
  # (ContractMonitor.snapshot/1) rather than trusting a `SimRun` fetched
  # earlier in `load_version/2` — `whereis/2` is keyed by
  # `{strategy_version_id, contract_key}` (see ContractMonitor's own
  # doc on why), so a still-alive, still-watching monitor for this
  # member's resolved contract stays discoverable whether or not it
  # currently has an open run, and its own `position_open?` is the
  # single source of truth for whether a run should exist right now.
  #
  # Confirmed live 2026-09-15: an earlier version of this function took
  # `run` as a pre-fetched, separately-queried argument (from a
  # `list_open_sim_runs/1` call made before this one ran) — a version
  # whose entry/exit rules sit close together on an oscillating signal
  # can flip position_open? several times across a handful of 2-second
  # poll cycles, and a stale `run` fetched on an earlier cycle stayed
  # attached to a `nil`-run "Position open — details refreshing…"
  # placeholder for multiple cycles rather than resolving on the very
  # next one. Fetching the run fresh, only when the monitor's own
  # snapshot says a position is actually open, keeps both reads from
  # ever describing two different points in time.
  # The monitor is found through the registry by {version, symbol}, not
  # rebuilt from the leg config: for atm_offset (every current version)
  # the config names no strike, so the old lookup always came back empty
  # and every member showed "Not running" while its monitor ran fine.
  defp build_member_entry(version, member) do
    pid =
      Enum.find_value(ContractMonitor.monitors_for_version(version.id), fn
        {symbol, pid} when symbol == member.symbol -> pid
        _ -> nil
      end)

    snapshot = pid && fetch_monitor_snapshot(pid)

    # The run on the monitor's OWN contract -- a symbol can still have
    # other, stale open runs from before activation resumed runs.
    run =
      if snapshot && snapshot.position_open? do
        version
        |> Sim.list_open_sim_runs()
        |> Enum.find(&SimActivator.same_contract?(&1, snapshot))
      end

    entry_fill = if run, do: entry_fill(run)

    %{
      member: member,
      run: run,
      position: snapshot && position_view(run, snapshot, entry_fill),
      running?: not is_nil(snapshot),
      snapshot: snapshot,
      entry_fill: entry_fill,
      last_closed_run: if(is_nil(run), do: Sim.last_closed_sim_run(version, member.symbol)),
      fallback_direction: version.direction
    }
  end

  # A combo enters with one fill per leg; its entry fee is every leg's
  # commission, so the first fill carries their sum.
  defp entry_fill(run) do
    case run |> Sim.list_sim_fills() |> Enum.filter(&(&1.kind == "entry")) do
      [] ->
        nil

      [fill | _] = fills ->
        if Enum.any?(fills, &is_nil(&1.commission)),
          do: fill,
          else: %{
            fill
            | commission: Enum.reduce(fills, Decimal.new(0), &Decimal.add(&2, &1.commission))
          }
    end
  end

  defp fetch_monitor_snapshot(pid) do
    ContractMonitor.snapshot(pid)
  catch
    :exit, _reason -> nil
  end

  defp format_qty(%Decimal{} = qty), do: qty |> Decimal.normalize() |> Decimal.to_string(:normal)
  defp format_qty(qty) when is_binary(qty), do: qty
  defp format_qty(qty), do: to_string(qty)

  defp qty_display(sizing) do
    case Map.get(sizing || %{}, "qty") do
      nil -> nil
      %Decimal{} = qty -> Decimal.to_string(Decimal.normalize(qty), :normal)
      qty -> to_string(qty)
    end
  end

  defp format_position_sizing(nil), do: "(not set)"

  defp format_position_sizing(sizing) when map_size(sizing) == 0,
    do: "(no config captured — entries will be skipped until position_sizing is set)"

  defp format_position_sizing(sizing), do: Jason.encode!(sizing, pretty: true)

  defp format_rule(nil), do: "(not set — vacuously true)"
  defp format_rule(rule) when map_size(rule) == 0, do: "(empty — vacuously true)"
  defp format_rule(rule), do: Jason.encode!(rule, pretty: true)

  defp format_snapshot_value(%Decimal{} = value), do: Decimal.to_string(value)

  defp format_snapshot_value(value) when is_float(value),
    do: :erlang.float_to_binary(value, decimals: 4)

  defp format_snapshot_value(nil), do: "—"
  defp format_snapshot_value(value), do: to_string(value)

  # Premium currently tied up across this version's open long legs, i.e.
  # what it would take to hold them all at once.
  defp capital_in_use(members) do
    open =
      for %{snapshot: %{position_open?: true}, position: %{capital: c}} <- members,
          is_number(c),
          do: c

    %{total: Enum.sum(open), legs: length(open)}
  end

  @doc false
  # Everything the current-position box shows, derived from the run and
  # ONE monitor snapshot. Public (and @doc false) so it can be tested
  # without rendering.
  #
  # The mark is the quote MID when a two-sided book is present, else the
  # model price (run_current_price) -- labelled either way, since a model
  # price is not something the position could be sold at. Unrealized P&L
  # is (mark - entry) * multiplier * qty, sign-flipped for a short, and
  # excludes commission.
  def position_view(run, snapshot, entry_fill) do
    values = snapshot.last_snapshot || %{}
    bid = number(values["run_bid"])
    ask = number(values["run_ask"])

    {mark, basis} =
      cond do
        is_number(bid) and is_number(ask) and bid > 0 and ask >= bid ->
          {(bid + ask) / 2, "quote mid"}

        is_number(number(values["run_current_price"])) ->
          {number(values["run_current_price"]), "model"}

        true ->
          {nil, nil}
      end

    entry = run && run.entry_price && Decimal.to_float(run.entry_price)
    raw_qty = (entry_fill && entry_fill.quantity) || 1
    qty = decimal_to_float(raw_qty) || 1
    multiplier = (run && run.multiplier) || 100
    sign = if (run && run.direction) == "short", do: -1, else: 1
    entered_at = snapshot.entered_at || (run && run.entry_at)
    now = DateTime.utc_now()

    unrealized =
      if is_number(mark) and is_number(entry), do: sign * (mark - entry) * multiplier * qty

    # Quotes are per share; a contract is `multiplier` shares. For a long
    # this premium is paid in full up front -- the capital at risk. A
    # short (or a combo, whose entry is the net credit) receives it, and
    # its capital is the margin or max loss recorded as risk_at_entry.
    cost_to_buy = if is_number(entry), do: entry * multiplier * qty
    legs = combo_legs(snapshot)

    %{
      contract: contract_text(snapshot, legs),
      occ: if(is_nil(legs), do: occ_symbol(snapshot)),
      structure: Map.get(snapshot, :structure),
      cost_label: if(sign == 1, do: "Cost to buy", else: "Credit received"),
      entry: entry,
      qty: raw_qty,
      mark: mark,
      mark_basis: basis,
      bid: bid,
      ask: ask,
      underlying: number(values["run_underlying_price"]),
      unrealized: unrealized,
      cost_to_buy: cost_to_buy,
      multiplier: multiplier,
      capital:
        if(sign == 1,
          do: cost_to_buy,
          else: decimal_to_float(run && Map.get(run, :risk_at_entry))
        ),
      capital_basis: capital_basis(sign, legs),
      entry_fee: entry_fill && decimal_to_float(entry_fill.commission),
      unrealized_pct:
        if(unrealized && entry && entry > 0, do: unrealized / (entry * multiplier * qty) * 100),
      held_minutes: entered_at && div(DateTime.diff(now, entered_at, :second), 60),
      hold_remaining_seconds:
        case {snapshot.min_hold_seconds, entered_at} do
          {s, %DateTime{} = at} when is_integer(s) and s > 0 ->
            max(s - DateTime.diff(now, at, :second), 0)

          _ ->
            nil
        end
    }
  end

  @doc false
  # How old each piece of a monitor's data is, for the line under "Live
  # ticks & signals". The monitor rebuilds its snapshot only on an
  # underlying tick, and a quiet contract (TLT) can go 30s+ without a
  # changed quote, so a still page is ambiguous. Ages past the monitor's
  # own staleness limit (max_tick_age_ms) are flagged; that is the point
  # at which it stops evaluating. Option tick and quote are omitted for a
  # monitor that has no IBKR data (the Black-Scholes backend).
  def data_ages(snapshot, now) do
    limit_s = div(Map.get(snapshot, :max_tick_age_ms) || 60_000, 1000)

    [
      {"Evaluated", :evaluated_at, "When this snapshot was last rebuilt (on an underlying tick)"},
      {"Option tick", :option_tick_at, "Last IBKR option price/greeks tick"},
      {"Quote", :quote_at, "Last IBKR bid/ask update for the option"}
    ]
    |> Enum.flat_map(fn {label, key, title} ->
      case Map.get(snapshot, key) do
        %DateTime{} = at ->
          age_s = max(DateTime.diff(now, at, :second), 0)
          [%{label: label, age_s: age_s, stale?: age_s > limit_s, title: title}]

        nil when key == :evaluated_at ->
          [%{label: label, age_s: nil, stale?: false, title: title}]

        nil ->
          []
      end
    end)
  end

  defp format_age(nil), do: "never"
  defp format_age(s) when s < 60, do: "#{s}s ago"
  defp format_age(s) when s < 3600, do: "#{div(s, 60)}m #{rem(s, 60)}s ago"
  defp format_age(s), do: "#{div(s, 3600)}h #{div(rem(s, 3600), 60)}m ago"

  defp number(%Decimal{} = d), do: Decimal.to_float(d)
  defp number(n) when is_number(n), do: n
  defp number(_), do: nil

  defp decimal_to_float(%Decimal{} = d), do: Decimal.to_float(d)
  defp decimal_to_float(n) when is_number(n), do: n
  defp decimal_to_float(_), do: nil

  defp money(nil), do: "—"
  defp money(n), do: "$" <> :erlang.float_to_binary(n * 1.0, decimals: 2)

  defp signed_money(nil), do: "—"
  defp signed_money(n) when n < 0, do: "-" <> money(-n)
  defp signed_money(n), do: "+" <> money(n)

  defp signed_class(nil), do: "text-base-content/60"
  defp signed_class(n) when n < 0, do: "text-error"
  defp signed_class(n) when n > 0, do: "text-success"
  defp signed_class(_), do: "text-base-content/60"

  defp direction_class("long"), do: "border-long/40 text-long"
  defp direction_class("short"), do: "border-short/40 text-short"
  defp direction_class(_other), do: "border-base-content/20 text-base-content/60"

  attr :gates, :map, required: true
  attr :row, :map, required: true

  defp gate_panel(assigns) do
    assigns =
      assigns
      |> assign(:failed, Enum.filter(CandidateGates.gate_order(), &(assigns.gates[&1] == :fail)))
      |> assign(:candidate?, CandidateGates.candidate?(assigns.gates))

    ~H"""
    <div id="gate-panel" class="border border-base-300 bg-base-100 p-3">
      <div class="flex items-baseline gap-3 flex-wrap mb-2">
        <div class="font-data text-[11px] uppercase tracking-wider text-base-content/50">
          Gates
        </div>
        <span :if={@candidate?} id="gate-summary" class="text-xs font-data text-success">
          Passes every computed gate
        </span>
        <span :if={not @candidate?} id="gate-summary" class="text-xs font-data text-error">
          Fails {length(@failed)}: {Enum.map_join(@failed, ", ", &gate_short_name/1)}
        </span>
        <span class="text-[11px] font-data text-base-content/50 tabular-nums">
          {@row.n_closes} scored trades · {@row.n_sessions} sessions · lcb95 {format_lcb(@row.lcb95)} R · net {format_pnl(
            @row.realized_pnl
          )}
        </span>
      </div>
      <div class="flex flex-wrap gap-1.5">
        <span
          :for={gate <- CandidateGates.gate_order()}
          id={"gate-#{gate}"}
          data-verdict={@gates[gate]}
          class={[
            "inline-flex items-center gap-1 px-1.5 py-0.5 border text-[11px] font-data",
            gate_chip_class(@gates[gate])
          ]}
          title={"#{CandidateGates.gate_description(gate)} — #{gate_verdict_label(@gates[gate])}"}
        >
          <span class="font-bold">{CandidateGates.gate_letter(gate)}</span>
          {gate_short_name(gate)}
          <span class="opacity-70">{gate_verdict_label(@gates[gate])}</span>
        </span>
      </div>
    </div>
    """
  end

  defp gate_chip_class(:pass), do: "border-success/40 text-success bg-success/10"
  defp gate_chip_class(:fail), do: "border-error/40 text-error bg-error/10"
  defp gate_chip_class(_other), do: "border-base-content/15 text-base-content/40"

  defp gate_verdict_label(:pass), do: "pass"
  defp gate_verdict_label(:fail), do: "fail"
  defp gate_verdict_label(:not_applicable), do: "n/a"
  defp gate_verdict_label(:not_computed), do: "not enough data"

  defp gate_short_name(gate) do
    gate |> CandidateGates.gate_description() |> String.split(":") |> hd()
  end

  defp format_lcb(nil), do: "—"
  defp format_lcb(lcb) when is_float(lcb), do: :erlang.float_to_binary(lcb, decimals: 4)

  defp format_pnl(nil), do: "—"

  defp format_pnl(%Decimal{} = pnl) do
    rounded = Decimal.round(pnl, 0)
    sign = if Decimal.negative?(rounded), do: "−$", else: "$"
    sign <> (rounded |> Decimal.abs() |> Decimal.to_string())
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <div class="flex items-center gap-3 border-b border-base-300 pb-3 mb-4 flex-wrap">
        <.link
          navigate={~p"/strategy_versions"}
          class="p-1 border border-base-content/15 text-base-content/50 hover:border-primary/40 hover:text-primary"
          aria-label="Back to strategy versions"
        >
          <.icon name="hero-arrow-left" class="h-4 w-4" />
        </.link>

        <h1 class="text-xl font-bold uppercase tracking-wide">
          {@version.strategy.name} <span class="text-base-content/40">v{@version.version}</span>
        </h1>

        <.lifecycle_badge stage={@version.lifecycle_stage} />

        <span
          :if={@is_active?}
          class="inline-flex items-center gap-1 px-1.5 py-0.5 border border-success/40 text-success bg-success/10 text-[11px] uppercase tracking-wide font-data"
        >
          <span class="signal-dot relative w-1.5 h-1.5 rounded-full bg-success"></span> Active
        </span>

        <span class={[
          "px-1.5 py-0.5 border text-[11px] uppercase tracking-wide font-data",
          direction_class(@version.direction)
        ]}>
          {@version.direction}
        </span>

        <span class="font-data text-xs text-base-content/40" title={@version.id}>
          {@version.id}
        </span>
        <.copy_uuid_button id="copy-version-id" value={@version.id} title="Copy version ID" />

        <button
          :if={not @is_active?}
          type="button"
          class="px-2 py-1 border border-success/40 text-success bg-success/10 text-[11px] font-data uppercase tracking-wide hover:bg-success/20"
          phx-click="activate"
        >
          Activate
        </button>
        <button
          :if={@is_active?}
          type="button"
          class="px-2 py-1 border border-error/40 text-error bg-error/10 text-[11px] font-data uppercase tracking-wide hover:bg-error/20"
          phx-click="deactivate"
          data-confirm="Deactivate this version? Any open position will be flattened and every running monitor stopped."
        >
          Deactivate
        </button>

        <.retire_button
          stage={@version.lifecycle_stage}
          version_id={@version.id}
          class="px-2 py-1 text-[11px]"
        />

        <button
          :if={next_stage(@version) != nil}
          type="button"
          id="promote-button"
          class="px-2 py-1 border border-primary/40 text-primary bg-primary/10 text-[11px] font-data uppercase tracking-wide hover:bg-primary/20"
          phx-click="promote"
          data-confirm={promote_confirm(next_stage(@version))}
        >
          Promote to {next_stage(@version)}
        </button>
        <span
          :if={@version.lifecycle_stage == "discovery" and is_nil(@version.target_pool_id)}
          class="text-[11px] font-data text-base-content/40"
          title="discovery -> quarantine requires a target pool"
        >
          Set a target pool to promote
        </span>
      </div>

      <.live_component
        module={TrackExperiment.Web.VersionExperiments}
        id="version-experiments"
        version_id={@version.id}
        class="mb-3"
      />

      <.async_result :let={entry} assign={@live_improvements}>
        <LiveImprovementsComponents.panel :if={entry} entries={[entry]} limit={20} />
      </.async_result>

      <div class="flex-1 overflow-y-auto flex flex-col gap-3">
        <.gate_panel :if={@gates} gates={@gates} row={@gate_row} />

        <div class="grid grid-cols-1 md:grid-cols-2 gap-3">
          <div class="border border-warning/40 bg-base-100 p-3">
            <div class="font-data text-[11px] uppercase tracking-wider text-base-content/50 mb-1">
              Entry Rule
            </div>
            <pre class="font-data text-[11px] bg-base-200 border border-base-300 p-2 overflow-x-auto whitespace-pre-wrap">{format_rule(Map.get(@version.rules, "entry"))}</pre>
          </div>

          <div class="border border-warning/40 bg-base-100 p-3">
            <div class="font-data text-[11px] uppercase tracking-wider text-base-content/50 mb-1">
              Exit Rule
            </div>
            <pre class="font-data text-[11px] bg-base-200 border border-base-300 p-2 overflow-x-auto whitespace-pre-wrap">{format_rule(Map.get(@version.rules, "exit"))}</pre>
          </div>
        </div>

        <div class="border border-warning/40 bg-base-100 p-3">
          <div class="font-data text-[11px] uppercase tracking-wider text-base-content/50 mb-1">
            Position Sizing
          </div>

          <div class="mb-2 font-data text-[11px]">
            <span class="text-base-content/50 uppercase tracking-wide">Method</span>
            <span class="ml-2">{Map.get(@version.position_sizing || %{}, "method") || "—"}</span>
            <span
              :if={qty_display(@version.position_sizing)}
              class="ml-2 text-base-content/50 uppercase tracking-wide"
            >
              Qty
            </span>
            <span :if={qty_display(@version.position_sizing)} class="ml-2 tabular-nums">
              {qty_display(@version.position_sizing)}
            </span>
          </div>

          <div class="font-data text-[11px] uppercase tracking-wider text-base-content/50 mb-1">
            Raw Config
          </div>
          <pre class="font-data text-[11px] bg-base-200 border border-base-300 p-2 overflow-x-auto whitespace-pre-wrap">{format_position_sizing(@version.position_sizing)}</pre>
        </div>

        <div
          id="entry-delay-panel"
          class="border border-warning/40 bg-base-100 p-3"
          title="Skip new entries for the first N minutes after the exchange opens. Exits are never delayed."
        >
          <div class="font-data text-[11px] uppercase tracking-wider text-base-content/50 mb-2">
            <.icon name="hero-clock" class="h-4 w-4 mr-1 inline text-primary" /> Entry Delay
          </div>

          <div class="flex flex-wrap items-center gap-3 font-data text-[11px]">
            <form
              id="entry-delay-form"
              phx-submit="set_entry_delay_minutes"
              class="inline-flex items-center gap-1"
            >
              <label for="entry-delay-input" class="sr-only">Min delay override (minutes)</label>
              <input
                type="number"
                id="entry-delay-input"
                name="entry_delay_minutes"
                min="0"
                step="1"
                value={@version.entry_delay_minutes}
                placeholder="—"
                class="input input-xs w-16 font-data text-[11px]"
              />
              <span class="text-base-content/40 uppercase">min delay</span>
              <button
                type="submit"
                class="px-1.5 py-0.5 border border-base-content/15 text-base-content/50 hover:border-primary/40 hover:text-primary uppercase"
              >
                Set
              </button>
            </form>

            <span id="entry-delay-effective">
              <span class="text-base-content/50 uppercase tracking-wide">Effective</span>
              <span class="ml-1 tabular-nums">{@entry_delay_minutes} min</span>
              <span class="ml-1 text-base-content/40">({entry_delay_source_label(@entry_delay_source)})</span>
            </span>

            <span
              :if={@entry_delay_active?}
              id="entry-delay-active"
              class="px-1.5 py-0.5 border border-warning/40 text-warning bg-warning/10 uppercase tracking-wide"
            >
              Delay active — no new entries yet
            </span>
          </div>

          <p class="mt-1 text-[11px] text-base-content/40">
            Blank clears the override. Changes reach running monitors immediately.
          </p>
        </div>

        <div class="border border-warning/40 bg-base-100 p-3">
          <div class="font-data text-[11px] uppercase tracking-wider text-base-content/50 mb-2">
            <.icon name="hero-tag" class="h-4 w-4 mr-1 inline text-primary" /> Tags
          </div>

          <div class="flex flex-wrap items-center gap-2">
            <span
              :for={tag <- @version.tags}
              class="inline-flex items-center gap-1 px-2 py-0.5 border border-secondary/40 bg-secondary/10 text-secondary text-xs"
            >
              {tag.name}
              <button
                type="button"
                phx-click="remove_tag"
                phx-value-tag_id={tag.id}
                title={"Remove #{tag.name}"}
                class="hover:text-error"
              >
                <.icon name="hero-x-mark" class="h-3 w-3" />
              </button>
            </span>

            <form phx-submit="add_tag" class="inline-flex items-center gap-1">
              <label for="add-tag-input" class="sr-only">Add tag</label>
              <input
                type="text"
                id="add-tag-input"
                name="tag_name"
                placeholder="Add tag…"
                autocomplete="off"
                class="input input-xs w-28 font-sans text-xs"
              />
              <button
                type="submit"
                aria-label="Add tag"
                class="px-1.5 py-0.5 border border-base-content/15 text-base-content/50 hover:border-primary/40 hover:text-primary"
              >
                <.icon name="hero-plus" class="h-3 w-3" />
              </button>
            </form>
          </div>
        </div>

        <div
          :if={@version.notes || @editing_notes?}
          class="border border-warning/40 bg-base-100 p-3"
        >
          <div :if={not @editing_notes?}>
            <div class="font-data text-[11px] uppercase tracking-wider text-base-content/50 mb-2 flex items-center justify-between">
              <span>
                <.icon name="hero-document-text" class="h-4 w-4 mr-1 inline text-primary" /> Notes
              </span>
              <button
                type="button"
                phx-click="edit_notes"
                class="normal-case tracking-normal px-1.5 py-0.5 border border-base-content/15 text-base-content/50 hover:border-primary/40 hover:text-primary"
              >
                <.icon name="hero-pencil" class="h-3 w-3 mr-1 inline" /> Edit
              </button>
            </div>
            <p class="text-sm text-base-content/80 whitespace-pre-wrap">{@version.notes}</p>
          </div>

          <form :if={@editing_notes?} phx-submit="save_notes" class="flex flex-col gap-3">
            <div class="flex items-center justify-between">
              <div
                id="notes-field-label"
                class="font-data text-[11px] uppercase tracking-wider text-base-content/50"
              >
                <.icon name="hero-document-text" class="h-4 w-4 mr-1 inline text-primary" /> Notes
              </div>
              <div class="flex items-center gap-2">
                <button
                  type="button"
                  phx-click="cancel_notes"
                  class="px-2 py-1 border border-base-content/15 text-[11px] font-data uppercase tracking-wide text-base-content/50 hover:border-base-content/30"
                >
                  Cancel
                </button>
                <button
                  type="submit"
                  class="px-2 py-1 border border-primary/50 text-primary bg-primary/10 text-[11px] font-data uppercase tracking-wide hover:bg-primary/20"
                >
                  Save
                </button>
              </div>
            </div>
            <textarea
              name="notes"
              rows="3"
              aria-labelledby="notes-field-label"
              class="textarea textarea-sm w-full font-sans text-sm"
              placeholder="Why this strategy exists, at a glance…"
            >{@version.notes}</textarea>
          </form>
        </div>

        <button
          :if={not @editing_notes? and is_nil(@version.notes)}
          type="button"
          phx-click="edit_notes"
          class="self-start px-2 py-1 border border-base-content/15 text-[11px] font-data uppercase tracking-wide text-base-content/50 hover:border-primary/40 hover:text-primary"
        >
          <.icon name="hero-plus" class="h-3.5 w-3.5 mr-1 inline" /> Add Notes
        </button>

        <div :if={@version.target_pool == nil} class="border border-base-300 p-8 text-center">
          <p class="font-data text-sm uppercase tracking-wide text-base-content/40">
            No target pool set — activation is unavailable until one is chosen
          </p>
        </div>

        <div
          :if={@capital_in_use.legs > 0}
          class="font-data text-[11px] text-base-content/60"
          title="Long options are paid in full up front, so this premium is both the cash required and the most these positions can lose."
        >
          <span class="uppercase tracking-wider text-base-content/40">Capital in use:</span>
          {money(@capital_in_use.total)}
          <span class="text-base-content/40">
            across {@capital_in_use.legs} open leg{if @capital_in_use.legs == 1, do: "", else: "s"}
          </span>
        </div>

        <.performance_panel
          sessions={@perf_sessions}
          symbols={@perf_symbols}
          regimes={@perf_regimes}
          symbol_regimes={@perf_symbol_regimes}
        />

        <.member_card :for={entry <- @members} entry={entry} />

        <.recent_fills_panel fills={@recent_fills} total_count={@total_fill_count} />
      </div>
    </Layouts.app>
    """
  end

  attr :sessions, :list, required: true
  attr :symbols, :list, required: true
  attr :regimes, :list, required: true
  attr :symbol_regimes, :list, required: true

  # Realized results over time (one row per New York session, newest
  # first, with running totals), per underlying symbol, per entry regime
  # and per symbol x regime (E[R] = mean net R per trade). Same runs the leaderboard scores; see
  # Sim.VersionPerformance. Refreshed on the gates' cadence, not every
  # tick. Hidden until the version has a scored trade.
  defp performance_panel(assigns) do
    ~H"""
    <div :if={@sessions != []} id="performance-panel" class="border border-base-300 bg-base-100 p-3">
      <div class="font-data text-[11px] uppercase tracking-wider text-base-content/50 mb-2">
        Performance
        <span class="text-base-content/30">
          (net of costs; R = net P&amp;L / risk at entry; sessions by New York entry date)
        </span>
      </div>

      <.perf_group_table
        id="performance-by-symbol"
        title="By symbol"
        rows={@symbols}
        keys={[:symbol]}
      />
      <.perf_group_table
        id="performance-by-regime"
        title="By regime at entry (vol | trend)"
        rows={@regimes}
        keys={[:regime]}
      />
      <.perf_group_table
        id="performance-by-symbol-regime"
        title="By symbol and regime"
        rows={@symbol_regimes}
        keys={[:symbol, :regime]}
      />

      <div class="font-data text-[11px] uppercase tracking-wider text-base-content/40 mb-1">
        By session <span class="text-base-content/30">({length(@sessions)})</span>
      </div>
      <div class="overflow-x-auto max-h-96 overflow-y-auto">
        <table id="performance-by-session" class="font-data text-[11px] w-full">
          <thead>
            <tr class="text-base-content/40 uppercase tracking-wide text-left">
              <th class="pr-3 py-0.5">Session</th>
              <th class="pr-3 py-0.5 text-right">Trades</th>
              <th class="pr-3 py-0.5 text-right">Wins</th>
              <th class="pr-3 py-0.5 text-right">R</th>
              <th class="pr-3 py-0.5 text-right">Net P&amp;L</th>
              <th class="pr-3 py-0.5 text-right">Cum. R</th>
              <th class="pr-3 py-0.5 text-right">Cum. P&amp;L</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- Enum.reverse(@sessions)}>
              <td class="pr-3 py-0.5">{Date.to_iso8601(row.date)}</td>
              <td class="pr-3 py-0.5 text-right tabular-nums">{row.trades}</td>
              <td class="pr-3 py-0.5 text-right tabular-nums">{row.wins}</td>
              <td class={["pr-3 py-0.5 text-right tabular-nums", signed_class(row.r)]}>
                {r3(row.r)}
              </td>
              <td class={["pr-3 py-0.5 text-right tabular-nums", signed_class(row.net_pnl)]}>
                {signed_money(row.net_pnl)}
              </td>
              <td class={["pr-3 py-0.5 text-right tabular-nums", signed_class(row.cum_r)]}>
                {r3(row.cum_r)}
              </td>
              <td class={["pr-3 py-0.5 text-right tabular-nums", signed_class(row.cum_pnl)]}>
                {signed_money(row.cum_pnl)}
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :rows, :list, required: true
  attr :keys, :list, required: true

  # One breakdown table: the grouping columns named by `keys` (:symbol,
  # :regime), then the shared stats from Sim.VersionPerformance.
  defp perf_group_table(assigns) do
    ~H"""
    <div class="font-data text-[11px] uppercase tracking-wider text-base-content/40 mb-1">
      {@title}
    </div>
    <div class="overflow-x-auto mb-3">
      <table id={@id} class="font-data text-[11px] w-full">
        <thead>
          <tr class="text-base-content/40 uppercase tracking-wide text-left">
            <th :for={key <- @keys} class="pr-3 py-0.5">{key_label(key)}</th>
            <th class="pr-3 py-0.5 text-right">Trades</th>
            <th class="pr-3 py-0.5 text-right">Sessions</th>
            <th class="pr-3 py-0.5 text-right">Win %</th>
            <th class="pr-3 py-0.5 text-right" title="Mean net R per trade">E[R]</th>
            <th class="pr-3 py-0.5 text-right">Total R</th>
            <th class="pr-3 py-0.5 text-right">Net P&amp;L</th>
            <th class="pr-3 py-0.5 text-right">Per trade</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows}>
            <td :for={key <- @keys} class="pr-3 py-0.5 font-bold">{Map.get(row, key)}</td>
            <td class="pr-3 py-0.5 text-right tabular-nums">{row.trades}</td>
            <td class="pr-3 py-0.5 text-right tabular-nums">{row.sessions}</td>
            <td class="pr-3 py-0.5 text-right tabular-nums">{pct1(row.win_rate)}</td>
            <td class={["pr-3 py-0.5 text-right tabular-nums", signed_class(row.mean_r)]}>
              {r3(row.mean_r)}
            </td>
            <td class={["pr-3 py-0.5 text-right tabular-nums", signed_class(row.sum_r)]}>
              {r3(row.sum_r)}
            </td>
            <td class={["pr-3 py-0.5 text-right tabular-nums", signed_class(row.net_pnl)]}>
              {signed_money(row.net_pnl)}
            </td>
            <td class="pr-3 py-0.5 text-right tabular-nums">
              {signed_money(row.net_pnl / row.trades)}
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp key_label(:symbol), do: "Symbol"
  defp key_label(:regime), do: "Regime"

  defp r3(nil), do: "—"
  defp r3(x), do: :erlang.float_to_binary(x * 1.0, decimals: 3)

  defp pct1(x), do: :erlang.float_to_binary(x * 100.0, decimals: 0) <> "%"

  attr :fills, :list, required: true
  attr :total_count, :integer, required: true

  # Every entry/exit fill across every target-pool member's contract,
  # most-recent-first — a direct answer to "did a position actually
  # open/close, and what did it fill at," independent of whichever
  # member card the operator happens to be looking at (a fill for a
  # symbol whose card has since gone quiet is still visible here).
  # Hidden entirely when empty rather than showing an empty panel on
  # every version that's never had a fill yet. `total_count` (from
  # Sim.count_fills_for_version/1) is shown alongside the panel's own
  # limit-15 list so an operator can tell whether they're looking at
  # everything or just the most recent slice of a longer history.
  defp recent_fills_panel(assigns) do
    ~H"""
    <div :if={@fills != []} class="border border-warning/40 bg-base-100 p-3">
      <div class="font-data text-[11px] uppercase tracking-wider text-base-content/50 mb-2">
        Recent Fills <span class="text-base-content/30">({length(@fills)} of {@total_count})</span>
      </div>
      <div class="overflow-x-auto">
        <table class="font-data text-[11px] w-full">
          <thead>
            <tr class="text-base-content/40 uppercase tracking-wide text-left">
              <th class="pr-3 py-0.5">Symbol</th>
              <th class="pr-3 py-0.5">Contract</th>
              <th class="pr-3 py-0.5">OCC</th>
              <th class="pr-3 py-0.5">Kind</th>
              <th class="pr-3 py-0.5">Action</th>
              <th class="pr-3 py-0.5 text-right">Qty</th>
              <th class="pr-3 py-0.5 text-right">Price</th>
              <th class="pr-3 py-0.5 text-right" title="Price × 100 shares × qty">Value</th>
              <th class="pr-3 py-0.5 text-right">Fee</th>
              <th class="pr-3 py-0.5">Filled</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={fill <- @fills} class="text-base-content/80 border-t border-base-300/50">
              <td class="pr-3 py-0.5 font-bold">{fill.sim_run.symbol}</td>
              <td class="pr-3 py-0.5 text-base-content/60">
                {format_expiry(fill_contract(fill).expiry)} {Decimal.to_string(
                  fill_contract(fill).strike
                )}{fill_contract(fill).right}
                <span :if={fill.sim_run.structure} class="text-base-content/40">
                  ({Combo.structure_label(fill.sim_run.structure)} leg {fill.leg_index})
                </span>
              </td>
              <td class="pr-3 py-0.5 text-base-content/60">
                <span
                  class="whitespace-pre select-all"
                  title="OCC symbol — click to select, paste into IBKR"
                >{occ_symbol(fill_contract(fill))}</span>
              </td>
              <td class="pr-3 py-0.5 uppercase">{fill.kind}</td>
              <td class="pr-3 py-0.5 uppercase">{fill.action}</td>
              <td class="pr-3 py-0.5 text-right tabular-nums">{fill.quantity}</td>
              <td class="pr-3 py-0.5 text-right tabular-nums">
                ${Decimal.round(fill.fill_price, 2)}
              </td>
              <td class="pr-3 py-0.5 text-right tabular-nums">{dollars(fill_value(fill))}</td>
              <td class="pr-3 py-0.5 text-right tabular-nums text-base-content/50">
                {dollars(fill.commission)}
              </td>
              <td class="pr-3 py-0.5 text-base-content/50">{fill.filled_at}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  # The contract's OCC symbol, for looking it up in IBKR. Padding spaces
  # are significant ("SPY   261120C00770000"), hence whitespace-pre on an
  # inner span holding ONLY the symbol -- on the <td> it would also render
  # the template's own indentation, and select-all would copy it. Same builder IBKRLive subscribes with, so what's shown here is
  # exactly the symbol trading_hub was asked for.
  # Display only: an unbuildable symbol shows "—" rather than crashing
  # the page.
  defp occ_symbol(%{symbol: symbol, expiry: expiry, strike: strike, right: right}) do
    case SimActivator.occ_symbol({symbol, expiry, strike, right}) do
      {:ok, occ} -> occ
      :error -> "—"
    end
  end

  defp occ_symbol(_run), do: "—"

  # A combo monitor's snapshot carries its legs; a single-leg one doesn't.
  defp combo_legs(%{structure: s, legs: [_ | _] = legs}) when is_binary(s), do: legs
  defp combo_legs(_snapshot), do: nil

  defp contract_text(snapshot, nil),
    do: "#{snapshot.expiry} #{Decimal.to_string(snapshot.strike)}#{snapshot.right}"

  defp contract_text(snapshot, legs),
    do:
      "#{snapshot.expiry} #{Combo.legs_label(legs)} #{Combo.structure_label(snapshot.structure)}"

  defp capital_basis(1, _legs), do: "premium paid"
  defp capital_basis(_short, nil), do: "Reg-T margin"
  defp capital_basis(_short, _legs), do: "max loss"

  # The contract a fill was for: a combo leg's own strike/right when the
  # fill names a leg, else the run's contract.
  defp fill_contract(%{leg_index: i, sim_run: %{legs: [_ | _] = legs} = run})
       when is_integer(i) do
    case Enum.find(legs, &(&1.leg_index == i)) do
      nil -> run
      leg -> %{run | expiry: leg.expiry, strike: leg.strike, right: leg.right}
    end
  end

  defp fill_contract(fill), do: fill.sim_run

  # The member header's contract: every leg for a combo run.
  defp run_contract_text(run, snapshot) do
    case snapshot && combo_legs(snapshot) do
      nil -> "#{format_expiry(run.expiry)} #{Decimal.to_string(run.strike)}#{run.right}"
      legs -> "#{format_expiry(run.expiry)} #{Combo.legs_label(legs)}"
    end
  end

  attr :entry, :map, required: true

  defp member_card(assigns) do
    ~H"""
    <div class={[
      "border p-3 bg-base-100",
      cond do
        @entry.running? && @entry.snapshot.ibkr_live_subscribed? == false -> "border-error/60"
        @entry.running? -> "border-success/40"
        true -> "border-base-300"
      end
    ]}>
      <div class="flex items-center justify-between gap-4 flex-wrap mb-2">
        <div class="flex items-center gap-2">
          <span class="font-bold text-lg font-data">{@entry.member.symbol}</span>
          <span class="text-base-content/40 text-sm">{@entry.member.exchange || "—"}</span>

          <span :if={@entry.run} class="font-data text-[11px] text-base-content/50">
            {run_contract_text(@entry.run, @entry.snapshot)}
          </span>

          <span class={[
            "px-1.5 py-0.5 border text-[11px] uppercase tracking-wide font-data",
            if(@entry.running?,
              do: "border-success/40 text-success",
              else: "border-base-content/20 text-base-content/40"
            )
          ]}>
            {if @entry.running?, do: "Running", else: "Not running"}
          </span>

          <span
            :if={@entry.running? && @entry.snapshot.ibkr_live_subscribed? == false}
            class="px-1.5 py-0.5 border border-error/60 text-error bg-error/10 text-[11px] uppercase tracking-wide font-data animate-pulse"
            title="This monitor's real trading_hub subscribe request failed at startup — it is running and evaluating on whatever stale/empty data it already has, not receiving new live ticks."
          >
            No market data
          </span>
        </div>
      </div>

      <div :if={@entry.running?} class="grid grid-cols-1 md:grid-cols-2 gap-4">
        <div>
          <div class="font-data text-[11px] uppercase tracking-wider text-base-content/50 mb-1">
            Live ticks &amp; signals
          </div>

          <div class="font-data text-[11px] text-base-content/50 mb-1 flex flex-wrap gap-x-3">
            <span
              :for={item <- data_ages(@entry.snapshot, DateTime.utc_now())}
              class={if item.stale?, do: "text-error", else: nil}
              title={item.title}
            >
              {item.label} {format_age(item.age_s)}
            </span>
          </div>

          <div :if={map_size(@entry.snapshot.last_snapshot) == 0} class="text-base-content/30 text-sm">
            No signal/tick values received yet
          </div>

          <table
            :if={map_size(@entry.snapshot.last_snapshot) > 0}
            class="font-data text-[11px] w-full"
          >
            <tbody>
              <tr :for={{key, value} <- Enum.sort(@entry.snapshot.last_snapshot)}>
                <td class="text-base-content/40 pr-3 py-0.5">{key}</td>
                <td class="pr-3 py-0.5 tabular-nums">{format_snapshot_value(value)}</td>
              </tr>
            </tbody>
          </table>
        </div>

        <div>
          <div class="font-data text-[11px] uppercase tracking-wider text-base-content/50 mb-1">
            Position
          </div>

          <div class="font-data text-[11px] text-base-content/60 mb-1">
            {@entry.position.contract}
            <span
              class="whitespace-pre select-all text-base-content/40"
              title="OCC symbol — click to select, paste into IBKR"
            >{@entry.position.occ}</span>
          </div>

          <div
            :if={@entry.snapshot.position_open? && @entry.position.structure}
            class="font-data text-[11px] text-base-content/40 mb-1"
          >
            {if Combo.direction(@entry.position.structure) == "long",
              do: "Prices below are the combo's NET debit per share (all legs together).",
              else: "Prices below are the combo's NET credit per share (short legs less long legs)."}
          </div>

          <div :if={not @entry.snapshot.position_open?} class="text-base-content/30 text-sm">
            Flat — watching this contract for an entry
          </div>

          <div
            :if={@entry.snapshot.position_open?}
            class="border border-base-300 bg-base-200/40 p-2"
          >
            <div class="flex items-baseline justify-between gap-3 mb-1">
              <span class={[
                "px-1.5 py-0.5 border text-[11px] uppercase tracking-wide font-data",
                direction_class((@entry.run && @entry.run.direction) || @entry.fallback_direction)
              ]}>
                {(@entry.run && @entry.run.direction) || @entry.fallback_direction}
              </span>
              <span class={[
                "font-data text-lg tabular-nums",
                signed_class(@entry.position.unrealized)
              ]}>
                {signed_money(@entry.position.unrealized)}
                <span :if={@entry.position.unrealized_pct} class="text-[11px]">
                  ({:erlang.float_to_binary(@entry.position.unrealized_pct * 1.0, decimals: 1)}%)
                </span>
              </span>
            </div>

            <table class="font-data text-[11px] w-full">
              <tbody>
                <tr>
                  <td class="text-base-content/40 pr-3 py-0.5">Entry</td>
                  <td class="pr-3 py-0.5 tabular-nums">
                    {money(@entry.position.entry)} × {format_qty(@entry.position.qty)}
                  </td>
                </tr>
                <tr :if={@entry.position.cost_to_buy}>
                  <td class="text-base-content/40 pr-3 py-0.5">{@entry.position.cost_label}</td>
                  <td class="pr-3 py-0.5 tabular-nums">
                    {money(@entry.position.cost_to_buy)}
                    <span class="text-base-content/40">
                      = {money(@entry.position.entry)} × {@entry.position.multiplier} × {format_qty(
                        @entry.position.qty
                      )}
                    </span>
                    <span
                      :if={@entry.position.capital && @entry.position.cost_label == "Cost to buy"}
                      class="text-base-content/40"
                    >
                      · capital at risk
                    </span>
                  </td>
                </tr>
                <tr :if={@entry.position.capital && @entry.position.cost_label != "Cost to buy"}>
                  <td class="text-base-content/40 pr-3 py-0.5">Capital at risk</td>
                  <td class="pr-3 py-0.5 tabular-nums">
                    {money(@entry.position.capital)}
                    <span class="text-base-content/40">({@entry.position.capital_basis})</span>
                  </td>
                </tr>
                <tr :if={@entry.position.entry_fee}>
                  <td class="text-base-content/40 pr-3 py-0.5">Entry fee</td>
                  <td class="pr-3 py-0.5 tabular-nums">{money(@entry.position.entry_fee)}</td>
                </tr>
                <tr>
                  <td class="text-base-content/40 pr-3 py-0.5">Mark</td>
                  <td class="pr-3 py-0.5 tabular-nums">
                    {money(@entry.position.mark)}
                    <span :if={@entry.position.mark_basis} class="text-base-content/40">
                      ({@entry.position.mark_basis})
                    </span>
                  </td>
                </tr>
                <tr :if={@entry.position.bid || @entry.position.ask}>
                  <td class="text-base-content/40 pr-3 py-0.5">Bid / Ask</td>
                  <td class="pr-3 py-0.5 tabular-nums">
                    {money(@entry.position.bid)} / {money(@entry.position.ask)}
                  </td>
                </tr>
                <tr>
                  <td class="text-base-content/40 pr-3 py-0.5">Underlying</td>
                  <td class="pr-3 py-0.5 tabular-nums">{money(@entry.position.underlying)}</td>
                </tr>
                <tr :if={@entry.position.held_minutes}>
                  <td class="text-base-content/40 pr-3 py-0.5">Held</td>
                  <td class="pr-3 py-0.5 tabular-nums">
                    {@entry.position.held_minutes} min
                    <span
                      :if={
                        @entry.position.hold_remaining_seconds &&
                          @entry.position.hold_remaining_seconds > 0
                      }
                      class="text-base-content/40"
                    >
                      · rule exit allowed in {div(@entry.position.hold_remaining_seconds, 60)} min
                    </span>
                  </td>
                </tr>
                <tr :if={@entry.entry_fill}>
                  <td class="text-base-content/40 pr-3 py-0.5">Entered</td>
                  <td class="pr-3 py-0.5">{@entry.entry_fill.filled_at}</td>
                </tr>
                <tr :if={is_nil(@entry.position.entry)}>
                  <td class="pr-3 py-0.5" colspan="2">
                    <span class="text-base-content/30 normal-case">
                      Entry price/qty pending — this contract's own
                      <span class="font-data">SimRun</span>
                      hasn't loaded yet (a real position, briefly open on a fast-oscillating signal).
                    </span>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>

          <.last_closed_run
            :if={not @entry.snapshot.position_open? and @entry.last_closed_run}
            run={@entry.last_closed_run}
            class="mt-2 font-data text-[11px]"
          />
        </div>
      </div>

      <.last_closed_run
        :if={not @entry.running? and @entry.last_closed_run}
        run={@entry.last_closed_run}
        class="font-data text-[11px]"
      />

      <div
        :if={not @entry.running? and is_nil(@entry.last_closed_run)}
        class="text-base-content/30 text-sm"
      >
        No monitor running for this symbol — activate the strategy above.
      </div>
    </div>
    """
  end

  attr :run, :map, required: true
  attr :class, :string, default: nil

  # Shown both inline in a running member's "Position" column (while
  # flat, with no currently-open run) and standalone for a non-running
  # member with trade history — same summary either way, so this is one
  # component rather than the markup living twice in render/1.
  # Per-share prices alone hide what a trade cost: an option quote is
  # per share and one contract is 100 shares. This shows the dollar
  # round trip -- cost to buy, proceeds, gross, fees, net, return on the
  # capital tied up -- from Sim.TradeCost.
  defp last_closed_run(assigns) do
    assigns = assign(assigns, :cost, TradingOptionsSim.Sim.TradeCost.summary(assigns.run))

    ~H"""
    <div class={@class}>
      <div>
        <span class="text-base-content/40">Last closed:</span>
        <span :if={@run.exit_price}>
          <span :if={@run.entry_price}>${Decimal.round(@run.entry_price, 2)} →</span>
          ${Decimal.round(@run.exit_price, 2)}
          <span class="text-base-content/40">
            {if @run.structure, do: "net per share", else: "per share"}
          </span>
        </span>
        <span :if={is_nil(@run.exit_price)} class="text-base-content/50">
          Closed without an entry ({@run.exit_reason})
        </span>
      </div>
      <div :if={@run.exit_price && @cost.cost_to_buy} class="text-base-content/70">
        {if @run.direction == "short", do: "Credit", else: "Cost"} {dollars(@cost.cost_to_buy)}
        <span class="text-base-content/40">
          ({@cost.contracts} × {@run.multiplier || 100} sh)
        </span>
        → {if @run.direction == "short", do: "buyback", else: "proceeds"} {dollars(@cost.proceeds)} · gross
        <span class={pnl_class(@cost.gross_pnl)}>{signed_dollars(@cost.gross_pnl)}</span>
        · fees {dollars(@cost.fees)}
        <span :if={@cost.spread_paid} class="text-base-content/40">
          (spread paid {dollars(@cost.spread_paid)})
        </span>
        · net <span class={pnl_class(@cost.net_pnl)}>{signed_dollars(@cost.net_pnl)}</span>
        <span :if={@cost.return_pct} class={pnl_class(@cost.return_pct)}>
          ({Decimal.to_string(@cost.return_pct)}% on capital)
        </span>
        <span :if={@cost.hold_minutes} class="text-base-content/40">
          · {@cost.hold_minutes} min
        </span>
      </div>
    </div>
    """
  end

  # What a fill moved in cash: the per-share price × the contract's
  # multiplier × contracts.
  defp fill_value(fill) do
    fill.fill_price
    |> Decimal.mult(fill.sim_run.multiplier || 100)
    |> Decimal.mult(fill.quantity)
  end

  defp dollars(nil), do: "—"
  defp dollars(%Decimal{} = d), do: "$" <> (d |> Decimal.round(2) |> Decimal.to_string(:normal))

  defp signed_dollars(nil), do: "—"

  defp signed_dollars(%Decimal{} = d) do
    if Decimal.negative?(d), do: "-" <> dollars(Decimal.abs(d)), else: "+" <> dollars(d)
  end

  defp pnl_class(nil), do: "text-base-content/60"

  defp pnl_class(pnl) do
    case Decimal.compare(pnl, Decimal.new(0)) do
      :lt -> "text-error"
      :gt -> "text-success"
      :eq -> "text-base-content/60"
    end
  end
end
