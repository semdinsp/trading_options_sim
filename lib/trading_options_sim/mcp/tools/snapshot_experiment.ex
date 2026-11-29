defmodule TradingOptionsSim.MCP.Tools.SnapshotExperiment do
  @moduledoc """
  `snapshot_experiment`: TrackExperiment over MCP (see `TradingOptionsSim.MCP.Experiments`).
  Write tool: requires `"mcp:write"`, rate-limited per token; the actor is the token's subject.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["mcp:write"]

  alias TradingOptionsSim.MCP.Experiments

  @impl true
  def description do
    """
    Computes and STORES a readout snapshot of a running or ready experiment (through the last New York session that has closed: today after 16:15 ET, otherwise yesterday). The first snapshot that meets the decision floors moves it to ready. Concluded and aborted experiments refuse; use `preview_experiment` instead.
    """
  end

  schema do
    field :experiment, :string, required: true, description: "Experiment slug or id"
  end

  @impl true
  def execute(params, frame) do
    Experiments.reply(
      frame,
      "snapshot_experiment",
      fn ->
        with {:ok, exp} <- Experiments.fetch(params[:experiment]),
             {:ok, snap} <-
               TrackExperiment.snapshot(exp,
                 until: Experiments.last_closed_session_ny(),
                 actor: Experiments.actor(frame)
               ),
             do:
               {:ok,
                %{
                  computed_at: snap.computed_at,
                  ready: snap.ready,
                  sessions: snap.sessions,
                  report: snap.report
                }}
      end,
      write: true,
      timeout_ms: Experiments.readout_timeout_ms()
    )
  end
end
