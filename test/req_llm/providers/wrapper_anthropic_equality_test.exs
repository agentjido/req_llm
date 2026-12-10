defmodule ReqLLM.Test.WrapperAnthropicReference.Azure do
  @moduledoc false

  alias ReqLLM.ModelHelpers
  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Providers.Anthropic.AdapterHelpers
  alias ReqLLM.Providers.Anthropic.PlatformReasoning

  require Logger

  def pre_validate_options(operation, model, opts) do
    {opts, warnings} =
      if ModelHelpers.adaptive_thinking_required?(model) do
        PlatformReasoning.prepare_adaptive_options(operation, model, opts)
      else
        {maybe_translate_reasoning_params(model, opts), []}
      end

    opts = warn_if_json_schema_response_format(opts)
    opts = warn_if_openai_specific_options(opts)
    {opts, warnings}
  end

  defp warn_if_json_schema_response_format(opts) do
    provider_opts = opts[:provider_options] || []
    response_format = opts[:response_format] || provider_opts[:response_format]

    is_json_schema =
      case response_format do
        %{type: "json_schema"} -> true
        %{"type" => "json_schema"} -> true
        _ -> false
      end

    if is_json_schema do
      Logger.warning(
        "response_format with json_schema is not supported for Claude models on Azure. " <>
          "Use generate_object/4 with a schema instead (tool-based structured output)."
      )

      opts
      |> Keyword.delete(:response_format)
      |> Keyword.update(:provider_options, [], &Keyword.delete(&1, :response_format))
    else
      opts
    end
  end

  defp warn_if_openai_specific_options(opts) do
    provider_opts = opts[:provider_options] || []

    if provider_opts[:service_tier] do
      Logger.warning(
        "service_tier is an OpenAI-specific option and is ignored for Claude models on Azure."
      )

      updated_provider_opts = Keyword.delete(provider_opts, :service_tier)
      Keyword.put(opts, :provider_options, updated_provider_opts)
    else
      opts
    end
  end

  def format_request(model_id, context, opts) do
    operation = opts[:operation]

    {context, opts} =
      if operation == :object do
        AdapterHelpers.prepare_structured_output_context(context, opts)
      else
        {context, opts}
      end

    context =
      ReqLLM.ToolCallIdCompat.apply_context_with_policy(
        context,
        tool_call_id_policy(),
        opts
      )

    model = %{model: model_id}

    body = Anthropic.Context.encode_request(context, model)

    default_max_tokens = if operation == :object, do: 4096, else: 1024

    body
    |> AdapterHelpers.maybe_add_param(:max_tokens, opts[:max_tokens] || default_max_tokens)
    |> AdapterHelpers.maybe_add_param(:temperature, opts[:temperature])
    |> AdapterHelpers.maybe_add_param(:top_p, opts[:top_p])
    |> AdapterHelpers.maybe_add_param(:top_k, opts[:top_k])
    |> AdapterHelpers.maybe_add_param(:stop_sequences, opts[:stop_sequences])
    |> AdapterHelpers.maybe_add_param(:stream, opts[:stream])
    |> AdapterHelpers.maybe_add_thinking(opts)
    |> AdapterHelpers.maybe_add_output_config(opts)
    |> maybe_add_tools(opts)
    |> Anthropic.maybe_apply_prompt_caching(opts)
  end

  defp maybe_add_tools(body, opts) do
    tools = Keyword.get(opts, :tools, [])

    tools =
      case tools do
        [] ->
          AdapterHelpers.extract_stub_tools_from_messages(body)

        tools when is_list(tools) ->
          tools
      end

    case tools do
      [] ->
        body

      tools when is_list(tools) ->
        anthropic_tools = Enum.map(tools, &tool_to_anthropic_format/1)
        body = Map.put(body, :tools, anthropic_tools)

        case Keyword.get(opts, :tool_choice) do
          nil -> body
          choice -> Map.put(body, :tool_choice, choice)
        end
    end
  end

  defp tool_to_anthropic_format(%ReqLLM.Tool{} = tool) do
    Anthropic.tool_to_anthropic_format(tool)
  end

  defp tool_to_anthropic_format(%{name: _, description: _, input_schema: _} = stub), do: stub

  defp tool_call_id_policy do
    %{
      mode: :sanitize,
      invalid_chars_regex: ~r/[^A-Za-z0-9_-]/,
      enforce_turn_boundary: true
    }
  end

  def parse_response(body, %LLMDB.Model{} = azure_model, opts) when is_map(body) do
    model_id =
      if azure_model.id do
        azure_model.id
      else
        Logger.debug(
          "Azure model ID is nil, using fallback 'azure-anthropic' for response tracking"
        )

        "azure-anthropic"
      end

    model_id = ReqLLM.ModelId.normalize(model_id, "azure-anthropic")
    anthropic_model = LLMDB.Model.new!(%{id: model_id, provider: :anthropic})

    {:ok, response} = Anthropic.Response.decode_response(body, anthropic_model)
    input_context = opts[:context] || %ReqLLM.Context{messages: []}
    merged_response = ReqLLM.Context.merge_response(input_context, response)

    final_response =
      if opts[:operation] == :object do
        AdapterHelpers.extract_and_set_object(merged_response)
      else
        merged_response
      end

    {:ok, final_response}
  end

  def init_stream_state do
    Anthropic.Response.init_stream_state()
  end

  def decode_stream_event(event, model) do
    Anthropic.Response.decode_stream_event(event, model)
  end

  def decode_stream_event(event, model, state) do
    Anthropic.Response.decode_stream_event(event, model, state)
  end

  def flush_stream_state(state) do
    model = LLMDB.Model.new!(%{id: "azure-anthropic", provider: :anthropic})
    Anthropic.Response.flush_stream_state(model, state)
  end

  def extract_usage(body, model) do
    Anthropic.extract_usage(body, model)
  end

  defp maybe_translate_reasoning_params(model, opts) do
    {reasoning_effort, opts} = Keyword.pop(opts, :reasoning_effort)
    {reasoning_budget, opts} = Keyword.pop(opts, :reasoning_token_budget)

    has_reasoning =
      ModelHelpers.reasoning_enabled?(model) or ModelHelpers.adaptive_thinking_required?(model)

    cond do
      has_reasoning && reasoning_budget && is_integer(reasoning_budget) ->
        opts
        |> PlatformReasoning.add_reasoning_to_additional_fields(reasoning_budget, model)
        |> ensure_min_max_tokens(reasoning_budget)
        |> set_reasoning_temperature(model)

      has_reasoning && reasoning_effort && reasoning_effort != :none ->
        budget = Anthropic.map_reasoning_effort_to_budget(reasoning_effort)

        opts
        |> PlatformReasoning.add_reasoning_to_additional_fields(budget, model)
        |> ensure_min_max_tokens(budget)
        |> set_reasoning_temperature(model)

      (reasoning_effort || reasoning_budget) && !has_reasoning ->
        Logger.warning(
          "Reasoning parameters ignored: model #{inspect(model.id)} does not support extended thinking"
        )

        opts

      true ->
        opts
    end
  end

  defp set_reasoning_temperature(opts, model) do
    existing_temp = Keyword.get(opts, :temperature)

    if existing_temp && existing_temp != 1.0 do
      Logger.warning(
        "Extended thinking requires temperature=1.0 for model #{inspect(model.id)}. " <>
          "Overriding your temperature=#{existing_temp} setting."
      )
    end

    Keyword.put(opts, :temperature, 1.0)
  end

  defp ensure_min_max_tokens(opts, budget_tokens) do
    min_tokens = budget_tokens + 201
    Keyword.update(opts, :max_tokens, min_tokens, fn current -> max(current, min_tokens) end)
  end
