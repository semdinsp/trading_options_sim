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
    {:ok, {raw, token}} = Sim.create_api_token("mcp-exp-writer", ["mcp:write", "strategies:read"])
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

    # No until: the library's last-closed-session default, like a snapshot.
    local = DateTime.utc_now() |> DateTime.shift_zone!("America/New_York")
    today = DateTime.to_date(local)

    last_closed =
      if Time.compare(DateTime.to_time(local), ~T[16:15:00]) == :lt,
        do: Date.add(today, -1),
        else: today

    assert call(raw, session, "preview_experiment", %{"experiment" => "mcp-exp-test"}) =~
             Date.to_iso8601(last_closed)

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
    # The actor is the token's subject (its id), never a tool argument.
    assert exp.proposed_by == token.id
    assert exp.requested_by == token.id
    assert Enum.all?(TrackExperiment.list_events(exp), &(&1.actor == token.id))
    assert TrackExperiment.protected?(b.id)

    assert call(raw, session, "get_experiment", %{"experiment" => "mcp-exp-test"}) =~ "proposed"
    listed = call(raw, session, "list_experiments", %{"status" => "running"})
    assert listed =~ "mcp-exp-test"
    assert listed =~ "latest_snapshot"
    refute listed =~ "decision_counts"

    # After a snapshot, the list carries its summary.
    assert call(raw, session, "snapshot_experiment", %{"experiment" => "mcp-exp-test"}) =~
             "sessions"

    assert call(raw, session, "list_experiments", %{"status" => "running"}) =~ "decision_counts"
  end

  test "downgrade_version refuses to retire a running experiment's arm" do
    a = version("MCP Arm A")
    b = version("MCP Arm B")

    {:ok, exp} =
      TrackExperiment.create_experiment(%{
        slug: "mcp-arm-guard",
        title: "guard",
        kind: "paired_ab",
        arms: [
          %{label: "A", role: "control", strategy_version_id: a.id},
          %{label: "B", role: "treatment", control: "A", strategy_version_id: b.id}
        ]
      })

    {:ok, exp} = TrackExperiment.start(exp, actor: "test")
    {:ok, {raw, _}} = Sim.create_api_token("mcp-arm-guard", ["mcp:write"])
    session = open_session(raw)

    body = call(raw, session, "downgrade_version", %{"version_id" => b.id, "to" => "retired"})
    assert body =~ "mcp-arm-guard"
    assert Sim.get_strategy_version!(b.id).lifecycle_stage == "discovery"

    {:ok, _} = TrackExperiment.abort(exp, "done", actor: "test")

    assert call(raw, session, "downgrade_version", %{"version_id" => b.id, "to" => "retired"}) =~
             "retired"

    assert Sim.get_strategy_version!(b.id).lifecycle_stage == "retired"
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

  test "bad input gets an error reply and the session keeps working" do
    a = version("MCP Bad A")
    b = version("MCP Bad B")
    {:ok, {raw, _}} = Sim.create_api_token("mcp-exp-bad", ["mcp:write", "strategies:read"])
    session = open_session(raw)

    assert call(raw, session, "get_experiment", %{"experiment" => "no-such-exp"}) =~ "not_found"

    assert call(raw, session, "create_experiment", %{
             "slug" => "bad-date",
             "title" => "t",
             "kind" => "paired_ab",
             "compare_from" => "12/01/2026"
           }) =~ "dates must be YYYY-MM-DD"

    # A spec the adapter can't compute is a draft that can't start.
    assert call(raw, session, "create_experiment", %{
             "slug" => "bad-metric",
             "title" => "t",
             "kind" => "paired_ab",
             "analysis_spec" => %{"metric" => "pnl"},
             "arms" => [
               %{"label" => "A", "role" => "control", "strategy_version_id" => a.id},
               %{
                 "label" => "B",
                 "role" => "treatment",
                 "control" => "A",
                 "strategy_version_id" => b.id
               }
             ]
           }) =~ "draft"

    assert call(raw, session, "start_experiment", %{"experiment" => "bad-metric"}) =~
             "unsupported_spec"

    assert TrackExperiment.get_experiment!("bad-metric").status == "draft"

    assert TrackExperiment.get_experiment("bad-date") == nil

    # A started experiment whose spec the adapter can't compute (registered
    # outside MCP): the readout raises, the tool replies with an error, and
    # the same session still answers the next call.
    {:ok, exp} =
      TrackExperiment.create_experiment(%{
        slug: "raises",
        title: "raises",
        kind: "paired_ab",
        analysis_spec: %{metric: "pnl"},
        arms: [
          %{label: "A", role: "control", strategy_version_id: a.id},
          %{label: "B", role: "treatment", control: "A", strategy_version_id: b.id}
        ]
      })

    assert call(raw, session, "preview_experiment", %{"experiment" => "raises", "until" => "bad"}) =~
             "until must be YYYY-MM-DD"

    assert call(raw, session, "preview_experiment", %{"experiment" => "raises"}) =~ "raised"

    assert call(raw, session, "amend_experiment", %{"experiment" => "raises", "message" => "x"}) =~
             "bad_status"

    assert call(raw, session, "note_experiment", %{"experiment" => "raises", "message" => ""}) =~
             "message must be"

    assert call(raw, session, "list_experiments", %{}) =~ "raises"
    assert TrackExperiment.get_experiment!(exp.id).status == "draft"
  end
end
