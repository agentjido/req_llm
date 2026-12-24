defmodule Plumbline.Api.CompactionTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Compaction do
    @function compact_context!: 2
    @function compact_context: 2
    @spec compact_context!(
            ReqLLM.model_input(),
            ReqLLM.Context.t() | ReqLLM.Message.t() | String.t() | [term()] | nil,
            keyword()
          ) :: ReqLLM.Response.t() | no_return()
    @spec compact_context(
            ReqLLM.model_input(),
            ReqLLM.Context.t() | ReqLLM.Message.t() | String.t() | [term()] | nil,
            keyword()
          ) :: {:error, term()} | {:ok, ReqLLM.Response.t()}
    @spec compacted_message(ReqLLM.Message.t()) :: ReqLLM.Message.t()
    @spec compaction_message?(ReqLLM.Message.t()) :: boolean()
    @spec compaction_part?(ReqLLM.Message.ContentPart.t()) :: boolean()
    @spec schema() :: NimbleOptions.t()
    @spec trim(ReqLLM.Context.t()) :: ReqLLM.Context.t()
  end
end