end

defmodule ReqLLM.Test.WrapperAnthropicReference.GoogleVertex do
  @moduledoc false

  alias ReqLLM.ModelHelpers
  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Providers.Anthropic.AdapterHelpers
  alias ReqLLM.Providers.Anthropic.PlatformReasoning

  def pre_validate_options(operation, model, opts) do
    if ModelHelpers.adaptive_thinking_required?(model) do
      PlatformReasoning.prepare_adaptive_options(operation, model, opts)
    else
      {maybe_translate_reasoning_params(model, opts), []}
    end
  end

  def format_request(_model_id, context, opts) do
    operation = opts[:operation]
    mode = AdapterHelpers.structured_output_mode(opts)

    {context, opts} =
      if operation == :object and mode != :json_schema do
        AdapterHelpers.prepare_structured_output_context(context, opts)
      else
        {context, opts}
      end

    model = %{model: opts[:model] || "claude-3-sonnet"}

    body = Anthropic.Context.encode_request(context, model)

    body = Map.delete(body, :model)

    default_max_tokens = if operation == :object, do: 4096, else: 1024

    body
    |> Map.put(:anthropic_version, "vertex-2023-10-16")
    |> AdapterHelpers.maybe_add_param(:max_tokens, opts[:max_tokens] || default_max_tokens)
    |> AdapterHelpers.maybe_add_param(:stream, opts[:stream])
    |> AdapterHelpers.maybe_add_param(:temperature, opts[:temperature])
    |> AdapterHelpers.maybe_add_param(:top_p, opts[:top_p])
    |> AdapterHelpers.maybe_add_param(:top_k, opts[:top_k])
    |> AdapterHelpers.maybe_add_param(:stop_sequences, opts[:stop_sequences])
    |> AdapterHelpers.maybe_add_thinking(opts)
    |> AdapterHelpers.maybe_add_output_config(opts)
    |> maybe_add_tools(opts)
    |> AdapterHelpers.maybe_add_output_format(operation, mode, opts)
    |> Anthropic.maybe_apply_prompt_caching(opts)
  end

  defp maybe_add_tools(body, opts) do
    tools = Keyword.get(opts, :tools, [])

    case tools do
      [] ->
        body

      tools when is_list(tools) ->
        anthropic_tools = Enum.map(tools, &Anthropic.tool_to_anthropic_format/1)
        body = Map.put(body, :tools, anthropic_tools)

        case Keyword.get(opts, :tool_choice) do
          nil -> body
          choice -> Map.put(body, :tool_choice, choice)
        end
    end
  end

  def parse_response(body, %LLMDB.Model{} = vertex_model, opts) when is_map(body) do
    model_id =
      ReqLLM.ModelId.normalize(Map.get(body, "model") || vertex_model, "vertex-anthropic")

    anthropic_model = LLMDB.Model.new!(%{id: model_id, provider: :anthropic})

    {:ok, response} = Anthropic.Response.decode_response(body, anthropic_model)
    input_context = opts[:context] || %ReqLLM.Context{messages: []}
    merged_response = ReqLLM.Context.merge_response(input_context, response)

    final_response =
      cond do
        opts[:operation] == :object and
            AdapterHelpers.structured_output_mode(opts) == :json_schema ->
          AdapterHelpers.extract_object_from_text(merged_response, opts)

        opts[:operation] == :object ->
          AdapterHelpers.extract_and_set_object(merged_response)

        true ->
          merged_response
      end

    {:ok, final_response}
  end

  def decode_stream_event(event, model) do
    Anthropic.Response.decode_stream_event(event, model)
  end

  def init_stream_state do
    Anthropic.Response.init_stream_state()
  end

  def decode_stream_event(event, model, state) do
    Anthropic.Response.decode_stream_event(event, model, state)
  end

  def flush_stream_state(model, state) do
    Anthropic.Response.flush_stream_state(model, state)
  end

  def extract_usage(body, model) do
    Anthropic.extract_usage(body, model)
  end

  defp maybe_translate_reasoning_params(model, opts) do
    has_reasoning =
      ModelHelpers.reasoning_enabled?(model) or ModelHelpers.adaptive_thinking_required?(model)

    if has_reasoning do
      {reasoning_effort, opts} = Keyword.pop(opts, :reasoning_effort)
      {reasoning_budget, opts} = Keyword.pop(opts, :reasoning_token_budget)

      cond do
        reasoning_budget && is_integer(reasoning_budget) ->
          opts
          |> PlatformReasoning.add_reasoning_to_additional_fields(reasoning_budget, model)
          |> ensure_min_max_tokens(reasoning_budget)
          |> Keyword.put(:temperature, 1.0)

        reasoning_effort && reasoning_effort != :none ->
          budget = Anthropic.map_reasoning_effort_to_budget(reasoning_effort)

          opts
          |> PlatformReasoning.add_reasoning_to_additional_fields(budget, model)
          |> ensure_min_max_tokens(budget)
          |> Keyword.put(:temperature, 1.0)

        true ->
          opts
      end
    else
      opts
    end
  end

  defp ensure_min_max_tokens(opts, budget_tokens) do
    min_tokens = budget_tokens + 201
    Keyword.update(opts, :max_tokens, min_tokens, fn current -> max(current, min_tokens) end)
  end
