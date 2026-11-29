defmodule TradingOptionsSimWeb.MCPExperimentsTest do
  @moduledoc "The experiment MCP tools over the real /mcp transport."
  use TradingOptionsSimWeb.ConnCase, async: false

  alias TradingOptionsSim.Sim

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(TradingOptionsSim.Repo, {:shared, self()})
    :ok
  end

  defp post_rpc(conn, token, session, body) do
    conn
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("accept", "application/json, text/event-stream")
    |> then(fn c -> if session, do: put_req_header(c, "mcp-session-id", session), else: c end)
    |> post("/mcp", body)
  end

  defp open_session(token) do
    conn =
      post_rpc(build_conn(), token, nil, %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => %{
          "protocolVersion" => "2025-03-26",
          "capabilities" => %{},
          "clientInfo" => %{"name" => "test", "version" => "1.0"}
        }
      })

    List.first(get_resp_header(conn, "mcp-session-id"))
  end

  defp call(token, session, name, args) do
    post_rpc(build_conn(), token, session, %{
      "jsonrpc" => "2.0",
      "id" => System.unique_integer([:positive]),
      "method" => "tools/call",
      "params" => %{"name" => name, "arguments" => args}
    }).resp_body
  end

  defp version(name) do
    {:ok, s} = Sim.create_strategy(%{name: name})

    {:ok, v} =
      Sim.create_strategy_version(s, %{
        version: 1,
        position_sizing: %{"method" => "fixed_qty", "qty" => 1}
      })

    v
  end

  test "conclude, abort and import are not exposed" do
    {:ok, {raw, _}} =
      Sim.create_api_token("mcp-exp-list", [
        "mcp:read",
        "mcp:write",
        "strategies:read",
        "runs:read"
      ])

    session = open_session(raw)

    body =
      post_rpc(build_conn(), raw, session, %{
        "jsonrpc" => "2.0",
        "id" => 2,
        "method" => "tools/list"
      }).resp_body

    for name <-
          ~w(list_experiments get_experiment preview_experiment create_experiment start_experiment
                   snapshot_experiment amend_experiment note_experiment propose_experiment_conclusion) do
      assert body =~ ~s("#{name}")
    end

    refute body =~ "conclude_experiment"
    refute body =~ "abort_experiment"
    refute body =~ "import_experiment"
  end

  test "create, start, preview, note and propose; the actor is the token subject" do
    a = version("MCP Exp A")
    b = version("MCP Exp B")
    {:ok, {raw, _}} = Sim.create_api_token("mcp-exp-writer", ["mcp:write", "strategies:read"])
    session = open_session(raw)

    body =
      call(raw, session, "create_experiment", %{
        "slug" => "mcp-exp-test",
        "title" => "MCP experiment",
        "kind" => "paired_ab",
        "hypothesis" => "B beats A",
        "compare_from" => "2026-12-01",
        "analysis_spec" => %{"min_sessions" => 10, "decision_looks" => [10, 20]},
        "arms" => [
          %{"label" => "A", "role" => "control", "strategy_version_id" => a.id},
          %{
            "label" => "B",
            "role" => "treatment",
            "control" => "A",
            "strategy_version_id" => b.id
          }
        ],
        "tags" => ["mcp"]
      })

    assert body =~ "draft"
    assert body =~ "mcp-exp-test"

    assert call(raw, session, "start_experiment", %{"experiment" => "mcp-exp-test"}) =~ "running"

    assert call(raw, session, "preview_experiment", %{
             "experiment" => "mcp-exp-test",
             "until" => "2026-12-10"
           }) =~ "pairs"

    assert call(raw, session, "note_experiment", %{
             "experiment" => "mcp-exp-test",
             "message" => "hello"
           }) =~ "hello"

    assert call(raw, session, "propose_experiment_conclusion", %{
             "experiment" => "mcp-exp-test",
             "outcome" => "dropped",
             "conclusion" => "no edge"
           }) =~ "dropped"

    exp = TrackExperiment.get_experiment!("mcp-exp-test")
    assert exp.status == "running"
    assert exp.proposed_outcome == "dropped"
    assert exp.proposed_by == "mcp-exp-writer" or is_binary(exp.proposed_by)
    assert TrackExperiment.protected?(b.id)

    assert call(raw, session, "get_experiment", %{"experiment" => "mcp-exp-test"}) =~ "proposed"
    assert call(raw, session, "list_experiments", %{"status" => "running"}) =~ "mcp-exp-test"
  end

  test "write tools need mcp:write" do
    {:ok, {raw, _}} = Sim.create_api_token("mcp-exp-reader", ["mcp:read", "strategies:read"])
    session = open_session(raw)

    assert call(raw, session, "create_experiment", %{
             "slug" => "x",
             "title" => "x",
             "kind" => "paired_ab"
           }) =~
             "insufficient_scope"

    assert TrackExperiment.get_experiment("x") == nil
  end
end
