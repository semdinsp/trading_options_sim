defmodule TradingOptionsSim.MCP.Tools.ListExperiments do
  @moduledoc """
  `list_experiments`: TrackExperiment over MCP (see `TradingOptionsSim.MCP.Experiments`).
  Read-only, requires `"strategies:read"`.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["strategies:read"]

  alias TradingOptionsSim.MCP.Experiments

  @impl true
  def description do
    """
    Lists experiments (newest first) with their arms and tags. Filter by `status` (draft, running, ready, concluded, aborted), experiment `tag`, `kind` (paired_ab, grid, randomized_split, screen, observational) or `search` (title, slug, hypothesis).
    """
  end

  schema do
    field :status, :string,
      required: false,
      description: "draft | running | ready | concluded | aborted"

    field :tag, :string, required: false, description: "Experiment tag name"

    field :kind, :string,
      required: false,
      description: "paired_ab | grid | randomized_split | screen | observational"

    field :search, :string, required: false, description: "Substring of title, slug or hypothesis"
    field :limit, :integer, required: false, description: "Max rows (default 500)"
  end

  @impl true
  def execute(params, frame) do
    Experiments.reply(frame, "list_experiments", fn ->
      filters =
        for k <- [:status, :tag, :kind, :search, :limit],
            v = params[k],
            v not in [nil, ""],
            do: {k, v}

      {:ok,
       %{
         experiments:
           Enum.map(TrackExperiment.list_experiments(filters), &Experiments.experiment/1)
       }}
    end)
  end
end
