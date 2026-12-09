defmodule TradingOptionsSim.SimReactivator do
  @moduledoc """
  Restarts `ContractMonitor`s for every `StrategyVersion` with at least
  one open `SimRun` on application start, AND again any time
  `TradingOptionsSim.MonitorSupervisor` itself restarts thereafter —
  ported near-verbatim from `trading_live`'s own `StrategyReactivator`
  (confirmed by reading that module directly), adapted to this app's
  `SimActivator`/`SimRun` shape.

  `SimActivator.activate/1` is otherwise only called from a manual
  dashboard action — `ContractMonitor`s are in-memory `DynamicSupervisor`
  children with no persistence of their own, so without this, any
  restart (crash, deploy, or a plain `mix phx.server` restart) silently
  drops every active strategy's monitors while its `SimRun`s stay
  "open" in the DB forever: no ticks get evaluated, nothing ever exits
  the position, and nothing logs an error because there's no crash,
  just an empty `MonitorSupervisor` — confirmed live 2026-09-15: two
  activated SPY option strategies sat with open runs and zero running
  monitors for hours across two separate `iex -S mix phx.server`
  restarts during this same session, discovered only because the new
  `StrategyVersionDetailLive` page showed "Not running" for a version
  the list pages still called "Active".

  ## Reacting to a MonitorSupervisor restart, not just app boot

  A one-shot boot task only covers a *new* `trading_options_sim`
  process starting fresh. It does NOT cover `MonitorSupervisor` itself
  crashing and restarting mid-run while the app keeps running — see
  `trading_live.StrategyReactivator`'s own moduledoc for the exact
  incident that made this matter there (a burst of monitor crashes
  exceeding the supervisor's restart intensity, wiping every monitor at
  once with the boot-time pass having already run hours earlier).
  Handled the identical way: monitor `MonitorSupervisor`'s pid
  (`Process.monitor/1`, re-armed after every `:DOWN`) and re-run the
  same reactivation pass whenever it goes down — `SimActivator.activate/1`
  is idempotent (guarded by `ContractMonitor.whereis/2`, a no-op against
  an already-running monitor for the same `{strategy_version_id,
  contract_key}`), so running it redundantly alongside the boot-time
  pass is safe.

  ### Re-arming only once the new supervisor exists

  The `:DOWN` arrives while `TradingOptionsSim.Supervisor` is still
  restarting `MonitorSupervisor`, so the name is often unregistered at
  that moment. Until 2026-12-09 the handler looked the name up right
  away, found nothing, and never monitored the new supervisor: the next
  crash went unseen. That is how two outages that day ended with 106/481
  and then 16/788 monitors and no reactivation log line. The handler now
  polls (`:await_supervisor`) until the new supervisor is registered,
  monitors it, and only then runs the pass. A `:DOWN` whose ref is not
  the current supervisor monitor is ignored.

  The pass after a restart waits `:supervisor_settle_ms` (2 s by
  default) first, so it does not start monitors into a supervisor that
  is still crash-looping.

  ## Checking the pass

  `SimActivator.activate/1` logs and carries on when a monitor fails to
  start, so a pass can "succeed" and still leave versions with no
  monitor. After every pass, active versions with no registered monitor
  (not counting versions awaiting a hub-lookup retry, or without a
  target pool) are re-activated on their own, with backoff from
  `:missing_retry_base_ms` (15 s, doubling). After `@max_attempts` an
  error names the versions still missing.

  ## Releasing lines a previous process left on trading_hub

  A minute after each pass, `TradingOptionsSim.Pricing.HubLineSweep`
  releases this app's tag on hub option lines no local listener holds:
  an abrupt stop skips `IBKRLive.terminate/2`, so the old process's lines
  would otherwise stay subscribed forever.

  ## Retry on failure

  Each reactivation pass is wrapped in `rescue`/`catch` and retried up
  to `@max_attempts` times with a short fixed delay — matches
  `trading_live`'s own reasoning: for the boot-time pass specifically
  (running inside `init/1` via `handle_continue/2`), an uncaught
  exception would either crash-loop the whole app supervision tree, or
  succeed silently on the supervisor's own automatic restart with no
  log explaining why the first attempt failed. After `@max_attempts`
  failures, logs at `:error` and gives up — an operator can always fall
  back to `StrategyVersionsLive`'s per-version Activate button, which
  this module itself calls through `SimActivator.activate/1`.
  """

  use GenServer
  require Logger

  alias TradingOptionsSim.Sim
  alias TradingOptionsSim.SimActivator

  @max_attempts 5
  @retry_delay_ms 2_000

  # Per-version retries after trading_hub failed to ANSWER a contract
  # lookup (SimActivator's :hub_unavailable) -- distinct from the
  # whole-pass retries above, which handle a pass that raised. Backoff
  # doubles from the base: 30s, 60s, 120s, 240s, 480s by default.
  @max_version_attempts 5
  @default_version_retry_base_ms 30_000

  # After a reactivation pass, the hub line sweep (HubLineSweep) runs this
  # much later. `config :trading_options_sim, :hub_line_sweep_delay_ms`
  # overrides it; `:disabled` turns it off.
  @default_line_sweep_delay_ms 60_000

  # See "Re-arming only once the new supervisor exists" above.
  @default_supervisor_settle_ms 2_000
  @await_poll_ms 200

  # See "Checking the pass" above: 15s, 30s, 60s, 120s by default.
  @default_missing_retry_base_ms 15_000

  def start_link(_args \\ []) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @doc """
  Re-activates `version_id` later, with backoff, because some pool
  member's contract lookup went unanswered (a busy or unreachable hub),
  not because the contract doesn't exist. Called by
  `SimActivator.activate/1`. A no-op while a retry for that version is
  already pending, and a no-op when this process isn't running (tests
  run without it).
  """
  @spec retry_later(String.t()) :: :ok
  def retry_later(version_id), do: GenServer.cast(__MODULE__, {:retry_later, version_id})

  @impl true
  def init(_args) do
    {:ok, %{attempt: 1, trigger: :boot, pending: %{}, supervisor_ref: nil},
     {:continue, :reactivate}}
  end

  @impl true
  def handle_cast({:retry_later, version_id}, state) do
    pending = Map.get(state, :pending, %{})

    if Map.has_key?(pending, version_id) do
      {:noreply, state}
    else
      schedule_version_retry(version_id, 1)
      {:noreply, Map.put(state, :pending, Map.put(pending, version_id, 1))}
    end
  end

  @impl true
  def handle_continue(:reactivate, state), do: await_supervisor(state)

  @impl true
  def handle_info({:retry, attempt}, state) do
    do_reactivate(%{state | attempt: attempt})
  end

  def handle_info(:await_supervisor, state), do: await_supervisor(state)

  def handle_info({:reactivate_missing, attempt}, state) do
    missing = missing_versions(state)
    Enum.each(missing, &SimActivator.activate/1)
    check_complete(state, attempt)
  rescue
    error -> retry_missing(state, attempt, Exception.message(error))
  catch
    kind, reason -> retry_missing(state, attempt, Exception.format(kind, reason))
  end

  # Best effort: a sweep that raises is logged, never allowed to restart
  # this process (and with it a whole reactivation pass).
  def handle_info(:sweep_hub_lines, state) do
    _ = TradingOptionsSim.Pricing.HubLineSweep.release_orphans()
    {:noreply, state}
  rescue
    error ->
      Logger.warning("SimReactivator: hub line sweep raised #{Exception.message(error)}")
      {:noreply, state}
  end

  def handle_info({:retry_version, version_id}, state) do
    pending = Map.get(state, :pending, %{})
    attempt = Map.get(pending, version_id, 1)
    pending = Map.delete(pending, version_id)

    pending =
      case retry_version(version_id) do
        :done ->
          pending

        :still_unanswered when attempt < @max_version_attempts ->
          schedule_version_retry(version_id, attempt + 1)
          Map.put(pending, version_id, attempt + 1)

        :still_unanswered ->
          Logger.error(
            "SimReactivator: contract lookups for version #{version_id} still unanswered " <>
              "after #{@max_version_attempts} retries -- giving up; re-activate it manually"
          )

          pending
      end

    {:noreply, Map.put(state, :pending, pending)}
  end

  # MonitorSupervisor restarted (crash, or its own restart-intensity
  # limit was exceeded and TradingOptionsSim.Supervisor brought it back
  # empty — see this module's own moduledoc) — treat it exactly like a
  # fresh boot: every dynamically-started child it had is gone, nothing
  # else repopulates it. `pending` hub-lookup retries are kept.
  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{supervisor_ref: ref} = state) do
    Logger.warning(
      "SimReactivator: MonitorSupervisor went down (#{inspect(reason)}) — " <>
        "reactivating all active strategy versions' monitors once it is back"
    )

    Process.send_after(
      self(),
      :await_supervisor,
      setting(:supervisor_settle_ms, @default_supervisor_settle_ms)
    )

    {:noreply, %{state | supervisor_ref: nil, trigger: :supervisor_restart}}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}

  # Monitors the supervisor and runs a pass once it is registered; until
  # then polls. Never looks the name up just once (see the moduledoc).
  defp await_supervisor(state) do
    case Process.whereis(supervisor_name()) do
      nil ->
        Process.send_after(self(), :await_supervisor, @await_poll_ms)
        {:noreply, state}

      pid ->
        do_reactivate(%{state | supervisor_ref: Process.monitor(pid), attempt: 1})
    end
  end

  # Test seam: the name watched for restarts. Monitors are always started
  # under TradingOptionsSim.MonitorSupervisor itself.
  defp supervisor_name do
    Application.get_env(
      :trading_options_sim,
      :reactivator_supervisor_name,
      TradingOptionsSim.MonitorSupervisor
    )
  end

  # Non-negative integer setting, else the default.
  defp setting(key, default) do
    case Application.get_env(:trading_options_sim, key) do
      ms when is_integer(ms) and ms >= 0 -> ms
      _ -> default
    end
  end

  # Active versions with no monitor registered, not counting versions
  # whose hub lookups are being retried or that have no target pool
  # (activate/1 refuses those). Registry keys of other process kinds are
  # not {binary, _}, hence the is_binary guard.
  defp missing_versions(state) do
    running =
      TradingOptionsSim.MonitorRegistry
      |> Registry.select([{{{:"$1", :_}, :_, :_}, [{:is_binary, :"$1"}], [:"$1"]}])
      |> MapSet.new()

    pending = Map.get(state, :pending, %{})

    Enum.reject(Sim.list_active_strategy_versions(), fn version ->
      is_nil(version.target_pool_id) or MapSet.member?(running, version.id) or
        Map.has_key?(pending, version.id)
    end)
  end

  defp check_complete(state, attempt) do
    case missing_versions(state) do
      [] ->
        {:noreply, state}

      missing when attempt < @max_attempts ->
        Logger.warning(
          "SimReactivator: #{length(missing)} active versions have no monitor after pass " <>
            "#{attempt}/#{@max_attempts}; retrying them: #{ids(missing)}"
        )

        schedule_missing_retry(attempt)
        {:noreply, state}

      missing ->
        Logger.error(
          "SimReactivator: #{length(missing)} active versions still have no monitor after " <>
            "#{@max_attempts} passes — re-activate them manually: #{ids(missing)}"
        )

        {:noreply, state}
    end
  end

  defp retry_missing(state, attempt, message) do
    Logger.warning("SimReactivator: retrying versions without monitors raised #{message}")

    if attempt < @max_attempts, do: schedule_missing_retry(attempt)
    {:noreply, state}
  end

  defp schedule_missing_retry(attempt) do
    base = setting(:missing_retry_base_ms, @default_missing_retry_base_ms)

    Process.send_after(
      self(),
      {:reactivate_missing, attempt + 1},
      base * Integer.pow(2, attempt - 1)
    )
  end

  defp ids(versions) do
    {shown, rest} = Enum.split(versions, 20)
    text = Enum.map_join(shown, ", ", & &1.id)
    if rest == [], do: text, else: text <> " (+#{length(rest)} more)"
  end

  # :done once no member is left unanswered -- or the version was
  # deactivated or deleted meanwhile, when there's nothing to retry.
  defp retry_version(version_id) do
    version = TradingOptionsSim.Repo.get(TradingOptionsSim.Sim.StrategyVersion, version_id)

    # Gone, deactivated or soft-deleted meanwhile: nothing to retry. (A
    # hard delete used to raise here and be counted as "still
    # unanswered" until the retries ran out.)
    if is_nil(version) or is_nil(version.activated_at) or not is_nil(version.deactivated_at) or
         not is_nil(version.deleted_at) do
      :done
    else
      case SimActivator.activate_report(version) do
        {:ok, _pids, _unsubscribed, []} ->
          Logger.info("SimReactivator: version #{version_id} fully activated on retry")
          :done

        {:ok, _pids, _unsubscribed, _transient} ->
          :still_unanswered

        {:error, _reason} ->
          :done
      end
    end
  rescue
    error ->
      Logger.warning("SimReactivator: retry of #{version_id} raised #{inspect(error)}")
      :still_unanswered
  end

  # Release hub option lines a previous process left behind (see
  # HubLineSweep). Delayed so the hub isn't asked while every listener is
  # still pinning its contract; listeners are registered by then, since
  # activate/1 starts them synchronously. Only one sweep is pending at a
  # time: a second pass inside the delay reuses it.
  defp schedule_line_sweep do
    delay =
      Application.get_env(
        :trading_options_sim,
        :hub_line_sweep_delay_ms,
        @default_line_sweep_delay_ms
      )

    case Process.get(:hub_line_sweep_timer) do
      ref when is_reference(ref) ->
        if Process.read_timer(ref), do: :ok, else: start_line_sweep_timer(delay)

      _ ->
        start_line_sweep_timer(delay)
    end
  end

  # Never raises: a bad setting must not fail the reactivation pass it
  # runs in. Anything but a non-negative integer (or :disabled) is
  # treated as unset.
  defp start_line_sweep_timer(:disabled), do: :ok

  defp start_line_sweep_timer(delay) when is_integer(delay) and delay >= 0 do
    Process.put(:hub_line_sweep_timer, Process.send_after(self(), :sweep_hub_lines, delay))
  end

  defp start_line_sweep_timer(_invalid), do: start_line_sweep_timer(@default_line_sweep_delay_ms)

  defp schedule_version_retry(version_id, attempt) do
    base =
      Application.get_env(
        :trading_options_sim,
        :version_retry_base_ms,
        @default_version_retry_base_ms
      )

    Process.send_after(self(), {:retry_version, version_id}, base * Integer.pow(2, attempt - 1))
  end

  defp do_reactivate(state) do
    versions = Sim.list_active_strategy_versions()

    Logger.info(
      "SimReactivator: reactivating monitors for #{length(versions)} active strategy versions " <>
        "(trigger: #{state.trigger}, attempt #{state.attempt}/#{@max_attempts})"
    )

    Enum.each(versions, &SimActivator.activate/1)
    schedule_line_sweep()

    check_complete(state, 1)
  rescue
    error -> handle_failure(state, Exception.format(:error, error, __STACKTRACE__))
  catch
    kind, reason -> handle_failure(state, Exception.format(kind, reason, __STACKTRACE__))
  end

  defp handle_failure(state, formatted_error) do
    if state.attempt < @max_attempts do
      Logger.warning(
        "SimReactivator: reactivation attempt #{state.attempt}/#{@max_attempts} failed, " <>
          "retrying in #{@retry_delay_ms}ms: #{formatted_error}"
      )

      Process.send_after(self(), {:retry, state.attempt + 1}, @retry_delay_ms)
      {:noreply, state}
    else
      Logger.error(
        "SimReactivator: reactivation failed after #{@max_attempts} attempts, giving up " <>
          "— use StrategyVersionsLive's per-version Activate button to recover manually: " <>
          formatted_error
      )

      {:noreply, state}
    end
  end
end
