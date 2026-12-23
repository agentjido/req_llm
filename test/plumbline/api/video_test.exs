defmodule Plumbline.Api.VideoTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Video do
    @function generate_video: 2
    @function query_video: 2
    @function retrieve_file: 2
    @function upload_file: 2
    @function wait_video: 2
    @spec generate_video(ReqLLM.model_input(), keyword(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Video.Task.t()}
    @spec query_video(ReqLLM.model_input(), String.t(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Video.Task.t()}
    @spec retrieve_file(ReqLLM.model_input(), file_id(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Video.File.t()}
    @spec schema() :: NimbleOptions.t()
    @spec supported_models() :: [String.t()]
    @spec upload_file(ReqLLM.model_input(), binary(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Video.File.t()}
    @spec validate_model(ReqLLM.model_input()) :: {:error, term()} | {:ok, LLMDB.Model.t()}
    @spec wait_video(ReqLLM.model_input(), String.t(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Video.Task.t()}
    @type file_id() :: String.t() | integer()
  end

  public_api ReqLLM.Video.File do
    @struct bytes: :optional,
            file_id: :required,
            filename: :optional,
            provider_meta: :optional,
            purpose: :optional,
            url: :optional
    @type t() :: %ReqLLM.Video.File{
            bytes: integer() | nil,
            file_id: String.t() | integer(),
            filename: String.t() | nil,
            provider_meta: map(),
            purpose: String.t() | nil,
            url: String.t() | nil
          }
  end

  public_api ReqLLM.Video.Task do
    @struct deadline_at: :optional,
            error: :optional,
            file_id: :optional,
            model: :optional,
            provider: :optional,
            provider_meta: :optional,
            status: :optional,
            task_id: :required,
            url: :optional
    @type t() :: %ReqLLM.Video.Task{
            deadline_at: DateTime.t() | nil,
            error: String.t() | nil,
            file_id: ReqLLM.Video.file_id() | nil,
            model: String.t() | nil,
            provider: atom() | nil,
            provider_meta: map(),
            status: :cancelled | :failed | :queued | :running | :succeeded,
            task_id: String.t(),
            url: String.t() | nil
          }
  end
end
