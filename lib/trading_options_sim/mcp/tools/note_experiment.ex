defmodule TradingOptionsSim.MCP.Tools.NoteExperiment do
  @moduledoc """
  `note_experiment`: TrackExperiment over MCP (see `TradingOptionsSim.MCP.Experiments`).
  Write tool: requires `"mcp:write"`, rate-limited per token; the actor is the token's subject.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["mcp:write"]

  alias TradingOptionsSim.MCP.Experiments

  @impl true
  def description do
    """
    Appends a free note to an experiment's event log.
    """
  end

  schema do
    field :experiment, :string, required: true, description: "Experiment slug or id"
    field :message, :string, required: true
  end

  @impl true
  def execute(params, frame) do
    Experiments.reply(
      frame,
      "note_experiment",
      fn ->
        with :ok <- Experiments.check_message(params[:message]),
             {:ok, exp} <- Experiments.fetch(params[:experiment]),
             {:ok, ev} <-
               TrackExperiment.note(exp, params[:message], actor: Experiments.actor(frame)),
             do: {:ok, %{event: Experiments.event(ev)}}
      end,
      write: true
    )
  end
end
