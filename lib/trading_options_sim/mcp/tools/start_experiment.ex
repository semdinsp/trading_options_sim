defmodule TradingOptionsSim.MCP.Tools.StartExperiment do
  @moduledoc """
  `start_experiment`: TrackExperiment over MCP (see `TradingOptionsSim.MCP.Experiments`).
  Write tool: requires `"mcp:write"`, rate-limited per token; the actor is the token's subject.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["mcp:write"]

  alias TradingOptionsSim.MCP.Experiments

  @impl true
  def description do
    """
    Starts a draft experiment: checks every treatment has a control, sets compare_from (if unset) to the next New York session, refuses a spec this app's adapter can't compute or an arm whose version is missing, retired or deleted, and locks the pre-registration (hypothesis, arms, analysis_spec). After this, record changes with `amend_experiment`; a design change needs a new linked experiment.
    """
  end

  schema do
    field :experiment, :string, required: true, description: "Experiment slug or id"
  end

  @impl true
  def execute(params, frame) do
    Experiments.reply(
      frame,
      "start_experiment",
      fn ->
        with {:ok, exp} <- Experiments.fetch(params[:experiment]),
             {:ok, exp} <- TrackExperiment.start(exp, actor: Experiments.actor(frame)),
             do: {:ok, %{experiment: Experiments.experiment(exp)}}
      end,
      write: true
    )
  end
end
