defmodule TradingOptionsSim.MCP.Tools.AmendExperiment do
  @moduledoc """
  `amend_experiment`: TrackExperiment over MCP (see `TradingOptionsSim.MCP.Experiments`).
  Write tool: requires `"mcp:write"`, rate-limited per token; the actor is the token's subject.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["mcp:write"]

  alias TradingOptionsSim.MCP.Experiments

  @impl true
  def description do
    """
    Records an amendment on a started experiment without changing its locked pre-registration (e.g. "arm C's version was redeployed on 12-03; runs before then count").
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
      "amend_experiment",
      fn ->
        with :ok <- Experiments.check_message(params[:message]),
             {:ok, exp} <- Experiments.fetch(params[:experiment]),
             :ok <- started(exp),
             {:ok, ev} <-
               TrackExperiment.amend(exp, params[:message], actor: Experiments.actor(frame)),
             do: {:ok, %{event: Experiments.event(ev)}}
      end,
      write: true
    )
  end

  # An amendment annotates a locked pre-registration: only a running or
  # ready experiment has one that is still being judged.
  defp started(%{status: s}) when s in ["running", "ready"], do: :ok

  defp started(%{status: s}),
    do: {:error, "amend needs a running or ready experiment (it is #{s}); use note_experiment"}
end
