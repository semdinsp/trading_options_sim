defmodule TradingOptionsSim.MCP.Tools.PreviewExperiment do
  @moduledoc """
  `preview_experiment`: TrackExperiment over MCP (see `TradingOptionsSim.MCP.Experiments`).
  Read-only, requires `"strategies:read"`.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["strategies:read"]

  alias TradingOptionsSim.MCP.Experiments

  @impl true
  def description do
    """
    Computes an experiment's readout now without storing it (any status): per-arm session stats, each treatment's paired difference against its control with its bound and decision, group results, health warnings. `until` defaults to the last closed New York session (today once 16:15 New York has passed, otherwise yesterday), the same window a stored snapshot uses, so a partial session never skews the look; pass a date to look back, or today's date to include the session in progress.
    """
  end

  schema do
    field :experiment, :string, required: true, description: "Experiment slug or id"

    field :until, :string,
      required: false,
      description:
        "Last session date to include (YYYY-MM-DD; default the last closed New York session)"
  end

  @impl true
  def execute(params, frame) do
    Experiments.reply(
      frame,
      "preview_experiment",
      fn ->
        with {:ok, exp} <- Experiments.fetch(params[:experiment]),
             {:ok, until} <-
               Experiments.parse_date(params[:until], :last_closed, "until") do
          with {:ok, report} <- TrackExperiment.preview(exp, until: until),
               do: {:ok, %{report: report}}
        end
      end,
      timeout_ms: Experiments.readout_timeout_ms()
    )
  end
end
