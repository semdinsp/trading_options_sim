defmodule TradingOptionsSim.MCP.Tools.ProposeExperimentConclusion do
  @moduledoc """
  `propose_experiment_conclusion`: TrackExperiment over MCP (see `TradingOptionsSim.MCP.Experiments`).
  Write tool: requires `"mcp:write"`, rate-limited per token; the actor is the token's subject.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["mcp:write"]

  alias TradingOptionsSim.MCP.Experiments

  @impl true
  def description do
    """
    Stores a PROPOSED conclusion on a running or ready experiment for the user to accept or override in the UI. It does not change the status: concluding is the user's call and is not available over MCP. `outcome`: adopted | dropped | no_difference | inconclusive.
    """
  end

  schema do
    field :experiment, :string, required: true, description: "Experiment slug or id"

    field :outcome, :string,
      required: true,
      description: "adopted | dropped | no_difference | inconclusive"

    field :conclusion, :string, required: true, description: "The evidence and reasoning"
  end

  @impl true
  def execute(params, frame) do
    Experiments.reply(
      frame,
      "propose_experiment_conclusion",
      fn ->
        with {:ok, exp} <- Experiments.fetch(params[:experiment]),
             {:ok, exp} <-
               TrackExperiment.propose_conclusion(
                 exp,
                 %{outcome: params[:outcome], conclusion: params[:conclusion]},
                 actor: Experiments.actor(frame)
               ),
             do: {:ok, %{experiment: Experiments.experiment(exp)}}
      end,
      write: true
    )
  end
end
