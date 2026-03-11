defmodule SymphonyElixir.Codex.DynamicTool do
  @moduledoc """
  Executes client-side tool calls requested by Codex app-server turns.
  """

  alias SymphonyElixir.Linear.Client
  alias SymphonyElixir.{Orchestrator, StatusDashboard}

  @linear_graphql_tool "linear_graphql"
  @query_logs_tool "query_logs"
  @query_metrics_tool "query_metrics"
  @query_traces_tool "query_traces"

  @linear_graphql_description """
  Execute a raw GraphQL query or mutation against Linear using Symphony's configured auth.
  """

  @query_logs_description """
  Read recent Symphony log lines for the active issue/session. Results are automatically filtered to the current issue/session context.
  """

  @query_metrics_description """
  Read concise orchestrator metrics for the active issue/session, with an optional global summary.
  """

  @query_traces_description """
  Read recent Codex trace events for the active issue/session. Results are automatically scoped to the current issue/session context.
  """

  @linear_graphql_input_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["query"],
    "properties" => %{
      "query" => %{
        "type" => "string",
        "description" => "GraphQL query or mutation document to execute against Linear."
      },
      "variables" => %{
        "type" => ["object", "null"],
        "description" => "Optional GraphQL variables object.",
        "additionalProperties" => true
      }
    }
  }

  @query_logs_input_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "properties" => %{
      "scope" => %{
        "type" => "string",
        "enum" => ["session", "issue"],
        "description" => "Use `session` for only the active Codex turn or `issue` for the active issue across the current run."
      },
      "limit" => %{
        "type" => "integer",
        "minimum" => 1,
        "maximum" => 50,
        "description" => "Maximum number of matching log lines to return."
      }
    }
  }

  @query_metrics_input_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "properties" => %{
      "include_global" => %{
        "type" => "boolean",
        "description" => "When true, also include global orchestrator totals, rate limits, and polling state."
      }
    }
  }

  @query_traces_input_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "properties" => %{
      "scope" => %{
        "type" => "string",
        "enum" => ["session", "issue"],
        "description" => "Use `session` for only the active Codex turn or `issue` for the active issue across the current run."
      },
      "limit" => %{
        "type" => "integer",
        "minimum" => 1,
        "maximum" => 20,
        "description" => "Maximum number of recent trace events to return."
      }
    }
  }

  @default_logs_limit 20
  @max_logs_limit 50
  @default_traces_limit 10
  @max_traces_limit 20
  @default_scope "session"
  @snapshot_timeout_ms 2_000
  @max_log_line_bytes 500

  @spec execute(String.t() | nil, term(), keyword()) :: map()
  def execute(tool, arguments, opts \\ []) do
    case tool do
      @linear_graphql_tool ->
        execute_linear_graphql(arguments, opts)

      @query_logs_tool ->
        execute_query_logs(arguments, opts)

      @query_metrics_tool ->
        execute_query_metrics(arguments, opts)

      @query_traces_tool ->
        execute_query_traces(arguments, opts)

      other ->
        failure_response(%{
          "error" => %{
            "message" => "Unsupported dynamic tool: #{inspect(other)}.",
            "supportedTools" => supported_tool_names()
          }
        })
    end
  end

  @spec tool_specs() :: [map()]
  def tool_specs do
    [
      %{
        "name" => @linear_graphql_tool,
        "description" => @linear_graphql_description,
        "inputSchema" => @linear_graphql_input_schema
      },
      %{
        "name" => @query_logs_tool,
        "description" => @query_logs_description,
        "inputSchema" => @query_logs_input_schema
      },
      %{
        "name" => @query_metrics_tool,
        "description" => @query_metrics_description,
        "inputSchema" => @query_metrics_input_schema
      },
      %{
        "name" => @query_traces_tool,
        "description" => @query_traces_description,
        "inputSchema" => @query_traces_input_schema
      }
    ]
  end

  defp execute_linear_graphql(arguments, opts) do
    linear_client = Keyword.get(opts, :linear_client, &Client.graphql/3)

    with {:ok, query, variables} <- normalize_linear_graphql_arguments(arguments),
         {:ok, response} <- linear_client.(query, variables, []) do
      graphql_response(response)
    else
      {:error, reason} ->
        failure_response(tool_error_payload(reason))
    end
  end

  defp execute_query_logs(arguments, opts) do
    context = normalize_tool_context(Keyword.get(opts, :context, %{}))
    log_reader = Keyword.get(opts, :log_reader, &default_log_reader/2)

    with {:ok, request} <- normalize_log_arguments(arguments),
         :ok <- validate_issue_context(@query_logs_tool, context),
         :ok <- validate_session_scope(@query_logs_tool, request.scope, context),
         {:ok, result} <- read_logs(log_reader, Map.put(request, :log_file, configured_log_file()), context) do
      payload =
        %{
          "tool" => @query_logs_tool,
          "context" => tool_context_payload(context),
          "scope" => request.scope,
          "logFile" => result.log_file,
          "lineCount" => length(result.lines),
          "lines" => result.lines
        }
        |> maybe_put_empty_result_message(result.lines, "No matching log lines found for the requested scope.")

      success_response(payload)
    else
      {:error, reason} ->
        failure_response(tool_error_payload(reason))
    end
  end

  defp execute_query_metrics(arguments, opts) do
    context = normalize_tool_context(Keyword.get(opts, :context, %{}))
    snapshot_provider = Keyword.get(opts, :snapshot_provider, &default_snapshot_provider/1)

    with {:ok, request} <- normalize_metrics_arguments(arguments),
         :ok <- validate_issue_context(@query_metrics_tool, context),
         {:ok, snapshot} <- fetch_snapshot(snapshot_provider, context, @query_metrics_tool),
         {:ok, entries} <- locate_issue_entries(snapshot, context) do
      payload =
        %{
          "tool" => @query_metrics_tool,
          "context" => tool_context_payload(context),
          "issue" => issue_metrics_payload(entries)
        }
        |> maybe_put_orchestrator_metrics(request.include_global, snapshot)

      success_response(payload)
    else
      {:error, reason} ->
        failure_response(tool_error_payload(reason))
    end
  end

  defp execute_query_traces(arguments, opts) do
    context = normalize_tool_context(Keyword.get(opts, :context, %{}))
    snapshot_provider = Keyword.get(opts, :snapshot_provider, &default_snapshot_provider/1)

    with {:ok, request} <- normalize_trace_arguments(arguments),
         :ok <- validate_issue_context(@query_traces_tool, context),
         :ok <- validate_session_scope(@query_traces_tool, request.scope, context),
         {:ok, snapshot} <- fetch_snapshot(snapshot_provider, context, @query_traces_tool),
         {:ok, %{running: running}} <- locate_issue_entries(snapshot, context),
         {:ok, trace_entries} <- extract_trace_entries(running) do
      traces =
        trace_entries
        |> filter_trace_entries(request.scope, context)
        |> Enum.take(-request.limit)
        |> Enum.map(&trace_payload/1)

      payload =
        %{
          "tool" => @query_traces_tool,
          "context" => tool_context_payload(context),
          "scope" => request.scope,
          "traceCount" => length(traces),
          "traces" => traces
        }
        |> maybe_put_empty_result_message(traces, "No matching trace events found for the requested scope.")

      success_response(payload)
    else
      {:error, reason} ->
        failure_response(tool_error_payload(reason))
    end
  end

  defp normalize_linear_graphql_arguments(arguments) when is_binary(arguments) do
    case String.trim(arguments) do
      "" -> {:error, :missing_query}
      query -> {:ok, query, %{}}
    end
  end

  defp normalize_linear_graphql_arguments(arguments) when is_map(arguments) do
    case normalize_query(arguments) do
      {:ok, query} ->
        case normalize_variables(arguments) do
          {:ok, variables} ->
            {:ok, query, variables}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp normalize_linear_graphql_arguments(_arguments), do: {:error, :invalid_arguments}

  defp normalize_query(arguments) do
    case map_value(arguments, ["query", :query]) do
      query when is_binary(query) ->
        case String.trim(query) do
          "" -> {:error, :missing_query}
          trimmed -> {:ok, trimmed}
        end

      _ ->
        {:error, :missing_query}
    end
  end

  defp normalize_variables(arguments) do
    case map_value(arguments, ["variables", :variables]) || %{} do
      variables when is_map(variables) -> {:ok, variables}
      _ -> {:error, :invalid_variables}
    end
  end

  defp normalize_log_arguments(nil), do: {:ok, %{scope: @default_scope, limit: @default_logs_limit}}

  defp normalize_log_arguments(arguments) when is_map(arguments) do
    with {:ok, scope} <- normalize_scope(arguments, @query_logs_tool, @default_scope),
         {:ok, limit} <- normalize_limit(arguments, @query_logs_tool, @default_logs_limit, @max_logs_limit) do
      {:ok, %{scope: scope, limit: limit}}
    end
  end

  defp normalize_log_arguments(_arguments) do
    {:error, {:invalid_tool_arguments, @query_logs_tool, "expects a JSON object with optional `scope` and `limit` fields."}}
  end

  defp normalize_metrics_arguments(nil), do: {:ok, %{include_global: false}}

  defp normalize_metrics_arguments(arguments) when is_map(arguments) do
    case map_value(arguments, ["include_global", :include_global]) do
      nil -> {:ok, %{include_global: false}}
      value when is_boolean(value) -> {:ok, %{include_global: value}}
      _ -> {:error, {:invalid_tool_arguments, @query_metrics_tool, "`include_global` must be a boolean when provided."}}
    end
  end

  defp normalize_metrics_arguments(_arguments) do
    {:error, {:invalid_tool_arguments, @query_metrics_tool, "expects a JSON object with optional `include_global`."}}
  end

  defp normalize_trace_arguments(nil), do: {:ok, %{scope: @default_scope, limit: @default_traces_limit}}

  defp normalize_trace_arguments(arguments) when is_map(arguments) do
    with {:ok, scope} <- normalize_scope(arguments, @query_traces_tool, @default_scope),
         {:ok, limit} <- normalize_limit(arguments, @query_traces_tool, @default_traces_limit, @max_traces_limit) do
      {:ok, %{scope: scope, limit: limit}}
    end
  end

  defp normalize_trace_arguments(_arguments) do
    {:error, {:invalid_tool_arguments, @query_traces_tool, "expects a JSON object with optional `scope` and `limit` fields."}}
  end

  defp normalize_scope(arguments, tool_name, default_scope) do
    case map_value(arguments, ["scope", :scope]) do
      nil ->
        {:ok, default_scope}

      scope when is_binary(scope) ->
        trimmed = String.trim(scope)

        if trimmed in ["session", "issue"] do
          {:ok, trimmed}
        else
          {:error, {:invalid_tool_arguments, tool_name, "`scope` must be either `session` or `issue`."}}
        end

      _ ->
        {:error, {:invalid_tool_arguments, tool_name, "`scope` must be either `session` or `issue`."}}
    end
  end

  defp normalize_limit(arguments, tool_name, default_limit, max_limit) do
    case map_value(arguments, ["limit", :limit]) do
      nil ->
        {:ok, default_limit}

      limit when is_integer(limit) and limit >= 1 and limit <= max_limit ->
        {:ok, limit}

      _ ->
        {:error, {:invalid_tool_arguments, tool_name, "`limit` must be an integer between 1 and #{max_limit}."}}
    end
  end

  defp normalize_tool_context(context) when is_map(context) do
    %{
      issue_id: map_value(context, [:issue_id, "issue_id"]),
      issue_identifier: map_value(context, [:issue_identifier, "issue_identifier"]),
      issue_title: map_value(context, [:issue_title, "issue_title"]),
      issue_url: map_value(context, [:issue_url, "issue_url"]),
      session_id: map_value(context, [:session_id, "session_id"]),
      thread_id: map_value(context, [:thread_id, "thread_id"]),
      turn_id: map_value(context, [:turn_id, "turn_id"]),
      workspace: map_value(context, [:workspace, "workspace"])
    }
  end

  defp normalize_tool_context(_context), do: %{}

  defp validate_issue_context(tool_name, context) do
    if is_binary(context.issue_id) or is_binary(context.issue_identifier) do
      :ok
    else
      {:error, {:missing_tool_context, tool_name, "issue context"}}
    end
  end

  defp validate_session_scope(_tool_name, "issue", _context), do: :ok

  defp validate_session_scope(tool_name, "session", context) do
    if is_binary(context.session_id) do
      :ok
    else
      {:error, {:missing_tool_context, tool_name, "session_id"}}
    end
  end

  defp read_logs(log_reader, request, context) when is_function(log_reader, 2) do
    case log_reader.(request, context) do
      {:ok, %{lines: lines} = result} when is_list(lines) ->
        {:ok, %{log_file: Map.get(result, :log_file, request.log_file), lines: lines}}

      {:ok, lines} when is_list(lines) ->
        {:ok, %{log_file: request.log_file, lines: lines}}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:tool_backend_failed, @query_logs_tool, inspect(other)}}
    end
  end

  defp default_log_reader(%{scope: scope, limit: limit, log_file: log_file}, context)
       when is_binary(scope) and is_integer(limit) and is_binary(log_file) do
    if File.exists?(log_file) do
      lines = collect_matching_log_lines(log_file, scope, context, limit)

      {:ok, %{log_file: log_file, lines: lines}}
    else
      {:error, {:log_file_missing, log_file}}
    end
  rescue
    error in File.Error ->
      {:error, {:log_file_read_failed, log_file, Exception.message(error)}}
  end

  defp collect_matching_log_lines(log_file, scope, context, limit)
       when is_binary(log_file) and is_binary(scope) and is_integer(limit) do
    log_file
    |> File.stream!()
    |> Enum.reduce([], fn line, acc ->
      maybe_collect_log_line(acc, line, scope, context, limit)
    end)
    |> Enum.reverse()
  end

  defp maybe_collect_log_line(acc, line, scope, context, limit) do
    if log_line_matches?(line, scope, context) do
      [line |> String.trim_trailing() |> truncate_text(@max_log_line_bytes) | acc]
      |> Enum.take(limit)
    else
      acc
    end
  end

  defp log_line_matches?(line, "session", %{session_id: session_id}) when is_binary(session_id) do
    String.contains?(line, "session_id=#{session_id}")
  end

  defp log_line_matches?(line, "issue", %{issue_id: issue_id, issue_identifier: issue_identifier}) do
    issue_matches =
      [
        maybe_match_value("issue_id=", issue_id),
        maybe_match_value("issue_identifier=", issue_identifier)
      ]
      |> Enum.reject(&is_nil/1)

    Enum.any?(issue_matches, &String.contains?(line, &1))
  end

  defp log_line_matches?(_line, _scope, _context), do: false

  defp fetch_snapshot(snapshot_provider, context, tool_name) when is_function(snapshot_provider, 1) do
    case snapshot_provider.(context) do
      {:ok, %{} = snapshot} ->
        {:ok, snapshot}

      %{} = snapshot ->
        {:ok, snapshot}

      :timeout ->
        {:error, :snapshot_timeout}

      :unavailable ->
        {:error, :snapshot_unavailable}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:tool_backend_failed, tool_name, inspect(other)}}
    end
  end

  defp default_snapshot_provider(_context) do
    case Orchestrator.snapshot(Orchestrator, @snapshot_timeout_ms) do
      %{} = snapshot -> {:ok, snapshot}
      :timeout -> {:error, :snapshot_timeout}
      :unavailable -> {:error, :snapshot_unavailable}
    end
  end

  defp locate_issue_entries(snapshot, context) when is_map(snapshot) do
    running = list_value(snapshot, [:running, "running"])
    retrying = list_value(snapshot, [:retrying, "retrying"])

    running_entry = Enum.find(running, &entry_matches_context?(&1, context))
    retry_entry = Enum.find(retrying, &entry_matches_context?(&1, context))

    if is_map(running_entry) or is_map(retry_entry) do
      {:ok, %{running: running_entry, retrying: retry_entry}}
    else
      {:error, :issue_not_found_in_snapshot}
    end
  end

  defp entry_matches_context?(entry, context) when is_map(entry) do
    entry_issue_id = map_value(entry, [:issue_id, "issue_id"])
    entry_identifier = map_value(entry, [:identifier, "identifier", :issue_identifier, "issue_identifier"])

    cond do
      is_binary(context.issue_id) and entry_issue_id == context.issue_id ->
        true

      is_binary(context.issue_identifier) and entry_identifier == context.issue_identifier ->
        true

      true ->
        false
    end
  end

  defp entry_matches_context?(_entry, _context), do: false

  defp issue_metrics_payload(%{running: running_entry, retrying: retry_entry}) when is_map(running_entry) do
    %{
      "status" => "running",
      "session_id" => map_value(running_entry, [:session_id, "session_id"]),
      "turn_count" => map_value(running_entry, [:turn_count, "turn_count"]) || 0,
      "runtime_seconds" => map_value(running_entry, [:runtime_seconds, "runtime_seconds"]),
      "last_event" => event_name(map_value(running_entry, [:last_codex_event, "last_codex_event"])),
      "last_event_at" => iso8601(map_value(running_entry, [:last_codex_timestamp, "last_codex_timestamp"])),
      "tokens" => %{
        "input_tokens" => map_value(running_entry, [:codex_input_tokens, "codex_input_tokens"]) || 0,
        "output_tokens" => map_value(running_entry, [:codex_output_tokens, "codex_output_tokens"]) || 0,
        "total_tokens" => map_value(running_entry, [:codex_total_tokens, "codex_total_tokens"]) || 0
      },
      "retry" => retry_entry && retry_metrics_payload(retry_entry)
    }
  end

  defp issue_metrics_payload(%{retrying: retry_entry}) when is_map(retry_entry) do
    %{
      "status" => "retrying",
      "retry" => retry_metrics_payload(retry_entry)
    }
  end

  defp retry_metrics_payload(retry_entry) do
    %{
      "attempt" => map_value(retry_entry, [:attempt, "attempt"]),
      "due_in_ms" => map_value(retry_entry, [:due_in_ms, "due_in_ms"]),
      "error" => map_value(retry_entry, [:error, "error"])
    }
  end

  defp maybe_put_orchestrator_metrics(payload, false, _snapshot), do: payload

  defp maybe_put_orchestrator_metrics(payload, true, snapshot) do
    Map.put(payload, "orchestrator", %{
      "counts" => %{
        "running" => length(list_value(snapshot, [:running, "running"])),
        "retrying" => length(list_value(snapshot, [:retrying, "retrying"]))
      },
      "codex_totals" => map_value(snapshot, [:codex_totals, "codex_totals"]) || %{},
      "rate_limits" => map_value(snapshot, [:rate_limits, "rate_limits"]),
      "polling" => map_value(snapshot, [:polling, "polling"]) || %{}
    })
  end

  defp extract_trace_entries(running_entry) when is_map(running_entry) do
    case map_value(running_entry, [:recent_codex_updates, "recent_codex_updates"]) do
      events when is_list(events) -> {:ok, events}
      nil -> {:ok, []}
      _ -> {:error, :invalid_trace_payload}
    end
  end

  defp extract_trace_entries(_running_entry), do: {:error, :issue_not_found_in_snapshot}

  defp filter_trace_entries(entries, "issue", _context), do: entries

  defp filter_trace_entries(entries, "session", %{session_id: session_id}) do
    Enum.filter(entries, fn entry ->
      map_value(entry, [:session_id, "session_id"]) == session_id
    end)
  end

  defp trace_payload(entry) do
    event = map_value(entry, [:event, "event"])
    message = map_value(entry, [:message, "message"])
    timestamp = map_value(entry, [:timestamp, "timestamp"])
    session_id = map_value(entry, [:session_id, "session_id"])

    %{
      "at" => iso8601(timestamp),
      "event" => event_name(event),
      "session_id" => session_id,
      "summary" =>
        StatusDashboard.humanize_codex_message(%{
          event: event,
          message: message,
          session_id: session_id,
          timestamp: timestamp
        })
    }
  end

  defp tool_context_payload(context) do
    %{
      "issue_id" => context.issue_id,
      "issue_identifier" => context.issue_identifier,
      "issue_title" => context.issue_title,
      "issue_url" => context.issue_url,
      "session_id" => context.session_id,
      "thread_id" => context.thread_id,
      "turn_id" => context.turn_id,
      "workspace" => context.workspace
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp configured_log_file do
    Application.get_env(:symphony_elixir, :log_file, Path.join(File.cwd!(), "log/symphony.log"))
    |> Path.expand()
  end

  defp maybe_put_empty_result_message(payload, [], message) do
    Map.put(payload, "message", message)
  end

  defp maybe_put_empty_result_message(payload, _result, _message), do: payload

  defp success_response(payload) do
    %{
      "success" => true,
      "contentItems" => [
        %{
          "type" => "inputText",
          "text" => encode_payload(payload)
        }
      ]
    }
  end

  defp graphql_response(response) do
    success =
      case response do
        %{"errors" => errors} when is_list(errors) and errors != [] -> false
        %{errors: errors} when is_list(errors) and errors != [] -> false
        _ -> true
      end

    %{
      "success" => success,
      "contentItems" => [
        %{
          "type" => "inputText",
          "text" => encode_payload(response)
        }
      ]
    }
  end

  defp failure_response(payload) do
    %{
      "success" => false,
      "contentItems" => [
        %{
          "type" => "inputText",
          "text" => encode_payload(payload)
        }
      ]
    }
  end

  defp encode_payload(payload) when is_map(payload) or is_list(payload) do
    Jason.encode!(payload, pretty: true)
  end

  defp encode_payload(payload), do: inspect(payload)

  defp tool_error_payload(:missing_query) do
    %{
      "error" => %{
        "message" => "`linear_graphql` requires a non-empty `query` string."
      }
    }
  end

  defp tool_error_payload(:invalid_arguments) do
    %{
      "error" => %{
        "message" => "`linear_graphql` expects either a GraphQL query string or an object with `query` and optional `variables`."
      }
    }
  end

  defp tool_error_payload(:invalid_variables) do
    %{
      "error" => %{
        "message" => "`linear_graphql.variables` must be a JSON object when provided."
      }
    }
  end

  defp tool_error_payload(:missing_linear_api_token) do
    %{
      "error" => %{
        "message" => "Symphony is missing Linear auth. Set `linear.api_key` in `WORKFLOW.md` or export `LINEAR_API_KEY`."
      }
    }
  end

  defp tool_error_payload({:linear_api_status, status}) do
    %{
      "error" => %{
        "message" => "Linear GraphQL request failed with HTTP #{status}.",
        "status" => status
      }
    }
  end

  defp tool_error_payload({:linear_api_request, reason}) do
    %{
      "error" => %{
        "message" => "Linear GraphQL request failed before receiving a successful response.",
        "reason" => inspect(reason)
      }
    }
  end

  defp tool_error_payload({:invalid_tool_arguments, tool_name, message}) do
    %{
      "error" => %{
        "message" => "`#{tool_name}` #{message}"
      }
    }
  end

  defp tool_error_payload({:missing_tool_context, tool_name, field}) do
    %{
      "error" => %{
        "message" => "`#{tool_name}` requires active Symphony #{field}."
      }
    }
  end

  defp tool_error_payload({:log_file_missing, log_file}) do
    %{
      "error" => %{
        "message" => "Symphony log file not found.",
        "logFile" => log_file
      }
    }
  end

  defp tool_error_payload({:log_file_read_failed, log_file, reason}) do
    %{
      "error" => %{
        "message" => "Symphony log file could not be read.",
        "logFile" => log_file,
        "reason" => reason
      }
    }
  end

  defp tool_error_payload(:snapshot_timeout) do
    %{
      "error" => %{
        "message" => "Symphony observability snapshot timed out."
      }
    }
  end

  defp tool_error_payload(:snapshot_unavailable) do
    %{
      "error" => %{
        "message" => "Symphony observability snapshot is unavailable."
      }
    }
  end

  defp tool_error_payload(:issue_not_found_in_snapshot) do
    %{
      "error" => %{
        "message" => "The active issue was not present in the latest Symphony observability snapshot."
      }
    }
  end

  defp tool_error_payload(:invalid_trace_payload) do
    %{
      "error" => %{
        "message" => "The active issue trace payload was malformed."
      }
    }
  end

  defp tool_error_payload({:tool_backend_failed, tool_name, reason}) do
    %{
      "error" => %{
        "message" => "`#{tool_name}` backend execution failed.",
        "reason" => reason
      }
    }
  end

  defp tool_error_payload(reason) do
    %{
      "error" => %{
        "message" => "Linear GraphQL tool execution failed.",
        "reason" => inspect(reason)
      }
    }
  end

  defp supported_tool_names do
    Enum.map(tool_specs(), & &1["name"])
  end

  defp map_value(map, [key | rest]) when is_map(map) do
    case Map.get(map, key) do
      nil -> map_value(map, rest)
      value -> value
    end
  end

  defp map_value(_map, []), do: nil

  defp list_value(map, keys) do
    case map_value(map, keys) do
      value when is_list(value) -> value
      _ -> []
    end
  end

  defp maybe_match_value(prefix, value) when is_binary(value), do: prefix <> value
  defp maybe_match_value(_prefix, _value), do: nil

  defp truncate_text(text, max_bytes) when is_binary(text) and byte_size(text) > max_bytes do
    binary_part(text, 0, max_bytes) <> "...<truncated>"
  end

  defp truncate_text(text, _max_bytes), do: text

  defp event_name(event) when is_atom(event), do: Atom.to_string(event)
  defp event_name(event) when is_binary(event), do: event
  defp event_name(_event), do: nil

  defp iso8601(%DateTime{} = timestamp) do
    timestamp
    |> DateTime.truncate(:second)
    |> DateTime.to_iso8601()
  end

  defp iso8601(_timestamp), do: nil
end
