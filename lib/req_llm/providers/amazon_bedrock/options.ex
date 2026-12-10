defmodule ReqLLM.Providers.AmazonBedrock.Options do
  @moduledoc false

  import ReqLLM.Providers.AmazonBedrock.Endpoint,
    only: [compatible_api?: 1, endpoint: 1, inference_profile_arn: 1]

  import ReqLLM.Providers.AmazonBedrock.ModelFamily,
    only: [get_model_family: 1, openai_model_id: 1, request_model_id: 1]

  import ReqLLM.Providers.AmazonBedrock.Routing,
    only: [determine_use_converse: 2, mantle_responses_model?: 1]

  alias ReqLLM.Error.Invalid.Parameter, as: InvalidParameter
  alias ReqLLM.ModelHelpers
  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Providers.Anthropic.PlatformReasoning

  @dialyzer :no_match

  def pre_validate_options(operation, model, opts) do
    if operation in [:chat, :object] and endpoint(opts) == :runtime and compatible_api?(opts) and
         inference_profile_arn(opts) do
      raise InvalidParameter.exception(
              parameter: "inference_profile_arn requires runtime_api: :native on bedrock-runtime"
            )
    end

    if ModelHelpers.adaptive_thinking_required?(model) do
      PlatformReasoning.prepare_adaptive_options(operation, model, opts)
    else
      {maybe_translate_reasoning_params(model, opts), []}
    end
  end

  # Translate reasoning_effort/reasoning_token_budget to Bedrock additionalModelRequestFields
  # Only for Claude models that support extended thinking
  defp maybe_translate_reasoning_params(model, opts) do
    model_id = model.provider_model_id || model.id

    is_claude = String.contains?(model_id, "anthropic.claude")

    has_reasoning =
      ModelHelpers.reasoning_enabled?(model) or ModelHelpers.adaptive_thinking_required?(model)

    if is_claude and has_reasoning do
      {reasoning_effort, opts} = Keyword.pop(opts, :reasoning_effort)
      {reasoning_budget, opts} = Keyword.pop(opts, :reasoning_token_budget)

      cond do
        reasoning_budget && is_integer(reasoning_budget) ->
          PlatformReasoning.add_reasoning_to_additional_fields(opts, reasoning_budget, model)

        reasoning_effort && reasoning_effort != :none ->
          budget = Anthropic.map_reasoning_effort_to_budget(reasoning_effort)

          opts
          |> PlatformReasoning.add_reasoning_to_additional_fields(budget, model)
          |> PlatformReasoning.maybe_add_effort_to_additional_fields(reasoning_effort, model)

        true ->
          opts
      end
    else
      opts
    end
  end

  def translate_options(operation, model, opts) do
    # Delegate to native Anthropic option translation for Anthropic models
    # This ensures we get all Anthropic-specific handling (temperature/top_p conflicts,
    # reasoning effort, etc.) for free
    model_family = get_model_family(model.provider_model_id || model.id)

    cond do
      model_family == "anthropic" ->
        # Delegate temperature/top_p translation to Anthropic provider
        {translated_opts, warnings} =
          ReqLLM.Providers.Anthropic.translate_options(operation, model, opts)

        # For Bedrock, move :thinking from top-level to additionalModelRequestFields
        translated_opts = move_thinking_to_additional_fields(translated_opts)

        {translated_opts, warnings}

      compatible_api?(opts) and mantle_responses_model?(model) ->
        ReqLLM.Providers.OpenAI.translate_options(operation, as_openai_model(model), opts)

      true ->
        # Other model families: no translation needed yet
        {opts, []}
    end
  end

  defp as_openai_model(%LLMDB.Model{} = model) do
    model_id = request_model_id(model)
    %{model | provider: :openai, id: openai_model_id(model_id), provider_model_id: nil}
  end

  def tool_call_id_policy(_operation, model, opts) do
    model_id = model.provider_model_id || model.id
    use_converse = determine_use_converse(model_id, opts)
    family = get_model_family(model_id)

    cond do
      use_converse ->
        %{
          mode: :sanitize,
          invalid_chars_regex: ~r/[^A-Za-z0-9_-]/,
          max_length: 64,
          enforce_turn_boundary: true
        }

      family == "anthropic" ->
        %{
          mode: :sanitize,
          invalid_chars_regex: ~r/[^A-Za-z0-9_-]/,
          enforce_turn_boundary: true
        }

      true ->
        %{mode: :passthrough}
    end
  end

  # Move :thinking from top-level opts to additionalModelRequestFields for Bedrock
  defp move_thinking_to_additional_fields(opts), do: PlatformReasoning.move_fields(opts)
end
