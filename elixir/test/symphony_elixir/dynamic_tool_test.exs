defmodule SymphonyElixir.Codex.DynamicToolTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Codex.DynamicTool

  test "tool_specs advertises the observability tools alongside linear_graphql" do
    specs = DynamicTool.tool_specs()

    assert Enum.map(specs, & &1["name"]) == [
             "linear_graphql",
             "query_logs",
             "query_metrics",
             "query_traces"
           ]

    assert %{
             "description" => description,
             "inputSchema" => %{
               "properties" => %{
                 "query" => _,
                 "variables" => _
               },
               "required" => ["query"],
               "type" => "object"
             },
             "name" => "linear_graphql"
           } = Enum.find(specs, &(&1["name"] == "linear_graphql"))

    assert description =~ "Linear"

    assert %{
             "inputSchema" => %{
               "properties" => properties
             }
           } = Enum.find(specs, &(&1["name"] == "query_logs"))

    assert properties == %{
             "limit" => %{
               "description" => properties["limit"]["description"],
               "maximum" => 50,
               "minimum" => 1,
               "type" => "integer"
             },
             "scope" => %{
               "description" => properties["scope"]["description"],
               "enum" => ["session", "issue"],
               "type" => "string"
             }
           }
  end

  test "unsupported tools return a failure payload with the supported tool list" do
    response = DynamicTool.execute("not_a_real_tool", %{})

    assert response["success"] == false

    assert [
             %{
               "type" => "inputText",
               "text" => text
             }
           ] = response["contentItems"]

    assert Jason.decode!(text) == %{
             "error" => %{
               "message" => ~s(Unsupported dynamic tool: "not_a_real_tool".),
               "supportedTools" => [
                 "linear_graphql",
                 "query_logs",
                 "query_metrics",
                 "query_traces"
               ]
             }
           }
  end

  test "linear_graphql returns successful GraphQL responses as tool text" do
    test_pid = self()

    response =
      DynamicTool.execute(
        "linear_graphql",
        %{
          "query" => "query Viewer { viewer { id } }",
          "variables" => %{"includeTeams" => false}
        },
        linear_client: fn query, variables, opts ->
          send(test_pid, {:linear_client_called, query, variables, opts})
          {:ok, %{"data" => %{"viewer" => %{"id" => "usr_123"}}}}
        end
      )

    assert_received {:linear_client_called, "query Viewer { viewer { id } }", %{"includeTeams" => false}, []}

    assert response["success"] == true

    assert [
             %{
               "type" => "inputText",
               "text" => text
             }
           ] = response["contentItems"]

    assert Jason.decode!(text) == %{"data" => %{"viewer" => %{"id" => "usr_123"}}}
  end

  test "linear_graphql accepts a raw GraphQL query string" do
    test_pid = self()

    response =
      DynamicTool.execute(
        "linear_graphql",
        "  query Viewer { viewer { id } }  ",
        linear_client: fn query, variables, opts ->
          send(test_pid, {:linear_client_called, query, variables, opts})
          {:ok, %{"data" => %{"viewer" => %{"id" => "usr_456"}}}}
        end
      )

    assert_received {:linear_client_called, "query Viewer { viewer { id } }", %{}, []}
    assert response["success"] == true
  end

  test "linear_graphql ignores legacy operationName arguments" do
    test_pid = self()

    response =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "query Viewer { viewer { id } }", "operationName" => "Viewer"},
        linear_client: fn query, variables, opts ->
          send(test_pid, {:linear_client_called, query, variables, opts})
          {:ok, %{"data" => %{"viewer" => %{"id" => "usr_789"}}}}
        end
      )

    assert_received {:linear_client_called, "query Viewer { viewer { id } }", %{}, []}
    assert response["success"] == true
  end

  test "linear_graphql passes multi-operation documents through unchanged" do
    test_pid = self()

    query = """
    query Viewer { viewer { id } }
    query Teams { teams { nodes { id } } }
    """

    response =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => query},
        linear_client: fn forwarded_query, variables, opts ->
          send(test_pid, {:linear_client_called, forwarded_query, variables, opts})
          {:ok, %{"errors" => [%{"message" => "Must provide operation name if query contains multiple operations."}]}}
        end
      )

    assert_received {:linear_client_called, forwarded_query, %{}, []}
    assert forwarded_query == String.trim(query)
    assert response["success"] == false
  end

  test "linear_graphql rejects blank raw query strings even when using the default client" do
    response = DynamicTool.execute("linear_graphql", "   ")

    assert response["success"] == false

    assert [
             %{
               "text" => text
             }
           ] = response["contentItems"]

    assert Jason.decode!(text) == %{
             "error" => %{
               "message" => "`linear_graphql` requires a non-empty `query` string."
             }
           }
  end

  test "linear_graphql marks GraphQL error responses as failures while preserving the body" do
    response =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "mutation BadMutation { nope }"},
        linear_client: fn _query, _variables, _opts ->
          {:ok, %{"errors" => [%{"message" => "Unknown field `nope`"}], "data" => nil}}
        end
      )

    assert response["success"] == false

    assert [
             %{
               "type" => "inputText",
               "text" => text
             }
           ] = response["contentItems"]

    assert Jason.decode!(text) == %{
             "data" => nil,
             "errors" => [%{"message" => "Unknown field `nope`"}]
           }
  end

  test "linear_graphql marks atom-key GraphQL error responses as failures" do
    response =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "query Viewer { viewer { id } }"},
        linear_client: fn _query, _variables, _opts ->
          {:ok, %{errors: [%{message: "boom"}], data: nil}}
        end
      )

    assert response["success"] == false
  end

  test "linear_graphql validates required arguments before calling Linear" do
    response =
      DynamicTool.execute(
        "linear_graphql",
        %{"variables" => %{"commentId" => "comment-1"}},
        linear_client: fn _query, _variables, _opts ->
          flunk("linear client should not be called when arguments are invalid")
        end
      )

    assert response["success"] == false

    assert [
             %{
               "type" => "inputText",
               "text" => text
             }
           ] = response["contentItems"]

    assert Jason.decode!(text) == %{
             "error" => %{
               "message" => "`linear_graphql` requires a non-empty `query` string."
             }
           }

    blank_query =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "   "},
        linear_client: fn _query, _variables, _opts ->
          flunk("linear client should not be called when the query is blank")
        end
      )

    assert blank_query["success"] == false
  end

  test "linear_graphql rejects invalid argument types" do
    response =
      DynamicTool.execute(
        "linear_graphql",
        [:not, :valid],
        linear_client: fn _query, _variables, _opts ->
          flunk("linear client should not be called when arguments are invalid")
        end
      )

    assert response["success"] == false

    assert [
             %{
               "text" => text
             }
           ] = response["contentItems"]

    assert Jason.decode!(text) == %{
             "error" => %{
               "message" => "`linear_graphql` expects either a GraphQL query string or an object with `query` and optional `variables`."
             }
           }
  end

  test "linear_graphql rejects invalid variables" do
    response =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "query Viewer { viewer { id } }", "variables" => ["bad"]},
        linear_client: fn _query, _variables, _opts ->
          flunk("linear client should not be called when variables are invalid")
        end
      )

    assert response["success"] == false

    assert [
             %{
               "text" => text
             }
           ] = response["contentItems"]

    assert Jason.decode!(text) == %{
             "error" => %{
               "message" => "`linear_graphql.variables` must be a JSON object when provided."
             }
           }
  end

  test "linear_graphql formats transport and auth failures" do
    missing_token =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "query Viewer { viewer { id } }"},
        linear_client: fn _query, _variables, _opts -> {:error, :missing_linear_api_token} end
      )

    assert missing_token["success"] == false

    assert [
             %{
               "text" => missing_token_text
             }
           ] = missing_token["contentItems"]

    assert Jason.decode!(missing_token_text) == %{
             "error" => %{
               "message" => "Symphony is missing Linear auth. Set `linear.api_key` in `WORKFLOW.md` or export `LINEAR_API_KEY`."
             }
           }

    status_error =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "query Viewer { viewer { id } }"},
        linear_client: fn _query, _variables, _opts -> {:error, {:linear_api_status, 503}} end
      )

    assert [
             %{
               "text" => status_error_text
             }
           ] = status_error["contentItems"]

    assert Jason.decode!(status_error_text) == %{
             "error" => %{
               "message" => "Linear GraphQL request failed with HTTP 503.",
               "status" => 503
             }
           }

    request_error =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "query Viewer { viewer { id } }"},
        linear_client: fn _query, _variables, _opts -> {:error, {:linear_api_request, :timeout}} end
      )

    assert [
             %{
               "text" => request_error_text
             }
           ] = request_error["contentItems"]

    assert Jason.decode!(request_error_text) == %{
             "error" => %{
               "message" => "Linear GraphQL request failed before receiving a successful response.",
               "reason" => ":timeout"
             }
           }
  end

  test "linear_graphql formats unexpected failures from the client" do
    response =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "query Viewer { viewer { id } }"},
        linear_client: fn _query, _variables, _opts -> {:error, :boom} end
      )

    assert response["success"] == false

    assert [
             %{
               "text" => text
             }
           ] = response["contentItems"]

    assert Jason.decode!(text) == %{
             "error" => %{
               "message" => "Linear GraphQL tool execution failed.",
               "reason" => ":boom"
             }
           }
  end

  test "linear_graphql falls back to inspect for non-JSON payloads" do
    response =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "query Viewer { viewer { id } }"},
        linear_client: fn _query, _variables, _opts -> {:ok, :ok} end
      )

    assert response["success"] == true

    assert [
             %{
               "text" => ":ok"
             }
           ] = response["contentItems"]
  end

  test "query_logs returns scoped log lines with active issue/session context" do
    test_pid = self()

    response =
      DynamicTool.execute(
        "query_logs",
        %{"scope" => "session", "limit" => 2},
        context: %{
          issue_id: "issue-123",
          issue_identifier: "TER-24",
          session_id: "thread-1-turn-1",
          workspace: "/tmp/TER-24"
        },
        log_reader: fn request, context ->
          send(test_pid, {:log_reader_called, request, context})

          {:ok,
           %{
             log_file: "/tmp/symphony.log",
             lines: [
               "[info] session_id=thread-1-turn-1 issue_identifier=TER-24 started",
               "[warn] session_id=thread-1-turn-1 issue_identifier=TER-24 failed"
             ]
           }}
        end
      )

    assert_received {:log_reader_called, log_request, log_context}
    assert %{scope: "session", limit: 2, log_file: _log_file} = log_request

    assert %{
             issue_id: "issue-123",
             issue_identifier: "TER-24",
             session_id: "thread-1-turn-1"
           } = log_context

    assert response["success"] == true

    assert decode_tool_payload(response) == %{
             "context" => %{
               "issue_id" => "issue-123",
               "issue_identifier" => "TER-24",
               "session_id" => "thread-1-turn-1",
               "workspace" => "/tmp/TER-24"
             },
             "lineCount" => 2,
             "lines" => [
               "[info] session_id=thread-1-turn-1 issue_identifier=TER-24 started",
               "[warn] session_id=thread-1-turn-1 issue_identifier=TER-24 failed"
             ],
             "logFile" => "/tmp/symphony.log",
             "scope" => "session",
             "tool" => "query_logs"
           }
  end

  test "query_logs validates bounded arguments" do
    response =
      DynamicTool.execute(
        "query_logs",
        %{"limit" => 0},
        context: %{issue_identifier: "TER-24", session_id: "thread-1-turn-1"}
      )

    assert response["success"] == false

    assert decode_tool_payload(response) == %{
             "error" => %{
               "message" => "`query_logs` `limit` must be an integer between 1 and 50."
             }
           }
  end

  test "query_metrics returns issue and orchestrator metrics from the active snapshot" do
    test_pid = self()

    response =
      DynamicTool.execute(
        "query_metrics",
        %{"include_global" => true},
        context: %{issue_id: "issue-321", issue_identifier: "TER-24", session_id: "thread-3-turn-3"},
        snapshot_provider: fn context ->
          send(test_pid, {:snapshot_provider_called, context})

          %{
            running: [
              %{
                issue_id: "issue-321",
                identifier: "TER-24",
                session_id: "thread-3-turn-3",
                turn_count: 4,
                runtime_seconds: 12,
                last_codex_event: :tool_call_completed,
                last_codex_timestamp: ~U[2026-03-11 06:00:00Z],
                codex_input_tokens: 10,
                codex_output_tokens: 5,
                codex_total_tokens: 15
              }
            ],
            retrying: [],
            codex_totals: %{input_tokens: 100, output_tokens: 50, total_tokens: 150, seconds_running: 90},
            rate_limits: %{"primary" => %{"remaining" => 11}},
            polling: %{checking?: false, next_poll_in_ms: 500, poll_interval_ms: 1_000}
          }
        end
      )

    assert_received {:snapshot_provider_called, %{issue_id: "issue-321", issue_identifier: "TER-24", session_id: "thread-3-turn-3"}}

    assert response["success"] == true

    assert decode_tool_payload(response) == %{
             "context" => %{
               "issue_id" => "issue-321",
               "issue_identifier" => "TER-24",
               "session_id" => "thread-3-turn-3"
             },
             "issue" => %{
               "last_event" => "tool_call_completed",
               "last_event_at" => "2026-03-11T06:00:00Z",
               "retry" => nil,
               "runtime_seconds" => 12,
               "session_id" => "thread-3-turn-3",
               "status" => "running",
               "tokens" => %{"input_tokens" => 10, "output_tokens" => 5, "total_tokens" => 15},
               "turn_count" => 4
             },
             "orchestrator" => %{
               "codex_totals" => %{"input_tokens" => 100, "output_tokens" => 50, "seconds_running" => 90, "total_tokens" => 150},
               "counts" => %{"retrying" => 0, "running" => 1},
               "polling" => %{"checking?" => false, "next_poll_in_ms" => 500, "poll_interval_ms" => 1_000},
               "rate_limits" => %{"primary" => %{"remaining" => 11}}
             },
             "tool" => "query_metrics"
           }
  end

  test "query_metrics validates include_global" do
    response =
      DynamicTool.execute(
        "query_metrics",
        %{"include_global" => "yes"},
        context: %{issue_identifier: "TER-24"}
      )

    assert response["success"] == false

    assert decode_tool_payload(response) == %{
             "error" => %{
               "message" => "`query_metrics` `include_global` must be a boolean when provided."
             }
           }
  end

  test "query_traces returns recent events for the active session" do
    response =
      DynamicTool.execute(
        "query_traces",
        %{"scope" => "session", "limit" => 5},
        context: %{issue_id: "issue-999", issue_identifier: "TER-24", session_id: "thread-9-turn-9"},
        snapshot_provider: fn _context ->
          %{
            running: [
              %{
                issue_id: "issue-999",
                identifier: "TER-24",
                recent_codex_updates: [
                  %{
                    event: :session_started,
                    message: %{session_id: "thread-old-turn-old"},
                    timestamp: ~U[2026-03-11 06:00:00Z],
                    session_id: "thread-old-turn-old"
                  },
                  %{
                    event: :tool_call_completed,
                    message: %{params: %{tool: "query_metrics"}},
                    timestamp: ~U[2026-03-11 06:00:03Z],
                    session_id: "thread-9-turn-9"
                  },
                  %{
                    event: :notification,
                    message: %{"method" => "turn/completed"},
                    timestamp: ~U[2026-03-11 06:00:04Z],
                    session_id: "thread-9-turn-9"
                  }
                ]
              }
            ],
            retrying: []
          }
        end
      )

    assert response["success"] == true

    payload = decode_tool_payload(response)
    assert payload["tool"] == "query_traces"
    assert payload["scope"] == "session"
    assert payload["traceCount"] == 2
    assert Enum.all?(payload["traces"], &(&1["session_id"] == "thread-9-turn-9"))
    assert Enum.map(payload["traces"], & &1["event"]) == ["tool_call_completed", "notification"]
    assert Enum.all?(payload["traces"], &is_binary(&1["summary"]))
  end

  test "query_traces requires active session context for session scope" do
    response =
      DynamicTool.execute(
        "query_traces",
        %{"scope" => "session"},
        context: %{issue_identifier: "TER-24"}
      )

    assert response["success"] == false

    assert decode_tool_payload(response) == %{
             "error" => %{
               "message" => "`query_traces` requires active Symphony session_id."
             }
           }
  end

  defp decode_tool_payload(response) do
    assert [
             %{
               "text" => text
             }
           ] = response["contentItems"]

    Jason.decode!(text)
  end
end
