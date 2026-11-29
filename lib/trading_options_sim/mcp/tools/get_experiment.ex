defmodule TradingOptionsSim.MCP.Tools.GetExperiment do
  @moduledoc """
  `get_experiment`: TrackExperiment over MCP (see `TradingOptionsSim.MCP.Experiments`).
  Read-only, requires `"strategies:read"`.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["strategies:read"]

  alias TradingOptionsSim.MCP.Experiments

  @impl true
  def description do
    """
    One experiment by slug or id: its pre-registration, arms (with each treatment's control), tags, the latest stored snapshot's report and the 20 most recent events.
    """
  end

  schema do
    field :experiment, :string, required: true, description: "Experiment slug or id"
  end

  @impl true
  def execute(params, frame) do
    Experiments.reply(frame, "get_experiment", fn ->
      with {:ok, exp} <- Experiments.fetch(params[:experiment]) do
        snap = TrackExperiment.latest_snapshot(exp)

        {:ok,
         %{
           experiment: Experiments.experiment(exp),
           latest_snapshot:
             snap &&
               %{
                 computed_at: snap.computed_at,
                 ready: snap.ready,
                 sessions: snap.sessions,
                 report: snap.report
               },
           events:
             exp
             |> TrackExperiment.list_events()
             |> Enum.take(20)
             |> Enum.map(&Experiments.event/1)
         }}
      end
    end)
  end
end
