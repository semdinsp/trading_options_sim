defmodule TradingOptionsSim.MCP.Tools.CreateExperiment do
  @moduledoc """
  `create_experiment`: TrackExperiment over MCP (see `TradingOptionsSim.MCP.Experiments`).
  Write tool: requires `"mcp:write"`, rate-limited per token; the actor is the token's subject.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["mcp:write"]

  alias TradingOptionsSim.MCP.Experiments

  @impl true
  def description do
    """
    Creates a DRAFT experiment with its arms and tags; nothing is locked or judged until `start_experiment`. `arms` is a list of objects: `label`, `role` (control | treatment | baseline), `strategy_version_id`, and for a treatment `control` (the control arm's label), optional `group` and `change_description`. `analysis_spec` is the pre-registered readout (metric "r", cost_basis "net", session_timezone, session_date_from entry|exit, session_aggregate sum|mean, session_alignment pair|all_arms, empty_session skip|zero, level p90|p95, distribution z|t, min_sessions, decision_looks e.g. [10, 20], ...). Use empty_session "zero" for filter or gating treatments. The library defaults apply to anything left out.
    """
  end

  schema do
    field :slug, :string, required: true, description: "Unique slug, e.g. stop-ab-2026-11-27"
    field :title, :string, required: true

    field :kind, :string,
      required: true,
      description: "paired_ab | grid | randomized_split | screen | observational"

    field :hypothesis, :string, required: false
    field :objective, :string, required: false
    field :notes, :string, required: false

    field :compare_from, :string,
      required: false,
      description: "First session date (YYYY-MM-DD); default: the session after start"

    field :analysis_spec, :map, required: false
    field :arms, {:list, :map}, required: false
    field :tags, {:list, :string}, required: false
    field :parent_experiment_id, :string, required: false
  end

  @impl true
  def execute(params, frame) do
    Experiments.reply(
      frame,
      "create_experiment",
      fn ->
        with {:ok, compare_from} <- date(params[:compare_from]) do
          attrs =
            params
            |> Map.take([
              :slug,
              :title,
              :kind,
              :hypothesis,
              :objective,
              :notes,
              :analysis_spec,
              :arms,
              :tags,
              :parent_experiment_id
            ])
            |> Map.put(:compare_from, compare_from)
            |> Map.put(:requested_by, Experiments.actor(frame))
            |> Map.reject(fn {_k, v} -> is_nil(v) end)

          with {:ok, exp} <-
                 TrackExperiment.create_experiment(attrs, actor: Experiments.actor(frame)),
               do: {:ok, %{experiment: Experiments.experiment(exp)}}
        end
      end,
      write: true
    )
  end

  defp date(nil), do: {:ok, nil}
  defp date(""), do: {:ok, nil}

  defp date(s) when is_binary(s) do
    case Date.from_iso8601(s) do
      {:ok, d} -> {:ok, d}
      _ -> {:error, "dates must be YYYY-MM-DD"}
    end
  end
end
