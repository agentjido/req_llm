defmodule ReqLLM.Images.OpenAIOptions do
  @moduledoc false

  # Each option must belong to exactly one group. Only wire options can
  # reach the provider. The context supplies the prompt.
  @wire_option_keys [
    :n,
    :size,
    :aspect_ratio,
    :output_format,
    :response_format,
    :quality,
    :style,
    :background,
    :moderation,
    :output_compression,
    :input_fidelity,
    :seed,
    :negative_prompt,
    :source_image,
    :source_image_media_type,
    :mask,
    :mask_media_type,
    :user,
    :stream,
    :partial_images
  ]

  @plumbing_option_keys [
    :provider_options,
    :req_http_options,
    :telemetry,
    :receive_timeout,
    :total_timeout,
    :stream_idle_timeout,
    :max_retries,
    :on_unsupported,
    :fixture
  ]

  @spec request_option_keys() :: [atom()]
  def request_option_keys, do: [:prompt | @wire_option_keys]

  @spec validate!(NimbleOptions.t()) :: :ok
  def validate!(schema) do
    keys = Keyword.keys(schema.schema)
    classified = @wire_option_keys ++ @plumbing_option_keys

    case {classified -- keys, keys -- classified} do
      {[], []} ->
        :ok

      {unknown, unclassified} ->
        raise CompileError,
          description:
            "#{inspect(__MODULE__)} image option classification is out of date; " <>
              "unknown: #{inspect(unknown)}, unclassified: #{inspect(unclassified)}"
    end
  end
end
