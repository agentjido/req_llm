defmodule Plumbline.Api.Providers.OpenAiTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Providers.OpenAI do
    @function attach: 3
    @function attach_stream: 4
    @function base_url: 0
    @function build_body: 1
    @function decode_response: 1
    @function decode_stream_event: 2
    @function default_base_url: 0
    @function default_env_key: 0
    @function encode_body: 1
    @function extract_usage: 2
    @function prepare_request: 4
    @function provider_extended_generation_schema: 0
    @function provider_id: 0
    @function provider_schema: 0
    @function start_responses_session: 1
    @function supported_provider_options: 0
    @function translate_options: 3
    @spec attach_websocket_stream(LLMDB.Model.t(), ReqLLM.Context.t(), keyword()) ::
            {:error, term()} | {:ok, map()}
    @spec start_responses_session(LLMDB.Model.t(), keyword()) :: GenServer.on_start()
  end

  public_api ReqLLM.Providers.OpenAI.API do
    @callback attach_stream(LLMDB.Model.t(), ReqLLM.Context.t(), keyword(), atom()) ::
                {:error, Exception.t()} | {:ok, Finch.Request.t()}
    @callback attach_websocket_stream(LLMDB.Model.t(), ReqLLM.Context.t(), keyword()) ::
                {:error, Exception.t()} | {:ok, map()}
    @callback decode_response({Req.Request.t(), Req.Response.t()}) ::
                {Req.Request.t(), Exception.t() | Req.Response.t()}
    @callback decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
    @callback encode_body(Req.Request.t()) :: Req.Request.t()
    @callback path() :: String.t()
    @callback path(:edit) :: String.t()
    @optional_callbacks attach_websocket_stream: 3
    @optional_callbacks path: 1
  end

  public_api ReqLLM.Providers.OpenAI.AdapterHelpers do
    @spec add_parallel_tool_calls(map(), keyword(), keyword()) :: map()
    @spec add_response_format(map(), keyword()) :: map()
    @spec add_strict_to_tools(map()) :: map()
    @spec add_token_limits(map(), String.t(), keyword()) :: map()
    @spec codex_model?(term()) :: boolean()
    @spec deepseek_model?(term()) :: boolean()
    @spec ensure_all_properties_required(map()) :: map()
    @spec gpt41_model?(term()) :: boolean()
    @spec gpt4o_model?(term()) :: boolean()
    @spec gpt5_model?(term()) :: boolean()
    @spec gpt5_pro_model?(term()) :: boolean()
    @spec gpt63_astra_model?(term()) :: boolean()
    @spec gpt6_astra_model?(term()) :: boolean()
    @spec gpt6_model?(term()) :: boolean()
    @spec o_series_model?(term()) :: boolean()
    @spec reasoning_model?(term()) :: boolean()
    @spec required_reasoning_model?(term()) :: boolean()
    @spec responses_model?(term()) :: boolean()
    @spec search_preview_model?(term()) :: boolean()
    @spec translate_tool_choice_format(map()) :: map()
  end

  public_api ReqLLM.Providers.OpenAI.ChatAPI do
  end

  public_api ReqLLM.Providers.OpenAI.DecisionsAPI do
  end

  public_api ReqLLM.Providers.OpenAI.Files do
    @function delete!: 1
    @function delete: 1
    @function list!: 0
    @function list: 0
    @function retrieve!: 1
    @function retrieve: 1
    @function upload!: 1
    @function upload: 1
    @spec delete!(ReqLLM.Message.ContentPart.t() | String.t(), keyword()) ::
            boolean() | no_return()
    @spec delete(ReqLLM.Message.ContentPart.t() | String.t(), keyword()) ::
            {:error, Exception.t()} | {:ok, boolean()}
    @spec list!(keyword()) :: ReqLLM.Providers.OpenAI.Files.Page.t() | no_return()
    @spec list(keyword()) ::
            {:error, Exception.t()} | {:ok, ReqLLM.Providers.OpenAI.Files.Page.t()}
    @spec retrieve!(ReqLLM.Message.ContentPart.t() | String.t(), keyword()) ::
            ReqLLM.Message.ContentPart.t() | no_return()
    @spec retrieve(ReqLLM.Message.ContentPart.t() | String.t(), keyword()) ::
            {:error, Exception.t()} | {:ok, ReqLLM.Message.ContentPart.t()}
    @spec upload!(source(), keyword()) :: ReqLLM.Message.ContentPart.t() | no_return()
    @spec upload(source(), keyword()) ::
            {:error, Exception.t()} | {:ok, ReqLLM.Message.ContentPart.t()}
    @type source() ::
            ReqLLM.Message.ContentPart.t()
            | String.t()
            | {:binary, binary(), String.t(), String.t()}
            | {:binary, binary(), String.t()}
  end

  public_api ReqLLM.Providers.OpenAI.Files.Page do
    @struct files: :optional, has_more: :optional
    @type t() :: %ReqLLM.Providers.OpenAI.Files.Page{
            files: [ReqLLM.Message.ContentPart.t()],
            has_more: boolean()
          }
  end

  public_api ReqLLM.Providers.OpenAI.ImagesAPI do
    @function attach_stream: 4
    @function edit_image_form_multipart: 1
  end

  public_api ReqLLM.Providers.OpenAI.ParamProfiles do
    @function steps_for: 2
    @spec steps_for(ReqLLM.Provider.operation(), LLMDB.Model.t(), keyword()) :: [
            ReqLLM.ParamTransform.step()
          ]
    @type profile_name() :: atom()
  end

  public_api ReqLLM.Providers.OpenAI.ResponsesAPI do
    @function build_compact_body: 3
    @spec build_body(Req.Request.t() | map()) :: map()
    @spec build_compact_body(ReqLLM.Context.t(), String.t(), keyword() | map(), map() | nil) ::
            map()
    @spec compact_path() :: String.t()
    @spec decode_stream_event(map(), LLMDB.Model.t(), map() | nil) ::
            {[ReqLLM.StreamChunk.t()], map()}
    @spec init_stream_state() :: map()
  end

  public_api ReqLLM.Providers.OpenAI.ResponsesAPI.ItemTypes do
    @spec assistant_phases() :: [String.t()]
    @spec full_replay_item_types() :: [String.t()]
    @spec replayed_item_types() :: [String.t()]
    @spec timing_item_types() :: [String.t()]
    @spec tool_call_atom_keys() :: %{required(String.t()) => atom()}
    @spec tool_search_item_types() :: [String.t()]
  end

  public_api ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder do
  end
end
