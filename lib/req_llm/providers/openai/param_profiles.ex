defmodule ReqLLM.Providers.OpenAI.ParamProfiles do
  @moduledoc """
  Defines reusable parameter transformation profiles for OpenAI models.

  Profiles are composable sets of transformation rules that can be applied to model parameters.
  Rules are resolved from model metadata first, then inferred from capabilities.
  """

  alias ReqLLM.Providers.OpenAI.AdapterHelpers

  @type profile_name :: atom

  @profiles %{
    reasoning: [
      {:rename, :max_tokens, :max_completion_tokens,
       "Renamed :max_tokens to :max_completion_tokens for reasoning models"}
    ],
    no_temperature: [
      {:drop, :temperature, "This model does not support :temperature – dropped"}
    ],
    chat_latest: [
      {:rename, :max_tokens, :max_completion_tokens,
       "Renamed :max_tokens to :max_completion_tokens for this model"},
      {:drop, :temperature, "This model only supports temperature=1 (default) – dropped"},
      {:drop, :top_p, "This model does not support :top_p – dropped"}
    ],
    audio_output_chat: [
      {:set_default, :modalities, ["text", "audio"], nil},
      {:set_default, :audio, %{voice: "alloy", format: "mp3"}, nil}
    ],
    no_sampling_params: [
      {:drop, :temperature, "This model does not support sampling parameters – dropped"},
      {:drop, :top_p, "This model does not support sampling parameters – dropped"},
      {:drop, :top_k, "This model does not support sampling parameters – dropped"}
    ],
    gpt5_pro_reasoning: [
      {:set_default, :reasoning_effort, "high", "Set :reasoning_effort to high for GPT-5 Pro"},
      {:enforce_constant, :reasoning_effort, "high", :fix,
       "GPT-5 Pro only supports :reasoning_effort high – using high"}
    ]
  }

  @doc """
  Returns the composed transformation steps (profiles) for a given operation and model.

  Steps are resolved from model metadata first, then inferred from capabilities when missing.

  ## Examples

      iex> {:ok, model} = ReqLLM.model("openai:o3-mini")
      iex> steps = ReqLLM.Providers.OpenAI.ParamProfiles.steps_for(:chat, model)
      iex> length(steps) > 0
      true
  """
  @spec steps_for(ReqLLM.Provider.operation(), LLMDB.Model.t(), keyword()) :: [
          ReqLLM.ParamTransform.step()
        ]
  def steps_for(operation, %LLMDB.Model{} = model, opts \\ []) do
    profiles = profiles_for(operation, model, opts)

    canonical_steps = [
      {:transform, :reasoning_effort, &translate_reasoning_effort/1, nil},
      {:drop, :reasoning_token_budget, nil}
    ]

    canonical_steps ++
      Enum.flat_map(profiles, &Map.get(@profiles, &1, [])) ++
      sampling_hint_steps(operation, model)
  end

  defp sampling_hint_steps(operation, %LLMDB.Model{extra: extra})
       when operation in [:chat, :object] and is_map(extra) do
    case Map.get(extra, :temperature, Map.get(extra, "temperature")) do
      false -> Map.fetch!(@profiles, :no_sampling_params)
      _ -> []
    end
  end

  defp sampling_hint_steps(_operation, _model), do: []

  defp translate_reasoning_effort(:none), do: "none"
  defp translate_reasoning_effort(:minimal), do: "minimal"
  defp translate_reasoning_effort(:low), do: "low"
  defp translate_reasoning_effort(:medium), do: "medium"
  defp translate_reasoning_effort(:high), do: "high"
  defp translate_reasoning_effort(:xhigh), do: "xhigh"
  defp translate_reasoning_effort(:max), do: "max"
  defp translate_reasoning_effort(:default), do: nil
  defp translate_reasoning_effort(other), do: other

  defp profiles_for(operation, %LLMDB.Model{id: "chat-latest"}, _opts)
       when operation in [:chat, :object],
       do: [:chat_latest]

  defp profiles_for(:chat, %LLMDB.Model{} = model, opts) do
    []
    |> add_if(reasoning_model?(model), :reasoning)
    |> add_if(no_sampling_params?(model, opts), :no_sampling_params)
    |> add_if(temperature_unsupported?(model), :no_temperature)
    |> add_if(audio_output_chat_model?(model), :audio_output_chat)
    |> add_if(gpt5_pro_model?(model), :gpt5_pro_reasoning)
    |> Enum.uniq()
  end

  defp profiles_for(_op, _model, _opts), do: []

  defp reasoning_model?(%LLMDB.Model{capabilities: caps, id: model_name}) when is_map(caps) do
    has_reasoning_capability?(caps) || AdapterHelpers.reasoning_model?(model_name)
  end

  defp reasoning_model?(%LLMDB.Model{id: model_name}) do
    AdapterHelpers.reasoning_model?(model_name)
  end

  defp audio_output_chat_model?(%LLMDB.Model{id: "gpt-audio" <> _}), do: true
  defp audio_output_chat_model?(%LLMDB.Model{}), do: false

  defp has_reasoning_capability?(caps) do
    case caps[:reasoning] do
      true -> true
      %{enabled: true} -> true
      _ -> false
    end
  end

  defp no_sampling_params?(%LLMDB.Model{id: model_name}, opts) do
    AdapterHelpers.gpt5_model?(model_name) || AdapterHelpers.required_reasoning_model?(model_name) ||
      AdapterHelpers.o_series_model?(model_name) ||
      (AdapterHelpers.gpt6_model?(model_name) and opts[:reasoning_effort] not in [:none, "none"])
  end

  defp gpt5_pro_model?(%LLMDB.Model{id: model_name}) do
    AdapterHelpers.gpt5_pro_model?(model_name)
  end

  defp temperature_unsupported?(%LLMDB.Model{id: model_name}) do
    AdapterHelpers.o_series_model?(model_name)
  end

  defp add_if(list, true, item), do: [item | list]
  defp add_if(list, false, _item), do: list
end