end

defmodule ReqLLM.Test.WrapperAnthropicReference.AmazonBedrock do
  @moduledoc false

  alias ReqLLM.Providers.AmazonBedrock
  alias ReqLLM.Providers.AmazonBedrock.PromptCache
  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Providers.Anthropic.AdapterHelpers

  def format_request(model_id, context, opts) do
    body = messages_body(context, opts)

    if ReqLLM.Providers.AmazonBedrock.compatible_api?(opts) do
      body
      |> Map.put(:model, model_id)
      |> AdapterHelpers.maybe_add_param(:stream, opts[:stream])
    else
      body
      |> Map.put(:anthropic_version, "bedrock-2023-05-31")
      |> maybe_add_anthropic_beta(opts)
    end
  end

  def mantle_headers(opts) do
    version = {"anthropic-version", "2023-06-01"}

    case anthropic_betas(opts) do
      [] -> [version]
      betas -> [version, {"anthropic-beta", Enum.join(betas, ",")}]
    end
  end

  defp messages_body(context, opts) do
    operation = opts[:operation]
    mode = AdapterHelpers.structured_output_mode(opts)

    {context, opts} =
      if operation == :object and mode != :json_schema do
        AdapterHelpers.prepare_structured_output_context(context, opts)
      else
        {context, opts}
      end

    model = %{model: opts[:model] || "claude-3-sonnet"}

    default_max_tokens = if operation == :object, do: 4096, else: 1024

    context
    |> Anthropic.Context.encode_request(model)
    |> Map.delete(:model)
    |> AdapterHelpers.maybe_add_param(:max_tokens, opts[:max_tokens] || default_max_tokens)
    |> AdapterHelpers.maybe_add_param(:temperature, opts[:temperature])
    |> AdapterHelpers.maybe_add_param(:top_p, opts[:top_p])
    |> AdapterHelpers.maybe_add_param(:top_k, opts[:top_k])
    |> AdapterHelpers.maybe_add_param(:stop_sequences, opts[:stop_sequences])
    |> AdapterHelpers.maybe_add_thinking(opts)
    |> maybe_add_output_effort(opts)
    |> AdapterHelpers.maybe_add_output_format(operation, mode, opts)
    |> maybe_add_tools(opts)
    |> Anthropic.maybe_apply_prompt_caching(PromptCache.to_anthropic_opts(opts))
  end

  defp maybe_add_output_effort(body, opts) do
    case get_in(opts, [:provider_options, :additional_model_request_fields, :output_config]) do
      %{effort: effort} when is_binary(effort) ->
        Map.update(body, :output_config, %{effort: effort}, &Map.put(&1, :effort, effort))

      _ ->
        body
    end
  end

  defp maybe_add_anthropic_beta(body, opts) do
    case anthropic_betas(opts) do
      [] -> body
      betas -> Map.put(body, :anthropic_beta, betas)
    end
  end

  defp anthropic_betas(opts) do
    case get_in(opts, [:provider_options, :anthropic_beta]) do
      betas when is_list(betas) -> betas
      _none -> []
    end
  end

  defp maybe_add_tools(body, opts) do
    tools = Keyword.get(opts, :tools, [])

    tools =
      case tools do
        [] ->
          AdapterHelpers.extract_stub_tools_from_messages(body)

        tools when is_list(tools) ->
          tools
      end

    case tools do
      [] ->
        body

      tools when is_list(tools) ->
        anthropic_tools = Enum.map(tools, &tool_to_anthropic_format/1)
        body = Map.put(body, :tools, search_tools(opts) ++ anthropic_tools)

        case Keyword.get(opts, :tool_choice) do
          nil -> body
          choice -> Map.put(body, :tool_choice, Anthropic.normalize_tool_choice(choice))
        end
    end
  end

  defp search_tools(opts) do
    case get_in(opts, [:provider_options, :tool_search]) do
      config when is_map(config) -> [Anthropic.build_tool_search_tool(config)]
      _none -> []
    end
  end

  defp tool_to_anthropic_format(%ReqLLM.Tool{} = tool) do
    Anthropic.tool_to_anthropic_format(tool)
  end

  defp tool_to_anthropic_format(%{name: _, description: _, input_schema: _} = stub), do: stub

  def parse_response(body, opts) when is_map(body) do
    model_id =
      ReqLLM.ModelId.normalize(Map.get(body, "model") || opts[:model], "bedrock-anthropic")

    model = LLMDB.Model.new!(%{id: model_id, provider: :anthropic})

    {:ok, response} = Anthropic.Response.decode_response(body, model)
    input_context = opts[:context] || %ReqLLM.Context{messages: []}
    merged_response = ReqLLM.Context.merge_response(input_context, response)

    final_response =
      cond do
        opts[:operation] == :object and
            AdapterHelpers.structured_output_mode(opts) == :json_schema ->
          AdapterHelpers.extract_object_from_text(merged_response, opts)

        opts[:operation] == :object ->
          AdapterHelpers.extract_and_set_object(merged_response)

        true ->
          merged_response
      end

    {:ok, final_response}
  end

  def parse_stream_chunk(chunk, opts) when is_map(chunk) do
    with {:ok, event} <- AmazonBedrock.Response.unwrap_stream_chunk(chunk) do
      model_id = ReqLLM.ModelId.normalize(opts[:model], "bedrock-anthropic")
      model = LLMDB.Model.new!(%{id: model_id, provider: :anthropic})

      chunks = Anthropic.Response.decode_stream_event(%{data: event}, model)

      case chunks do
        [chunk | _] -> {:ok, chunk}
        [] -> {:ok, nil}
      end
    end
  rescue
    e -> {:error, "Failed to parse stream chunk: #{inspect(e)}"}
  end

  def extract_usage(body, model) do
    Anthropic.extract_usage(body, model)
  end
