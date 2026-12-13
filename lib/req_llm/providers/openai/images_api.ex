defmodule ReqLLM.Providers.OpenAI.ImagesAPI do
  @moduledoc """
  OpenAI Images API driver.

  A thin `ReqLLM.Providers.OpenAI.API` adapter over
  `ReqLLM.Images.OpenAICompatible`, which owns the encoding rules shared with
  every provider that speaks the same wire format. Option translation,
  validation, and body construction live there; this module only binds them to
  the OpenAI provider's endpoint driver contract.
  """

  @behaviour ReqLLM.Providers.OpenAI.API

  @doc "Builds a Finch request for an OpenAI image generation stream."
  @impl true
  def attach_stream(model, context, opts, finch_name) do
    ReqLLM.Providers.OpenAI.attach_stream(
      model,
      context,
      Keyword.put(opts, :operation, :image),
      finch_name
    )
  end

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response
  alias ReqLLM.Images.OpenAICompatible

  @impl true
  def path, do: OpenAICompatible.path(:generation)

  @impl true
  def path(:edit), do: OpenAICompatible.path(:edit)

  @impl true
  def build_body(_operation, %LLMDB.Model{} = model, context, opts) do
    opts_map = Map.new(opts)

    cond do
      Map.get(opts_map, :stream) == true ->
        prompt =
          case Map.get(opts_map, :prompt) do
            value when is_binary(value) ->
              value

            _other ->
              case OpenAICompatible.prompt_from_context(context) do
                {:ok, extracted} -> extracted
                _ -> ""
              end
          end

        OpenAICompatible.stream_generation_body(opts, prompt, model.provider_model_id || model.id)

      Map.has_key?(opts_map, :form_multipart) ->
        %{}

      true ->
        OpenAICompatible.build_generation_body(opts_map)
    end
  end

  @doc """
  Builds the `:form_multipart` keyword list for the `/images/edits` endpoint.

  This function keeps the existing OpenAI adapter API while the shared codec
  owns the implementation.
  """
  defdelegate edit_image_form_multipart(opts), to: OpenAICompatible

  @impl true
  @spec decode_response(Request.t(), Response.t()) :: {:ok, term()} | {:error, Exception.t()}
  defdelegate decode_response(request, response), to: OpenAICompatible

  @impl true
  defdelegate decode_stream_event(event, model), to: OpenAICompatible
end
