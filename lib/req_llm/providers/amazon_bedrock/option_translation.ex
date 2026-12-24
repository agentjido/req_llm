defmodule ReqLLM.Providers.AmazonBedrock.OptionTranslation do
  @moduledoc false

  alias ReqLLM.ModelHelpers
  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Providers.Anthropic.AdapterHelpers
  alias ReqLLM.Providers.Anthropic.PlatformReasoning

  @dialyzer :no_match

  # Translate reasoning_effort/reasoning_token_budget to Bedrock additionalModelRequestFields
  # Only for Claude models that support extended thinking
  @spec maybe_translate_reasoning_params(LLMDB.Model.t(), keyword()) :: keyword()
  def maybe_translate_reasoning_params(model, opts) do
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

  # Move :thinking from top-level opts to additionalModelRequestFields for Bedrock
  @spec move_thinking_to_additional_fields(keyword()) :: keyword()
  def move_thinking_to_additional_fields(opts), do: PlatformReasoning.move_fields(opts)

  @spec put_structured_output_mode(keyword(), String.t() | nil) :: keyword()
  def put_structured_output_mode(opts, "anthropic"),
    do:
      Keyword.put(
        opts,
        :anthropic_structured_output_mode,
        AdapterHelpers.structured_output_mode(opts)
      )

  def put_structured_output_mode(opts, _model_family),
    do: Keyword.put(opts, :anthropic_structured_output_mode, :auto)

  # Remove thinking from additional_model_request_fields after Options.process if needed
  # This is necessary because translate_options can't modify provider_options (they get restored)
  @spec maybe_clean_thinking_after_translation(
          keyword(),
          String.t() | nil,
          ReqLLM.Provider.operation()
        ) :: keyword()
  def maybe_clean_thinking_after_translation(opts, model_family, operation) do
    if model_family == "anthropic" do
      # Delegate to shared PlatformReasoning module
      PlatformReasoning.maybe_clean_thinking_after_translation(opts, operation)
    else
      opts
    end
  end
end