end

defmodule ReqLLM.Providers.WrapperAnthropicEqualityTest do
  @moduledoc """
  Proves that the Azure, Google Vertex, and Amazon Bedrock Anthropic formatters
  produce the same request bodies, option translations, log lines, and decoded
  responses after they moved to the shared Anthropic Messages helpers.

  The reference modules above are the formatter functions as they were before
  the change, with comments removed.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.{AmazonBedrock, Azure, GoogleVertex}
  alias ReqLLM.Test.WrapperAnthropicReference, as: Ref

  @pairs [
    {:azure, Ref.Azure, Azure.Anthropic},
    {:google_vertex, Ref.GoogleVertex, GoogleVertex.Anthropic},
    {:amazon_bedrock, Ref.AmazonBedrock, AmazonBedrock.Anthropic}
  ]

  defp run(fun) do
    {result, log} =
      with_log(fn ->
        try do
          {:ok, scrub(fun.())}
        rescue
          _error in FunctionClauseError -> {:raised, FunctionClauseError}
          error -> {:raised, error.__struct__, Exception.message(error)}
        end
      end)

    {result, strip_log_time(log)}
  end

  defp scrub(%Splode.Stacktrace{}), do: :stacktrace

  defp scrub(%{__struct__: struct} = value),
    do: struct!(struct, value |> Map.from_struct() |> scrub())

  defp scrub(value) when is_map(value), do: Map.new(value, fn {k, v} -> {k, scrub(v)} end)
  defp scrub(value) when is_list(value), do: Enum.map(value, &scrub/1)

  defp scrub(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> scrub() |> List.to_tuple()

  defp scrub(value), do: value

  defp strip_log_time(log) do
    log
    |> String.split("\n", trim: true)
    |> Enum.map(&String.replace(&1, ~r/^\S+\s+/, ""))
  end

  defp compare!(label, old_fun, new_fun) do
    old = run(old_fun)
    new = run(new_fun)
    assert old == new, "difference for #{inspect(label)}"
    Process.put(:comparisons, Process.get(:comparisons, 0) + 1)
    old
  end

  defp lookup_tool do
    ReqLLM.Tool.new!(
      name: "lookup",
      description: "Look up a value",
      parameter_schema: [q: [type: :string, required: true]],
      callback: fn _ -> {:ok, "ok"} end
    )
  end

  defp deferred_tool do
    ReqLLM.Tool.new!(
      name: "deferred_lookup",
      description: "Deferred lookup",
      parameter_schema: [q: [type: :string]],
      provider_options: [defer_loading: true],
      callback: fn _ -> {:ok, "ok"} end
    )
  end

  defp compiled_schema do
    {:ok, compiled} =
      ReqLLM.Schema.compile(
        name: [type: :string, required: true],
        age: [type: :integer],
        tags: [type: {:list, :string}]
      )

    compiled
  end

  defp cached(text), do: ContentPart.text(text, %{cache_control: %{type: "ephemeral"}})

  defp contexts do
    tool_call = ReqLLM.ToolCall.new("call.1:x", "lookup", ~s({"q":"a"}))
    tool_call_b = ReqLLM.ToolCall.new("toolu_02", "lookup", ~s({"q":"b"}))

    %{
      simple: Context.new([Context.user("Hello")]),
      system_string: Context.new([Context.system("You are helpful"), Context.user("Hello")]),
      system_parts:
        Context.new([
          Context.system([ContentPart.text("Part one"), ContentPart.text("Part two")]),
          Context.user("Hello")
        ]),
      multi_turn:
        Context.new([
          Context.system("Sys"),
          Context.user("One"),
          Context.assistant("Two"),
          Context.user("Three")
        ]),
      images:
        Context.new([
          Context.user([
            ContentPart.text("Describe"),
            ContentPart.image(<<137, 80, 78, 71>>, "image/png"),
            ContentPart.image_url("https://example.com/cat.jpg")
          ])
        ]),
      documents:
        Context.new([
          Context.user([
            ContentPart.text("Summarize"),
            ContentPart.file("%PDF-1.4 test", "doc.pdf", "application/pdf"),
            ContentPart.file("plain text body", "notes.txt", "text/plain")
          ])
        ]),
      tool_history:
        Context.new([
          Context.user("Look up a"),
          Context.assistant("", tool_calls: [tool_call, tool_call_b]),
          Context.tool_result("call.1:x", "lookup", "result a"),
          Context.tool_result("toolu_02", "lookup", "result b"),
          Context.user("Thanks")
        ]),
      thinking:
        Context.new([
          Context.user("Think"),
          Context.assistant([
            ContentPart.thinking("Reasoning here", %{signature: "sig-abc"}),
            ContentPart.text("Answer")
          ]),
          Context.user("Again")
        ]),
      cache_control:
        Context.new([
          Context.system([cached("Cached system")]),
          Context.user([cached("Cached user")]),
          Context.assistant("Reply"),
          Context.user("Next")
        ])
    }
  end

  defp tool_choices do
    [
      nil,
      :auto,
      "auto",
      :required,
      :none,
      {:tool, "lookup"},
      %{type: "tool", name: "lookup"},
      %{"type" => "any"}
    ]
  end

  defp request_options do
    base = [
      [],
      [max_tokens: 100, temperature: 0.3, top_p: 0.9, top_k: 40, stop_sequences: ["END"]],
      [temperature: 1.0, max_tokens: 5000],
      [model: "claude-sonnet-4-5@20250929"],
      [anthropic_prompt_cache: true],
      [anthropic_prompt_cache: true, anthropic_prompt_cache_ttl: "1h"],
      [anthropic_prompt_cache: true, anthropic_cache_messages: true],
      [anthropic_prompt_cache: true, anthropic_cache_messages: -2],
      [provider_options: [prompt_cache: true, prompt_cache_ttl: "1h", cache_messages: true]],
      [
        provider_options: [
          additional_model_request_fields: %{thinking: %{type: "enabled", budget_tokens: 2000}}
        ]
      ],
      [
        provider_options: [
          additional_model_request_fields: %{
            thinking: %{type: "adaptive"},
            output_config: %{effort: "high"}
          }
        ]
      ],
      [
        provider_options: [
          additional_model_request_fields: %{"thinking" => %{"type" => "adaptive"}}
        ]
      ],
      [provider_options: [additional_model_request_fields: %{thinking: %{type: "disabled"}}]],
      [
        provider_options: [
          additional_model_request_fields: %{
            thinking: %{type: "enabled", budget_tokens: 2000}
          }
        ],
        tools: [lookup_tool()],
        tool_choice: %{type: "tool", name: "lookup"}
      ],
      [provider_options: [anthropic_beta: ["context-1m-2025-08-07", "other-beta"]]],
      [provider_options: [endpoint: :mantle]],
      [provider_options: [endpoint: :mantle, anthropic_beta: ["context-1m-2025-08-07"]]],
      [provider_options: [runtime_api: :compatible]],
      [provider_options: [tool_search: %{}], tools: [lookup_tool(), deferred_tool()]],
      [provider_options: [tool_search: %{variant: :regex}], tools: [lookup_tool()]],
      [provider_options: [tool_search: %{}]],
      [tools: [lookup_tool(), deferred_tool()], anthropic_prompt_cache: true]
    ]

    tools = for choice <- tool_choices(), do: [tools: [lookup_tool()], tool_choice: choice]

    stub =
      for choice <- tool_choices() do
        [
          tools: [
            %{name: "stub", description: "Stub", input_schema: %{type: "object", properties: %{}}}
          ],
          tool_choice: choice
        ]
      end

    Enum.map(base ++ tools ++ stub, fn opts ->
      Enum.reject(opts, fn {key, value} -> key == :tool_choice and is_nil(value) end)
    end)
  end

  defp object_options do
    schema = compiled_schema()

    [
      [compiled_schema: schema],
      [compiled_schema: schema, max_tokens: 300],
      [compiled_schema: schema, anthropic_structured_output_mode: :json_schema],
      [
        compiled_schema: schema,
        provider_options: [anthropic_structured_output_mode: :json_schema]
      ],
      [
        compiled_schema: schema,
        anthropic_structured_output_mode: :json_schema,
        provider_options: [
          additional_model_request_fields: %{
            thinking: %{type: "adaptive"},
            output_config: %{effort: "low"}
          }
        ]
      ],
      [compiled_schema: schema, tools: [lookup_tool()]],
      [compiled_schema: schema, provider_options: [endpoint: :mantle]]
    ]
  end

  describe "format_request/3" do
    test "chat bodies are equal for every context, option set, and stream flag" do
      for {platform, old, new} <- @pairs,
          {context_name, context} <- contexts(),
          opts <- request_options(),
          stream <- [false, true] do
        opts = Keyword.merge(opts, operation: :chat, stream: stream)

        compare!(
          {platform, context_name, opts},
          fn -> old.format_request("claude-sonnet-4-5", context, opts) end,
          fn -> new.format_request("claude-sonnet-4-5", context, opts) end
        )
      end

      assert Process.get(:comparisons) >= 1000
    end

    test "object bodies are equal for every structured output mode" do
      for {platform, old, new} <- @pairs,
          {context_name, context} <- Map.take(contexts(), [:simple, :system_string, :thinking]),
          opts <- object_options(),
          stream <- [false, true] do
        opts = Keyword.merge(opts, operation: :object, stream: stream)

        compare!(
          {platform, context_name, opts},
          fn -> normalize_tools(old.format_request("claude-sonnet-4-5", context, opts)) end,
          fn -> normalize_tools(new.format_request("claude-sonnet-4-5", context, opts)) end
        )
      end
    end

    test "invalid tool entries fail the same way" do
      bad_inputs = [
        [tools: [%{"name" => "s", "description" => "d", "input_schema" => %{}}]],
        [tools: [%{other: 1}]],
        [tools: nil],
        [tools: [lookup_tool()], tool_choice: :bogus]
      ]

      for {platform, old, new} <- @pairs, opts <- bad_inputs do
        compare!(
          {platform, opts},
          fn -> old.format_request("m", contexts().simple, opts) end,
          fn -> new.format_request("m", contexts().simple, opts) end
        )
      end
    end
  end

  defp normalize_tools(body) do
    Map.update(body, :tools, nil, fn tools ->
      Enum.map(tools, fn tool -> Map.delete(tool, :callback) end)
    end)
  end

  describe "Amazon Bedrock mantle headers" do
    test "are equal" do
      for opts <- [
            [],
            [provider_options: [anthropic_beta: ["a", "b"]]],
            [provider_options: [anthropic_beta: "a"]]
          ] do
        compare!(
          {:mantle_headers, opts},
          fn -> Ref.AmazonBedrock.mantle_headers(opts) end,
          fn -> AmazonBedrock.Anthropic.mantle_headers(opts) end
        )
      end
    end
  end

  defp budget_model(provider, id) do
    LLMDB.Model.new!(%{
      provider: provider,
      id: id,
      capabilities: %{reasoning: %{enabled: true}}
    })
  end

  defp plain_model(provider, id) do
    LLMDB.Model.new!(%{
      provider: provider,
      id: id,
      capabilities: %{reasoning: %{enabled: false}}
    })
  end

  defp adaptive_model(provider, id) do
    LLMDB.Model.new!(%{
      provider: provider,
      id: id,
      capabilities: %{
        reasoning: %{
          enabled: true,
          thinking: %{types: ["adaptive"]},
          effort: %{supported: true, values: ["low", "medium", "high", "max"]}
        }
      }
    })
  end

  defp reasoning_inputs do
    reasoning = [
      [],
      [reasoning_effort: :low],
      [reasoning_effort: :medium],
      [reasoning_effort: :high],
      [reasoning_effort: :minimal],
      [reasoning_effort: :xhigh],
      [reasoning_effort: :none],
      [reasoning_effort: "medium"],
      [reasoning_effort: nil],
      [reasoning_token_budget: 4000],
      [reasoning_token_budget: 4000, reasoning_effort: :low],
      [reasoning_token_budget: "4000", reasoning_effort: :high],
      [reasoning_token_budget: nil],
      [provider_options: [reasoning_effort: :high]]
    ]

    extras = [
      [],
      [max_tokens: 1000],
      [max_tokens: 10_000],
      [temperature: 0.5],
      [temperature: 1.0, max_tokens: 1000],
      [provider_options: [service_tier: "priority"]],
      [response_format: %{type: "json_schema"}],
      [provider_options: [response_format: %{"type" => "json_schema"}]]
    ]

    for r <- reasoning, e <- extras do
      provider_options =
        Keyword.get(r, :provider_options, []) ++ Keyword.get(e, :provider_options, [])

      merged = Keyword.merge(Keyword.delete(r, :provider_options), e)

      if provider_options == [],
        do: Keyword.delete(merged, :provider_options),
        else: Keyword.put(merged, :provider_options, provider_options)
    end
  end

  describe "pre_validate_options/3" do
    test "translated options, warnings, and log lines are equal" do
      pairs = [
        {:azure, Ref.Azure, Azure.Anthropic, "claude-sonnet-4-5"},
        {:google_vertex, Ref.GoogleVertex, GoogleVertex.Anthropic, "claude-sonnet-4-5@20250929"}
      ]

      for {platform, old, new, id} <- pairs,
          model <- [
            budget_model(platform, id),
            plain_model(platform, id),
            adaptive_model(platform, "claude-opus-4-6")
          ],
          operation <- [:chat, :object],
          opts <- reasoning_inputs() do
        compare!(
          {platform, model.id, model.capabilities, operation, opts},
          fn -> old.pre_validate_options(operation, model, opts) end,
          fn -> new.pre_validate_options(operation, model, opts) end
        )
      end
    end
  end

  defp response_bodies do
    usage = %{"input_tokens" => 10, "output_tokens" => 20}

    cache_usage =
      Map.merge(usage, %{
        "cache_read_input_tokens" => 5,
        "cache_creation_input_tokens" => 7,
        "server_tool_use" => %{"web_search_requests" => 1}
      })

    base = %{
      "id" => "msg_1",
      "type" => "message",
      "role" => "assistant",
      "model" => "claude-sonnet-4-5-20250929",
      "usage" => usage
    }

    texts = [
      %{"content" => [%{"type" => "text", "text" => "Hello"}], "stop_reason" => "end_turn"},
      %{
        "content" => [%{"type" => "text", "text" => ~s({"name":"Ada","age":3})}],
        "stop_reason" => "end_turn"
      },
      %{
        "content" => [
          %{"type" => "thinking", "thinking" => "Hmm", "signature" => "sig-1"},
          %{"type" => "redacted_thinking", "data" => "opaque"},
          %{"type" => "text", "text" => "Done"}
        ],
        "stop_reason" => "end_turn"
      },
      %{
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "toolu_1",
            "name" => "lookup",
            "input" => %{"q" => "a"}
          }
        ],
        "stop_reason" => "tool_use"
      },
      %{
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "toolu_2",
            "name" => "structured_output",
            "input" => %{"name" => "Ada", "age" => 3}
          }
        ],
        "stop_reason" => "tool_use"
      },
      %{"content" => [%{"type" => "text", "text" => "cut"}], "stop_reason" => "max_tokens"},
      %{
        "content" => [%{"type" => "text", "text" => "x"}],
        "stop_reason" => "stop_sequence",
        "stop_sequence" => "END"
      },
      %{"content" => [], "stop_reason" => "refusal"},
      %{"content" => [%{"type" => "text", "text" => "c"}], "usage" => cache_usage}
    ]

    with_model = Enum.map(texts, &Map.merge(base, &1))
    without_model = Enum.map(with_model, &Map.delete(&1, "model"))

    errors = [
      %{"type" => "error", "error" => %{"type" => "overloaded_error", "message" => "busy"}},
      %{}
    ]

    with_model ++ without_model ++ errors
  end

  defp decode_options do
    context = Context.new([Context.user("Hi")])

    [
      [],
      [context: context],
      [operation: :chat, context: context],
      [operation: :object, context: context],
      [operation: :object, anthropic_structured_output_mode: :json_schema],
      [operation: :object, provider_options: [anthropic_structured_output_mode: :json_schema]],
      [operation: :object, model: "anthropic.claude-haiku-4-5-20251001-v1:0"]
    ]
  end

  describe "parse_response" do
    test "decoded responses are equal" do
      models = [
        LLMDB.Model.new!(%{provider: :azure, id: "claude-sonnet-4-5"}),
        LLMDB.Model.new!(%{provider: :google_vertex, id: "claude-sonnet-4-5@20250929"})
      ]

      for body <- response_bodies(), opts <- decode_options() do
        for model <- models,
            {old, new} <- [
              {Ref.Azure, Azure.Anthropic},
              {Ref.GoogleVertex, GoogleVertex.Anthropic}
            ] do
          compare!(
            {old, model.id, body, opts},
            fn -> old.parse_response(body, model, opts) end,
            fn -> new.parse_response(body, model, opts) end
          )
        end

        compare!(
          {:amazon_bedrock, body, opts},
          fn -> Ref.AmazonBedrock.parse_response(body, opts) end,
          fn -> AmazonBedrock.Anthropic.parse_response(body, opts) end
        )

        compare!(
          {:amazon_bedrock_map, body, opts},
          fn -> Ref.AmazonBedrock.parse_response(body, Map.new(opts)) end,
          fn -> AmazonBedrock.Anthropic.parse_response(body, Map.new(opts)) end
        )
      end
    end

    test "usage extraction is equal" do
      model = LLMDB.Model.new!(%{provider: :anthropic, id: "claude-sonnet-4-5"})

      for {_platform, old, new} <- @pairs, body <- response_bodies() ++ [nil] do
        compare!(
          {:extract_usage, old, body},
          fn -> old.extract_usage(body, model) end,
          fn -> new.extract_usage(body, model) end
        )
      end
    end
  end

  defp stream_events do
    [
      %{
        "type" => "message_start",
        "message" => %{
          "id" => "msg_1",
          "model" => "claude-sonnet-4-5",
          "usage" => %{
            "input_tokens" => 10,
            "output_tokens" => 1,
            "cache_read_input_tokens" => 4,
            "cache_creation_input_tokens" => 2
          }
        }
      },
      %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => %{"type" => "thinking", "thinking" => ""}
      },
      %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "thinking_delta", "thinking" => "Hmm"}
      },
      %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "signature_delta", "signature" => "sig-1"}
      },
      %{"type" => "content_block_stop", "index" => 0},
      %{
        "type" => "content_block_start",
        "index" => 1,
        "content_block" => %{"type" => "text", "text" => ""}
      },
      %{
        "type" => "content_block_delta",
        "index" => 1,
        "delta" => %{"type" => "text_delta", "text" => "Hello"}
      },
      %{"type" => "content_block_stop", "index" => 1},
      %{
        "type" => "content_block_start",
        "index" => 2,
        "content_block" => %{
          "type" => "tool_use",
          "id" => "toolu_1",
          "name" => "lookup",
          "input" => %{}
        }
      },
      %{
        "type" => "content_block_delta",
        "index" => 2,
        "delta" => %{"type" => "input_json_delta", "partial_json" => ~s({"q":"a"})}
      },
      %{"type" => "content_block_stop", "index" => 2},
      %{
        "type" => "message_delta",
        "delta" => %{"stop_reason" => "tool_use"},
        "usage" => %{"output_tokens" => 30}
      },
      %{"type" => "message_stop"},
      %{"type" => "ping"},
      %{"type" => "error", "error" => %{"type" => "overloaded_error", "message" => "busy"}}
    ]
  end

  describe "stream decoding" do
    test "Azure and Vertex stream events and flushed state are equal" do
      model = LLMDB.Model.new!(%{provider: :anthropic, id: "claude-sonnet-4-5"})

      for {platform, old, new} <- Enum.take(@pairs, 2) do
        {old_state, new_state} =
          Enum.reduce(stream_events(), {old.init_stream_state(), new.init_stream_state()}, fn
            event, {old_state, new_state} ->
              compare!(
                {platform, :decode2, event},
                fn -> old.decode_stream_event(%{data: event}, model) end,
                fn -> new.decode_stream_event(%{data: event}, model) end
              )

              {:ok, {old_chunks, old_next}} =
                elem(run(fn -> old.decode_stream_event(%{data: event}, model, old_state) end), 0)

              {:ok, {new_chunks, new_next}} =
                elem(run(fn -> new.decode_stream_event(%{data: event}, model, new_state) end), 0)

              assert old_chunks == new_chunks
              Process.put(:comparisons, Process.get(:comparisons, 0) + 1)
              {old_next, new_next}
          end)

        assert old_state == new_state

        case platform do
          :azure ->
            compare!(
              {platform, :flush},
              fn -> old.flush_stream_state(old_state) end,
              fn -> new.flush_stream_state(new_state) end
            )

          :google_vertex ->
            compare!(
              {platform, :flush},
              fn -> old.flush_stream_state(model, old_state) end,
              fn -> new.flush_stream_state(model, new_state) end
            )
        end
      end
    end

    test "Bedrock stream chunks are equal" do
      chunks =
        Enum.map(stream_events(), fn event ->
          %{"chunk" => %{"bytes" => Base.encode64(Jason.encode!(event))}}
        end) ++ [%{"chunk" => %{"bytes" => "!!!"}}, %{"chunk" => %{}}, %{}]

      for chunk <- chunks, opts <- [%{}, [], [model: "anthropic.claude-haiku-4-5"]] do
        compare!(
          {:bedrock_stream, chunk, opts},
          fn -> Ref.AmazonBedrock.parse_stream_chunk(chunk, opts) end,
          fn -> AmazonBedrock.Anthropic.parse_stream_chunk(chunk, opts) end
        )
      end
    end
  end
end
