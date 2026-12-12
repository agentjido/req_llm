defmodule ReqLLM.Test.Helpers do
  @moduledoc """
  Shared test fixtures and normalization assertions for ReqLLM tests.

  Provides:
  - Fixture helpers for contexts, models, and OpenAI-format JSON
  - Normalization assertions for responses, streams, and usage
  - Validation of all normalization guarantees from guides/normalization.md
  """

  import ExUnit.Assertions

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Message
  alias ReqLLM.Response

  @doc """
  Create a basic context fixture for testing.
  """
  def context_fixture do
    Context.new([
      Context.system("You are a helpful assistant."),
      Context.user("Hello, how are you?")
    ])
  end

  @doc """
  Create a model fixture from a model specification string.

  ## Examples

      iex> model_fixture("anthropic:claude-3-5-sonnet")
      %Model{provider: :anthropic, model: "claude-3-5-sonnet"}

  """
  def model_fixture(model_spec) when is_binary(model_spec) do
    {:ok, model} = ReqLLM.model(model_spec)
    model
  end

  @doc """
  Build pricing components from a legacy cost map for tests.
  """
  def pricing_from_cost(nil), do: %{components: []}

  def pricing_from_cost(cost_map) when is_map(cost_map) do
    %{
      components:
        []
        |> maybe_add_pricing_component("token.input", cost_map, [:input, "input"])
        |> maybe_add_pricing_component("token.output", cost_map, [:output, "output"])
        |> maybe_add_pricing_component("token.cache_read", cost_map, [
          :cache_read,
          "cache_read",
          :cached_input,
          "cached_input"
        ])
        |> maybe_add_pricing_component("token.cache_write", cost_map, [
          :cache_write,
          "cache_write"
        ])
        |> maybe_add_pricing_component("token.reasoning", cost_map, [:reasoning, "reasoning"])
    }
  end

  def pricing_from_cost(_), do: %{components: []}

  @doc """
  Builds a `%ReqLLM.HTTP.Request{}` from a keyword list, map, or existing request.
  """
  @spec http_request(keyword() | map() | Request.t()) :: Request.t()
  def http_request(attrs \\ []) do
    Request.new(attrs)
  end

  @doc """
  Builds a `%ReqLLM.HTTP.Response{}` with `status`, `body`, and optional `headers`.
  """
  @spec http_response(non_neg_integer(), term(), HTTPResponse.headers()) :: HTTPResponse.t()
  def http_response(status, body, headers \\ []) when is_integer(status) do
    HTTPResponse.new(status: status, headers: headers, body: body)
  end

  @doc """
  Returns a decoded JSON body from a `ReqLLM.HTTP.Request`, `Finch.Request`, map, or iodata.
  """
  @spec decoded_request_body(term()) :: term()
  def decoded_request_body(request_or_body) do
    json_body(request_or_body)
  end

  @doc """
  Returns the first value for request header `name` (case-insensitive), or `nil`.
  """
  @spec request_header(
          Request.t() | Finch.Request.t() | Request.headers() | map(),
          String.t() | atom()
        ) :: String.t() | nil
  def request_header(%Request{} = request, name) do
    Request.get_header(request, name)
  end

  def request_header(%Finch.Request{headers: headers}, name) do
    Request.get_header(headers, name)
  end

  def request_header(headers, name) when is_list(headers) do
    Request.get_header(headers, name)
  end

  def request_header(headers, name) when is_map(headers) do
    target = normalize_header_name(name)

    Enum.find_value(headers, fn {header_name, value} ->
      if normalize_header_name(header_name) == target do
        case value do
          [first | _rest] -> to_string(first)
          other -> to_string(other)
        end
      end
    end)
  end

  @doc """
  Returns a decoded JSON body from a request-like struct or body payload.

  `ReqLLM.HTTP.Request` keeps `options[:json]` unencoded until `ReqLLM.HTTP.Client`
  serializes it, while lower-level tests may inspect provider requests or body maps directly.
  """
  def json_body(request_or_body) do
    request_or_body
    |> json_iodata()
    |> Jason.decode!()
  end

  @doc """
  Returns JSON binary from either a materialized body or pending `options[:json]`.
  """
  def json_iodata(%Request{options: options, body: body}) do
    case Map.get(options, :json) do
      nil -> json_iodata(body)
      json -> json |> Jason.encode_to_iodata!() |> IO.iodata_to_binary()
    end
  end

  def json_iodata(%{options: options, body: body}) when is_map(options) or is_list(options) do
    case options[:json] do
      nil -> json_iodata(body)
      json -> json |> Jason.encode_to_iodata!() |> IO.iodata_to_binary()
    end
  end

  def json_iodata(%{body: body}), do: json_iodata(body)
  def json_iodata({:json, body}), do: body |> Jason.encode_to_iodata!() |> IO.iodata_to_binary()

  def json_iodata(body) when is_map(body) do
    body |> Jason.encode_to_iodata!() |> IO.iodata_to_binary()
  end

  def json_iodata(body) when is_binary(body) or is_list(body) do
    IO.iodata_to_binary(body)
  end

  defp normalize_header_name(name) when is_atom(name) do
    name
    |> Atom.to_string()
    |> String.replace("_", "-")
    |> String.downcase(:ascii)
  end

  defp normalize_header_name(name) when is_binary(name) do
    String.downcase(name, :ascii)
  end

  @doc """
  Calculate cost using ReqLLM.Billing from a raw usage map.
  """
  def billing_cost(model, usage) do
    {:ok, cost} =
      usage
      |> ReqLLM.Usage.Normalize.normalize()
      |> ReqLLM.Billing.calculate(model)

    cost
  end

  @doc """
  Create an OpenAI-format JSON response fixture for unit tests.

  Compatible with OpenAI, Groq, and other OpenAI-compatible providers.

  ## Options

  - `:id` - Response ID (default: "chatcmpl-test123")
  - `:model` - Model name (default: "llama-3.1-8b-instant")
  - `:content` - Assistant message content (default: "Hello! I'm doing well, thank you.")
  - `:finish_reason` - Finish reason (default: "stop")
  - `:input_tokens` - Input token count (default: 10)
  - `:output_tokens` - Output token count (default: 8)
  - `:total_tokens` - Total token count (default: 18)

  """
  def openai_format_json_fixture(opts \\ []) do
    %{
      "id" => Keyword.get(opts, :id, "chatcmpl-test123"),
      "object" => "chat.completion",
      "created" => 1_234_567_890,
      "model" => Keyword.get(opts, :model, "llama-3.1-8b-instant"),
      "choices" => [
        %{
          "index" => 0,
          "message" => %{
            "role" => "assistant",
            "content" => Keyword.get(opts, :content, "Hello! I'm doing well, thank you.")
          },
          "finish_reason" => Keyword.get(opts, :finish_reason, "stop")
        }
      ],
      "usage" => %{
        "prompt_tokens" => Keyword.get(opts, :input_tokens, 10),
        "completion_tokens" => Keyword.get(opts, :output_tokens, 8),
        "total_tokens" => Keyword.get(opts, :total_tokens, 18)
      }
    }
  end

  @doc """
  Assert that a response meets all normalization guarantees.

  Verifies:
  1. Response structure (%ReqLLM.Response{}, id/model are binary)
  2. Message normalization (role: :assistant, text returns binary)
  3. Finish reason is atom (:stop | :length | :tool_calls | :content_filter)
  4. Usage normalization (atom keys, integer values, optional cost floats)
  5. Context advancement (messages list grown, last is assistant)

  """
  def assert_normalized_response(%Response{} = response) do
    assert_response_structure(response)
    assert_message_normalized(response)
    assert_finish_reason_normalized(response)
    assert_usage_normalized(response.usage)
    assert_context_advanced(response)
    response
  end

  @doc """
  Assert that usage data is properly normalized.

  Verifies:
  - Keys are atoms: :input_tokens, :output_tokens, :total_tokens
  - All values are non-negative integers
  - Optional: :cached_input, :reasoning (integers)
  - Optional: :input_cost, :output_cost, :total_cost (floats)

  """
  def assert_usage_normalized(nil), do: :ok

  def assert_usage_normalized(usage) when is_map(usage) do
    assert is_integer(usage.input_tokens) and usage.input_tokens >= 0,
           "usage.input_tokens must be non-negative integer, got: #{inspect(usage.input_tokens)}"

    assert is_integer(usage.output_tokens) and usage.output_tokens >= 0,
           "usage.output_tokens must be non-negative integer, got: #{inspect(usage.output_tokens)}"

    assert is_integer(usage.total_tokens) and usage.total_tokens >= 0,
           "usage.total_tokens must be non-negative integer, got: #{inspect(usage.total_tokens)}"

    if Map.has_key?(usage, :cached_input) do
      assert is_integer(usage.cached_input) and usage.cached_input >= 0,
             "usage.cached_input must be non-negative integer, got: #{inspect(usage.cached_input)}"
    end

    if Map.has_key?(usage, :reasoning_tokens) do
      assert is_integer(usage.reasoning_tokens) and usage.reasoning_tokens >= 0,
             "usage.reasoning_tokens must be non-negative integer, got: #{inspect(usage.reasoning_tokens)}"
    end

    if Map.has_key?(usage, :input_cost) do
      assert is_float(usage.input_cost) and usage.input_cost >= 0,
             "usage.input_cost must be non-negative float, got: #{inspect(usage.input_cost)}"
    end

    if Map.has_key?(usage, :output_cost) do
      assert is_float(usage.output_cost) and usage.output_cost >= 0,
             "usage.output_cost must be non-negative float, got: #{inspect(usage.output_cost)}"
    end

    if Map.has_key?(usage, :total_cost) do
      assert is_float(usage.total_cost) and usage.total_cost >= 0,
             "usage.total_cost must be non-negative float, got: #{inspect(usage.total_cost)}"
    end

    :ok
  end

  defp maybe_add_pricing_component(components, id, cost_map, keys) do
    rate =
      Enum.find_value(keys, fn key ->
        case Map.fetch(cost_map, key) do
          {:ok, value} when is_number(value) -> value
          _ -> nil
        end
      end)

    if is_number(rate) do
      components ++ [%{id: id, kind: "token", unit: "token", per: 1_000_000, rate: rate}]
    else
      components
    end
  end

  defp assert_response_structure(response) do
    assert %Response{} = response, "Response must be %ReqLLM.Response{} struct"

    assert is_binary(response.id) and byte_size(response.id) > 0,
           "response.id must be non-empty binary, got: #{inspect(response.id)}"

    assert is_binary(response.model) and byte_size(response.model) > 0,
           "response.model must be non-empty binary, got: #{inspect(response.model)}"

    assert %Context{} = response.context

    if response.usage do
      assert is_map(response.usage)

      for key <- [:input_tokens, :output_tokens, :total_tokens] do
        if Map.has_key?(response.usage, key) do
          assert is_integer(response.usage[key])
        end
      end
    end

    response
  end

  defp assert_message_normalized(response) do
    assert %Message{role: :assistant} = response.message,
           "response.message.role must be :assistant, got: #{inspect(response.message.role)}"

    text = Response.text(response)

    assert is_binary(text) or is_nil(text),
           "Response.text/1 must return binary or nil, got: #{inspect(text)}"

    if is_nil(text) or text == "" do
      tool_calls = Response.tool_calls(response)

      assert not Enum.empty?(tool_calls),
             "Response text can only be empty if tool_call content parts exist"
    end
  end

  defp assert_finish_reason_normalized(response) do
    valid_reasons = [:stop, :length, :tool_calls, :content_filter, :error, nil]

    assert response.finish_reason in valid_reasons,
           "finish_reason must be atom in #{inspect(valid_reasons)}, got: #{inspect(response.finish_reason)}"
  end

  defp assert_context_advanced(response) do
    assert response.context.messages != [],
           "response.context must contain at least one message"

    last_message = List.last(response.context.messages)

    assert last_message == response.message,
           "Last message in context must match response.message"

    assert last_message.role == :assistant,
           "Last message role must be :assistant, got: #{inspect(last_message.role)}"
  end

  @doc """
  Create fixture options by adding the :fixture key with test name only.

  Path is automatically derived from the model.

  ## Examples

      iex> fixture_opts("basic", [temperature: 0.0])
      [temperature: 0.0, fixture: "basic"]
  """
  def fixture_opts(name, extra_opts \\ []) do
    extra_opts
    |> cap_provider_drift_tokens()
    |> Keyword.put(:fixture, name)
  end

  def fixture_opts(:azure, name, extra_opts) do
    fixture_opts(
      name,
      Keyword.put_new(extra_opts, :base_url, "https://fixture.services.ai.azure.com")
    )
  end

  def fixture_opts(:google_vertex, name, extra_opts) do
    fixture_opts(name, put_vertex_replay_credentials(extra_opts))
  end

  def fixture_opts(_provider, name, extra_opts) do
    fixture_opts(name, extra_opts)
  end

  @vertex_replay_credentials [
    project_id: "req-llm-fixture-project",
    access_token: "req-llm-fixture-access-token"
  ]

  defp put_vertex_replay_credentials(opts) do
    if ReqLLM.Test.Env.fixtures_mode() == :replay do
      Keyword.update(
        opts,
        :provider_options,
        @vertex_replay_credentials,
        &Keyword.merge(@vertex_replay_credentials, &1)
      )
    else
      opts
    end
  end

  defp cap_provider_drift_tokens(opts) do
    case Integer.parse(System.get_env("REQ_LLM_DRIFT_MAX_TOKENS") || "") do
      {limit, ""} when limit > 0 ->
        Keyword.update(opts, :max_tokens, limit, fn
          current when is_integer(current) and current > 0 -> min(current, limit)
          _current -> limit
        end)

      _value ->
        opts
    end
  end

  @doc """
  Standard parameter bundles for consistent testing across providers.

  Returns the same configuration for all providers, enabling a unified
  prompt strategy. Previously, different providers used different reasoning
  prompts (e.g., xAI used "Calculate 15 times 3" while others used "Solve 12*7"),
  but testing showed that a single unified prompt works consistently across
  all providers.
  """
  def param_bundles(_provider \\ :default) do
    %{
      deterministic: [
        temperature: 0.0,
        max_tokens: 50,
        seed: 42
      ],
      creative: [
        temperature: 0.9,
        max_tokens: 100,
        top_p: 0.8
      ],
      minimal: [
        temperature: 0.5,
        max_tokens: 50
      ],
      reasoning: [
        reasoning_effort: :low,
        reasoning_token_budget: 1000,
        temperature: 1.0
      ],
      reasoning_prompts: %{
        basic: "Solve 12*7 and show your internal thinking (brief).",
        streaming_system: "You are a careful, step-by-step reasoner.",
        streaming_user: "Briefly think through your approach, then answer: What is 15*3?"
      }
    }
  end

  @doc """
  Calculate dynamic token budget for tool testing based on model metadata.

  Derives budget from:
  1. `max_output_tokens` - Uses 10% of maximum
  2. Cost data - Higher budgets for cheaper models
  3. Default fallback - 150 tokens

  ## Examples

      iex> tool_budget_for("openai:gpt-4o")
      409

      iex> tool_budget_for("google:gemini-2.0-flash")
      819
  """
  def tool_budget_for(model_spec) do
    case ReqLLM.model(model_spec) do
      {:ok, model} ->
        cond do
          is_map(model.limits) and is_integer(model.limits[:output]) and model.limits[:output] > 0 ->
            max(64, div(model.limits[:output], 10))

          is_map(model.cost) and is_number(model.cost[:output]) and model.cost[:output] < 0.001 ->
            500

          true ->
            150
        end

      _ ->
        150
    end
  end

  @doc """
  Assert that a response has the expected basic structure and context merging.

  Verifies:
  - Response structure is valid
  - Text content is present
  - Context advancement (original messages + new assistant message)
  """
  def assert_basic_response({:ok, %Response{} = response}) do
    response
    |> assert_response_structure()
    |> assert_text_content()
    |> assert_context_advancement()
  end

  def assert_basic_response(other) do
    flunk("Expected {:ok, %ReqLLM.Response{}}, got: #{inspect(other)}")
  end

  @doc """
  Assert text response length is within expected range.
  """
  def assert_text_length(response, min_length) do
    text = Response.text(response) || ""
    thinking = Response.thinking(response) || ""
    combined_length = String.length(text) + String.length(thinking)

    assert combined_length >= min_length,
           "Expected text or thinking length >= #{min_length}, got #{combined_length} (text: #{String.length(text)}, thinking: #{String.length(thinking)})"

    response
  end

  defp assert_text_content(%Response{message: nil} = response) do
    flunk("Expected response with message, got nil message")
    response
  end

  defp assert_text_content(%Response{message: message} = response) do
    text = Response.text(response) || ""
    thinking = Response.thinking(response) || ""

    assert is_binary(text)
    assert is_binary(thinking)

    has_tool_calls = is_list(message.tool_calls) and not Enum.empty?(message.tool_calls)

    is_incomplete = response.finish_reason == :length

    combined_length = String.length(text) + String.length(thinking)

    cond do
      has_tool_calls ->
        assert combined_length >= 0

      is_incomplete ->
        assert combined_length >= 0

      true ->
        assert combined_length > 0,
               "Expected text or thinking content, got text=#{inspect(text)}, thinking=#{inspect(thinking)}"
    end

    response
  end

  defp assert_context_advancement(%Response{context: context, message: message} = response)
       when not is_nil(message) do
    assert context.messages != []

    last_message = List.last(context.messages)
    assert last_message.role == :assistant
    assert last_message == message

    response
  end

  defp assert_context_advancement(%Response{} = response) do
    assert %Context{} = response.context
    response
  end

  @doc """
  Assert that a response contains at least one tool call.

  Verifies:
  - At least one tool call in message.tool_calls
  - Tool call has valid structure (id, function with name and arguments)
  """
  def assert_has_tool_call(response) do
    tool_calls = response.message.tool_calls || []

    assert not Enum.empty?(tool_calls),
           "Expected at least one tool_call in message.tool_calls, got: #{inspect(tool_calls)}"

    Enum.each(tool_calls, fn tool_call ->
      assert tool_call.id
      assert tool_call.function
      assert tool_call.function.name
      assert tool_call.function.arguments
    end)

    response
  end

  @doc """
  Merge extra options into the :provider_options key.

  Ensures :provider_options is a keyword list and merges extra options into it.
  """
  def merge_provider_options(opts, extra) do
    Keyword.update(opts, :provider_options, List.wrap(extra), fn existing ->
      Keyword.merge(List.wrap(existing), List.wrap(extra))
    end)
  end

  @doc """
  Apply reasoning model overlay to test options.

  For models with :reasoning capability, this helper:
  - Adds reasoning_effort as a top-level option
  - Ensures sufficient max_tokens for reasoning models

  ## Parameters

  - `model_spec` - Model specification string (e.g., "openai:gpt-5")
  - `base_opts` - Base options keyword list
  - `min_tokens` - Optional minimum token count for reasoning models

  ## Examples

      iex> reasoning_overlay("openai:gpt-5", [temperature: 0.0], 200)
      [temperature: 0.0, max_tokens: 200, reasoning_effort: :low]
  """
  def reasoning_overlay(model_spec, base_opts, min_tokens \\ nil) do
    case ReqLLM.model(model_spec) do
      {:ok, model} ->
        if reasoning_control_model?(model) do
          param_bundles()
          |> Map.fetch!(:reasoning)
          |> Keyword.get(:reasoning_effort, :low)
          |> then(&Keyword.put_new(base_opts, :reasoning_effort, &1))
          |> apply_reasoning_constraints(model.provider, min_tokens)
        else
          base_opts
        end

      _ ->
        base_opts
    end
  end

  def reasoning_overlay(model_spec, _provider, base_opts, min_tokens) do
    reasoning_overlay(model_spec, base_opts, min_tokens)
  end

  defp reasoning_control_model?(%{capabilities: capabilities, extra: extra}) do
    reasoning_capable?(capabilities) or reasoning_effort_required?(extra)
  end

  defp reasoning_control_model?(_), do: false

  defp reasoning_capable?(capabilities) when is_map(capabilities) do
    case capabilities[:reasoning] || capabilities["reasoning"] do
      true -> true
      %{enabled: true} -> true
      %{"enabled" => true} -> true
      _ -> false
    end
  end

  defp reasoning_capable?(_), do: false

  defp reasoning_effort_required?(extra) when is_map(extra) do
    constraints = extra[:constraints] || extra["constraints"] || %{}
    value = constraints[:reasoning_effort] || constraints["reasoning_effort"]
    value in [:required, "required", true]
  end

  defp reasoning_effort_required?(_), do: false

  defp apply_reasoning_constraints(opts, provider_id, min_tokens) do
    case ReqLLM.provider(provider_id) do
      {:ok, provider_module} ->
        apply_provider_reasoning_constraints(opts, provider_module, min_tokens)

      _ ->
        bump_max_tokens(opts, min_tokens)
    end
  end

  defp apply_provider_reasoning_constraints(opts, provider_module, min_tokens) do
    if function_exported?(provider_module, :thinking_constraints, 0) do
      case provider_module.thinking_constraints() do
        %{required_temperature: temp, min_max_tokens: min_max_tokens} ->
          effective_min = max(min_tokens || min_max_tokens, min_max_tokens)

          opts
          |> Keyword.put(:temperature, temp)
          |> bump_max_tokens(effective_min)

        _ ->
          bump_max_tokens(opts, min_tokens)
      end
    else
      bump_max_tokens(opts, min_tokens)
    end
  end

  defp bump_max_tokens(opts, min_tokens) when is_integer(min_tokens) do
    Keyword.update(opts, :max_tokens, min_tokens, &max(&1, min_tokens))
  end

  defp bump_max_tokens(opts, _min_tokens), do: opts

  @doc """
  Check if a response was truncated due to length limit.
  """
  def truncated?(%ReqLLM.Response{} = response), do: response.finish_reason == :length

  @doc """
  Get combined text and thinking content from a response.
  """
  def combined_content(%ReqLLM.Response{} = response) do
    (ReqLLM.Response.text(response) || "") <> (ReqLLM.Response.thinking(response) || "")
  end

  @doc """
  Materialize a StreamResponse into a regular Response.
  """
  def materialize_stream(%ReqLLM.StreamResponse{} = stream_response) do
    {:ok, response} = ReqLLM.StreamResponse.to_response(stream_response)
    response
  end

  def materialize_stream(response), do: response
end
