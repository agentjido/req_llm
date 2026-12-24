defmodule Plumbline.Api.ReqLlmTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM do
    @function available_models: 0
    @function compact_context!: 2
    @function compact_context: 2
    @function embed: 2
    @function embed: 3
    @function evaluate!: 3
    @function evaluate: 3
    @function generate_image!: 2
    @function generate_image: 2
    @function generate_object!: 3
    @function generate_object!: 4
    @function generate_object: 3
    @function generate_object: 4
    @function generate_text!: 2
    @function generate_text!: 3
    @function generate_text: 2
    @function generate_text: 3
    @function generate_video: 2
    @function json_schema: 1
    @function ocr!: 2
    @function ocr!: 3
    @function ocr: 2
    @function ocr: 3
    @function ocr_file!: 2
    @function ocr_file!: 3
    @function ocr_file: 2
    @function ocr_file: 3
    @function plan: 2
    @function query_video: 2
    @function rerank!: 1
    @function rerank: 1
    @function retrieve_video_file: 2
    @function speak!: 2
    @function speak!: 3
    @function speak: 2
    @function speak: 3
    @function speak_detailed!: 2
    @function speak_detailed!: 3
    @function speak_detailed: 2
    @function speak_detailed: 3
    @function stream_image!: 2
    @function stream_image: 2
    @function stream_object!: 3
    @function stream_object: 3
    @function stream_object: 4
    @function stream_text!: 2
    @function stream_text: 2
    @function stream_text: 3
    @function transcribe!: 2
    @function transcribe!: 3
    @function transcribe: 2
    @function transcribe: 3
    @function transcribe_detailed!: 2
    @function transcribe_detailed!: 3
    @function transcribe_detailed: 2
    @function transcribe_detailed: 3
    @function upload_video_file: 2
    @function wait_video: 2
    @spec available_models(keyword()) :: [String.t()]
    @spec compact_context!(
            model_input(),
            ReqLLM.Context.t() | ReqLLM.Message.t() | String.t() | [term()] | nil,
            keyword()
          ) :: ReqLLM.Response.t() | no_return()
    @spec compact_context(
            model_input(),
            ReqLLM.Context.t() | ReqLLM.Message.t() | String.t() | [term()] | nil,
            keyword()
          ) :: {:error, term()} | {:ok, ReqLLM.Response.t()}
    @spec context(String.t() | [struct()] | struct()) :: ReqLLM.Context.t()
    @spec cosine_similarity([number()], [number()]) :: float()
    @spec evaluate!(model_input(), ReqLLM.Evaluation.state(), map(), keyword()) ::
            ReqLLM.Response.t() | no_return()
    @spec evaluate(model_input(), ReqLLM.Evaluation.state(), map(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Response.t()}
    @spec evaluation_models() :: [String.t()]
    @spec generate_image!(
            String.t() | struct() | {atom(), keyword()},
            ReqLLM.Context.t() | String.t() | list(),
            keyword()
          ) :: ReqLLM.Response.t() | no_return()
    @spec generate_image(
            String.t() | struct() | {atom(), keyword()},
            ReqLLM.Context.t() | String.t() | list(),
            keyword()
          ) :: {:error, term()} | {:ok, ReqLLM.Response.t()}
    @spec generate_video(model_input(), keyword(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Video.Task.t()}
    @spec get_key(String.t() | atom()) :: String.t() | nil
    @spec json_schema(keyword(), keyword()) :: map()
    @spec model!(model_input()) :: LLMDB.Model.t() | no_return()
    @spec model(static_model_input()) :: {:error, term()} | {:ok, LLMDB.Model.t()}
    @spec plan(model_input(), :chat | :object, keyword()) ::
            {:error, term()} | {:ok, plan_diagnostic()}
    @spec provider(atom()) ::
            {:error,
             ReqLLM.Error.Invalid.Provider.NotImplemented.t() | ReqLLM.Error.Invalid.Provider.t()}
            | {:ok, module()}
    @spec put_key(atom(), term()) :: :ok
    @spec query_video(model_input(), String.t(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Video.Task.t()}
    @spec rerank!(model_input(), keyword()) :: ReqLLM.RerankResponse.t() | no_return()
    @spec rerank(model_input(), keyword()) :: {:error, term()} | {:ok, ReqLLM.RerankResponse.t()}
    @spec retrieve_video_file(model_input(), String.t() | integer(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Video.File.t()}
    @spec stream_image!(
            String.t() | struct() | {atom(), keyword()},
            ReqLLM.Context.t() | String.t() | list(),
            keyword()
          ) :: ReqLLM.StreamResponse.t() | no_return()
    @spec stream_image(
            String.t() | struct() | {atom(), keyword()},
            ReqLLM.Context.t() | String.t() | list(),
            keyword()
          ) :: {:error, term()} | {:ok, ReqLLM.StreamResponse.t()}
    @spec stream_object!(
            generation_model_input(),
            ReqLLM.Context.prompt(),
            Zoi.Type.t() | keyword(),
            keyword()
          ) :: :ok
    @spec stream_text!(generation_model_input(), ReqLLM.Context.prompt(), keyword()) :: :ok
    @spec tool(keyword()) :: ReqLLM.Tool.t()
    @spec upload_video_file(model_input(), binary(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Video.File.t()}
    @spec wait_video(model_input(), String.t(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Video.Task.t()}
    @type generation_model_input() :: ReqLLM.Router.t() | model_input()
    @type model_input() :: static_model_input()
    @type plan_diagnostic() :: %{
            model: %{provider: atom(), id: String.t()},
            operation: :chat | :object,
            surface: atom(),
            transport: :finch | :req | :websocket,
            route: %{method: :post | :websocket, path: String.t()},
            options: %{canonical: [atom()], translated: [atom()]},
            fallbacks: [],
            warnings: [String.t()]
          }
    @type static_model_input() ::
            LLMDB.Model.t()
            | String.t()
            | map()
            | {atom(), String.t(), keyword()}
            | {atom(), keyword()}
  end
end
