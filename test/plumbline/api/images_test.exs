defmodule Plumbline.Api.ImagesTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Images do
    @function generate_image: 2
    @function stream_image!: 2
    @function stream_image: 2
    @spec drop_openai_only_options(keyword(), String.t()) :: {keyword(), [String.t()]}
    @spec generate_image(
            ReqLLM.model_input(),
            ReqLLM.Context.t() | String.t() | list(),
            keyword()
          ) ::
            {:error, term()} | {:ok, ReqLLM.Response.t()}
    @spec schema() :: NimbleOptions.t()
    @spec stream_image!(ReqLLM.model_input(), ReqLLM.Context.t() | String.t() | list(), keyword()) ::
            ReqLLM.StreamResponse.t() | no_return()
    @spec stream_image(ReqLLM.model_input(), ReqLLM.Context.t() | String.t() | list(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.StreamResponse.t()}
    @spec supported_models() :: [String.t()]
    @spec validate_model(ReqLLM.model_input()) :: {:error, term()} | {:ok, LLMDB.Model.t()}
  end

  public_api ReqLLM.Images.OpenAICompatible do
    @spec build_generation_body(keyword() | map()) :: map()
    @spec decode_response({Req.Request.t(), Req.Response.t()}) ::
            {Req.Request.t(), Exception.t() | Req.Response.t()}
    @spec decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
    @spec edit_image_form_multipart(keyword()) :: keyword()
    @spec gpt_image_model?(LLMDB.Model.t() | String.t() | nil) :: boolean()
    @spec image_context(term(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Context.t(), String.t()}
    @spec image_edit?(keyword() | map()) :: boolean()
    @spec media_type_for_output_format(String.t() | atom() | nil) :: String.t()
    @spec path(:edit | :generation) :: String.t()
    @spec request_option_keys() :: [atom()]
    @spec stream_generation_body(keyword(), String.t(), String.t()) :: map()
    @spec stream_request_headers([{String.t(), String.t()}], keyword()) :: [
            {String.t(), String.t()}
          ]
    @spec translate_options(keyword(), String.t() | nil) :: {keyword(), [String.t()]}
    @spec validate_options(keyword()) :: :ok | {:error, Exception.t()}
    @spec validate_stream_options(keyword()) :: :ok | {:error, Exception.t()}
  end
end
