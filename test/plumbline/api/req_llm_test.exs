if Version.match?(System.version(), "~> 1.20") do
  defmodule Plumbline.Api.ReqLLMTest do
    use Plumbline.APICase, async: true

    public_api ReqLLM do
      @type generation_model_input() :: model_input() | ReqLLM.Router.t()
      @type model_input() :: static_model_input()
      @type plan_diagnostic() :: %{
              model: %{provider: atom(), id: String.t()},
              operation: :chat | :object,
              surface: atom(),
              transport: :req | :finch | :websocket,
              route: %{method: :post | :websocket, path: String.t()},
              options: %{canonical: [atom()], translated: [atom()]},
              fallbacks: [],
              warnings: [String.t()]
            }
      @type static_model_input() ::
              String.t()
              | map()
              | {atom(), String.t(), keyword()}
              | {atom(), keyword()}
              | LLMDB.Model.t()
      @function available_models: 0
      @spec available_models(keyword()) :: [String.t()]
      @function compact_context: 2
      @spec compact_context(
              model_input(),
              ReqLLM.Context.t() | ReqLLM.Message.t() | [term()] | String.t() | nil,
              keyword()
            ) :: {:ok, ReqLLM.Response.t()} | {:error, term()}
      @function compact_context!: 2
      @spec compact_context!(
              model_input(),
              ReqLLM.Context.t() | ReqLLM.Message.t() | [term()] | String.t() | nil,
              keyword()
            ) :: ReqLLM.Response.t() | no_return()
      @spec context([struct()] | struct() | String.t()) :: ReqLLM.Context.t()
      @spec cosine_similarity([number()], [number()]) :: float()
      @function embed: 2
      @function embed: 3
      @function evaluate: 3
      @spec evaluate(model_input(), ReqLLM.Evaluation.state(), map(), keyword()) ::
              {:ok, ReqLLM.Response.t()} | {:error, term()}
      @function evaluate!: 3
      @spec evaluate!(model_input(), ReqLLM.Evaluation.state(), map(), keyword()) ::
              ReqLLM.Response.t() | no_return()
      @spec evaluation_models() :: [String.t()]
      @function generate_image: 2
      @spec generate_image(
              String.t() | {atom(), keyword()} | struct(),
              String.t() | list() | ReqLLM.Context.t(),
              keyword()
            ) :: {:ok, ReqLLM.Response.t()} | {:error, term()}
      @function generate_image!: 2
      @spec generate_image!(
              String.t() | {atom(), keyword()} | struct(),
              String.t() | list() | ReqLLM.Context.t(),
              keyword()
            ) :: ReqLLM.Response.t() | no_return()
      @function generate_object: 3
      @function generate_object: 4
      @function generate_object!: 3
      @function generate_object!: 4
      @function generate_text: 2
      @function generate_text: 3
      @function generate_text!: 2
      @function generate_text!: 3
      @function generate_video: 2
      @spec generate_video(model_input(), keyword(), keyword()) ::
              {:ok, ReqLLM.Video.Task.t()} | {:error, term()}
      @spec get_key(atom() | String.t()) :: String.t() | nil
      @function json_schema: 1
      @spec json_schema(keyword(), keyword()) :: map()
      @spec model(static_model_input()) :: {:ok, LLMDB.Model.t()} | {:error, term()}
      @spec model!(model_input()) :: LLMDB.Model.t() | no_return()
      @function ocr: 2
      @function ocr: 3
      @function ocr!: 2
      @function ocr!: 3
      @function ocr_file: 2
      @function ocr_file: 3
      @function ocr_file!: 2
      @function ocr_file!: 3
      @function plan: 2
      @spec plan(model_input(), :chat | :object, keyword()) ::
              {:ok, plan_diagnostic()} | {:error, term()}
      @spec provider(atom()) ::
              {:ok, module()}
              | {:error,
                 ReqLLM.Error.Invalid.Provider.t()
                 | ReqLLM.Error.Invalid.Provider.NotImplemented.t()}
      @spec put_key(atom(), term()) :: :ok
      @function query_video: 2
      @spec query_video(model_input(), String.t(), keyword()) ::
              {:ok, ReqLLM.Video.Task.t()} | {:error, term()}
      @function rerank: 1
      @spec rerank(model_input(), keyword()) ::
              {:ok, ReqLLM.RerankResponse.t()} | {:error, term()}
      @function rerank!: 1
      @spec rerank!(model_input(), keyword()) :: ReqLLM.RerankResponse.t() | no_return()
      @function retrieve_video_file: 2
      @spec retrieve_video_file(model_input(), String.t() | integer(), keyword()) ::
              {:ok, ReqLLM.Video.File.t()} | {:error, term()}
      @function speak: 2
      @function speak: 3
      @function speak!: 2
      @function speak!: 3
      @function speak_detailed: 2
      @function speak_detailed: 3
      @function speak_detailed!: 2
      @function speak_detailed!: 3
      @function stream_image: 2
      @spec stream_image(
              String.t() | {atom(), keyword()} | struct(),
              String.t() | list() | ReqLLM.Context.t(),
              keyword()
            ) :: {:ok, ReqLLM.StreamResponse.t()} | {:error, term()}
      @function stream_image!: 2
      @spec stream_image!(
              String.t() | {atom(), keyword()} | struct(),
              String.t() | list() | ReqLLM.Context.t(),
              keyword()
            ) :: ReqLLM.StreamResponse.t() | no_return()
      @function stream_object: 3
      @function stream_object: 4
      @function stream_object!: 3
      @function stream_object!: 4
      @function stream_text: 2
      @function stream_text: 3
      @function stream_text!: 2
      @function stream_text!: 3
      @spec tool(keyword()) :: ReqLLM.Tool.t()
      @function transcribe: 2
      @function transcribe: 3
      @function transcribe!: 2
      @function transcribe!: 3
      @function transcribe_detailed: 2
      @function transcribe_detailed: 3
      @function transcribe_detailed!: 2
      @function transcribe_detailed!: 3
      @function upload_video_file: 2
      @spec upload_video_file(model_input(), binary(), keyword()) ::
              {:ok, ReqLLM.Video.File.t()} | {:error, term()}
      @function wait_video: 2
      @spec wait_video(model_input(), String.t(), keyword()) ::
              {:ok, ReqLLM.Video.Task.t()} | {:error, term()}
    end
  end
end
