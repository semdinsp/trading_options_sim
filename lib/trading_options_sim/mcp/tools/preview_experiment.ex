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
    Computes an experiment's readout now without storing it (any status): per-arm session stats, each treatment's paired difference against its control with its bound and decision, group results, health warnings. `until` defaults to today's New York session date, so a session that has closed today is included; pass an earlier date to look back.
    """
  end

  schema do
    field :experiment, :string, required: true, description: "Experiment slug or id"

    field :until, :string,
      required: false,
      description: "Last session date to include (YYYY-MM-DD; default today, New York)"
  end

  @impl true
  def execute(params, frame) do
    Experiments.reply(frame, "preview_experiment", fn ->
      with {:ok, exp} <- Experiments.fetch(params[:experiment]),
           {:ok, until} <- until(params[:until]) do
        with {:ok, report} <- TrackExperiment.preview(exp, until: until),
             do: {:ok, %{report: report}}
      end
    end)
  end

  defp until(nil), do: {:ok, Experiments.today_ny()}
  defp until(""), do: {:ok, Experiments.today_ny()}

  defp until(s) when is_binary(s) do
    case Date.from_iso8601(s) do
      {:ok, d} -> {:ok, d}
      _ -> {:error, "until must be YYYY-MM-DD"}
    end
  end
end
