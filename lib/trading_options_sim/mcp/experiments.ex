defmodule TradingOptionsSim.MCP.Experiments do
  @moduledoc """
  Shared plumbing for the experiment MCP tools (`list_experiments`,
  `get_experiment`, `preview_experiment`, `create_experiment`,
  `start_experiment`, `snapshot_experiment`, `amend_experiment`,
  `note_experiment`, `propose_experiment_conclusion`).

  `conclude`, `abort` and `import_experiment` are deliberately not
  exposed: ending an experiment is the user's call, made in the UI. The
  actor recorded on every write is the token's subject
  (`Frame.subject/1`), never a tool argument.
  """

  alias Anubis.MCP.Error
  alias Anubis.Server.{Frame, Response}
  alias TradingOptionsSim.MCP.CallGuard
  alias TrackExperiment.Schemas.{Arm, Event, Experiment}

  @session_tz "America/New_York"
  # Readouts scan sim_runs for every arm; give them more than CallGuard's
  # 5 s default so a large grid can still be read over MCP.
  @readout_timeout_ms 30_000
  # US options close at 16:00 ET; runs are final a few minutes later.
  @session_closed_at ~T[16:15:00]
  @max_message_length 4_000

  @doc "Timeout for preview/snapshot calls."
  def readout_timeout_ms, do: @readout_timeout_ms

  @doc "Longest amendment or note message accepted."
  def max_message_length, do: @max_message_length

  @doc "The token's subject, recorded as the actor."
  def actor(frame), do: Frame.subject(frame) || "anonymous"

  @doc "Today's New York session date (so readouts include the closed session)."
  def today_ny,
    do: DateTime.utc_now() |> DateTime.shift_zone!(@session_tz) |> DateTime.to_date()

  @doc """
  The last New York session that has closed: today after 16:15 ET,
  otherwise yesterday. Stored snapshots use this so a session still
  trading never counts toward the decision floors.
  """
  def last_closed_session_ny(now \\ DateTime.utc_now()) do
    ny = DateTime.shift_zone!(now, @session_tz)
    today = DateTime.to_date(ny)

    if Time.compare(DateTime.to_time(ny), @session_closed_at) == :lt,
      do: Date.add(today, -1),
      else: today
  end

  @doc "`{:ok, date}`; `{:ok, default}` for nil or an empty string; or an error naming `field`."
  def parse_date(value, default, field \\ "dates")
  def parse_date(nil, default, _field), do: {:ok, default}
  def parse_date("", default, _field), do: {:ok, default}

  def parse_date(s, _default, field) when is_binary(s) do
    case Date.from_iso8601(s) do
      {:ok, d} -> {:ok, d}
      _ -> {:error, "#{field} must be YYYY-MM-DD"}
    end
  end

  @doc """
  The analysis spec must use a metric `TradingOptionsSim.ExperimentOutcomes`
  can compute; otherwise every readout of the started experiment would fail.
  """
  def check_spec(nil), do: :ok

  def check_spec(spec) when is_map(spec) do
    metric = spec["metric"] || spec[:metric] || "r"
    basis = spec["cost_basis"] || spec[:cost_basis] || "net"

    if metric == "r" and basis == "net",
      do: :ok,
      else:
        {:error,
         "unsupported metric #{inspect(metric)} / cost_basis #{inspect(basis)}: only \"r\" on \"net\""}
  end

  def check_spec(_), do: {:error, "analysis_spec must be an object"}

  @doc "Rejects an empty or over-long amendment/note message."
  def check_message(m)
      when is_binary(m) and byte_size(m) > 0 and byte_size(m) <= @max_message_length,
      do: :ok

  def check_message(_),
    do: {:error, "message must be 1..#{@max_message_length} bytes"}

  @doc """
  Runs `fun` under `CallGuard` (timeout) and, for writes, the per-token
  rate limit. `fun` returns `{:ok, body}` or `{:error, reason}`; a raise
  inside it becomes an error reply rather than an exit that would end
  the caller's MCP session. `opts`: `:write`, `:timeout_ms`.
  """
  def reply(frame, tool, fun, opts \\ []) do
    if opts[:write] && CallGuard.rate_limited?(actor(frame), tool) do
      {:error, Error.execution("rate limit exceeded for #{tool}"), frame}
    else
      guarded = fn ->
        try do
          fun.()
        rescue
          e -> {:error, {:raised, Exception.message(e)}}
        end
      end

      case CallGuard.run(guarded, Keyword.get(opts, :timeout_ms, 5_000)) do
        {:ok, body} ->
          {:reply, Response.json(Response.tool(), json(body)), frame}

        {:error, :timeout} ->
          {:error, Error.execution("#{tool} timed out"), frame}

        {:error, reason} ->
          {:error, Error.execution("#{tool} failed: #{describe(reason)}"), frame}
      end
    end
  end

  @doc """
  The experiment by id or slug: `{:ok, exp}`, `{:error, {:not_found, id_or_slug}}`,
  or `{:error, :experiment_required}` when none was given.
  """
  def fetch(id_or_slug) when is_binary(id_or_slug) do
    case TrackExperiment.get_experiment(id_or_slug) do
      nil -> {:error, {:not_found, id_or_slug}}
      exp -> {:ok, exp}
    end
  end

  def fetch(_), do: {:error, :experiment_required}

  @doc "A JSON-safe summary of an experiment and its arms."
  def experiment(%Experiment{} = e) do
    labels = Map.new(e.arms || [], &{&1.id, &1.label})

    %{
      id: e.id,
      slug: e.slug,
      title: e.title,
      kind: e.kind,
      status: e.status,
      objective: e.objective,
      hypothesis: e.hypothesis,
      compare_from: e.compare_from,
      started_at: e.started_at,
      ready_at: e.ready_at,
      concluded_at: e.concluded_at,
      outcome: e.outcome,
      conclusion: e.conclusion,
      learning: e.learning,
      proposed_outcome: e.proposed_outcome,
      proposed_conclusion: e.proposed_conclusion,
      proposed_by: e.proposed_by,
      notes: e.notes,
      imported: e.imported,
      analysis_spec: e.analysis_spec && Map.from_struct(e.analysis_spec),
      tags: tag_names(e),
      arms: Enum.map(e.arms || [], &arm(&1, labels))
    }
  end

  defp arm(%Arm{} = a, labels) do
    %{
      label: a.label,
      role: a.role,
      group: a.group,
      control: labels[a.control_arm_id],
      strategy_version_id: a.strategy_version_id,
      change_description: a.change_description
    }
  end

  @doc "A JSON-safe event."
  def event(%Event{} = ev),
    do: %{kind: ev.kind, actor: ev.actor, message: ev.message, data: ev.data, at: ev.inserted_at}

  defp tag_names(%Experiment{tags: tags}) when is_list(tags), do: Enum.map(tags, & &1.name)
  defp tag_names(_), do: []

  @doc "Round-trips a term through JSON so dates, atoms and tuples are safe to send."
  def json(term), do: term |> sanitize() |> Jason.encode!() |> Jason.decode!()

  defp sanitize(%Date{} = d), do: Date.to_iso8601(d)
  defp sanitize(%DateTime{} = d), do: DateTime.to_iso8601(d)
  defp sanitize(%NaiveDateTime{} = d), do: NaiveDateTime.to_iso8601(d)
  defp sanitize(%Decimal{} = d), do: Decimal.to_string(d)
  defp sanitize(%Ecto.Association.NotLoaded{}), do: nil
  defp sanitize(%MapSet{} = s), do: s |> MapSet.to_list() |> sanitize()
  defp sanitize(%_{} = s), do: s |> Map.from_struct() |> Map.drop([:__meta__]) |> sanitize()

  defp sanitize(m) when is_map(m),
    do: Map.new(m, fn {k, v} -> {key(k), sanitize(v)} end)

  defp sanitize(l) when is_list(l), do: Enum.map(l, &sanitize/1)
  defp sanitize(t) when is_tuple(t), do: t |> Tuple.to_list() |> sanitize()
  defp sanitize(v), do: v

  defp key(%Date{} = d), do: Date.to_iso8601(d)
  defp key(k) when is_atom(k) or is_binary(k), do: k
  defp key(k), do: inspect(k)

  defp describe(%Ecto.Changeset{} = cs) do
    Ecto.Changeset.traverse_errors(cs, fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {k, v}, acc -> String.replace(acc, "%{#{k}}", to_string(v)) end)
    end)
    |> inspect()
  end

  defp describe(reason), do: inspect(reason)
end
