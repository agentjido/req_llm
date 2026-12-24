defmodule Plumbline.Api.ContextTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Context do
    @function assistant: 0
    @function assistant: 1
    @function assistant_tool_call: 2
    @function assistant_tool_calls: 1
    @function assistant_with_tools: 1
    @function build: 2
    @function merge_response: 2
    @function new: 0
    @function normalize!: 1
    @function normalize: 1
    @function system: 1
    @function text: 2
    @function tool_result_message: 3
    @function user: 1
    @function with_image: 3
    @spec append(t(), ReqLLM.Message.t() | [ReqLLM.Message.t()]) :: t()
    @spec append_tool_exchange(t(), ReqLLM.Message.t() | ReqLLM.Response.t(), [ReqLLM.Message.t()]) ::
            {:error, ReqLLM.Error.Validation.Error.t()} | {:ok, t()}
    @spec assistant(String.t() | [ReqLLM.Message.ContentPart.t()], keyword() | map()) ::
            ReqLLM.Message.t()
    @spec assistant_tool_call(String.t(), term(), keyword()) :: ReqLLM.Message.t()
    @spec assistant_tool_calls([%{id: String.t(), name: String.t(), input: term()}], map()) ::
            ReqLLM.Message.t()
    @spec assistant_with_tools([ReqLLM.ToolCall.t()], String.t() | nil) :: ReqLLM.Message.t()
    @spec build(atom(), [ReqLLM.Message.ContentPart.t()], map()) :: ReqLLM.Message.t()
    @spec concat(t(), t()) :: t()
    @spec execute_and_append_tools(t(), [map()], [ReqLLM.Tool.t()]) :: t()
    @spec merge_response(t(), ReqLLM.Response.t(), keyword()) :: ReqLLM.Response.t()
    @spec new([ReqLLM.Message.t()]) :: t()
    @spec normalize!(
            ReqLLM.Message.t()
            | String.t()
            | [ReqLLM.Message.t() | String.t() | map() | t()]
            | map()
            | t(),
            keyword()
          ) :: t()
    @spec normalize(
            ReqLLM.Message.t()
            | String.t()
            | [ReqLLM.Message.t() | String.t() | map() | t()]
            | map()
            | t(),
            keyword()
          ) :: {:error, term()} | {:ok, t()}
    @spec prepend(t(), ReqLLM.Message.t()) :: t()
    @spec schema() :: Zoi.schema()
    @spec system(String.t() | [ReqLLM.Message.ContentPart.t()], keyword() | map()) ::
            ReqLLM.Message.t()
    @spec text(atom(), String.t(), map()) :: ReqLLM.Message.t()
    @spec to_list(t()) :: [ReqLLM.Message.t()]
    @spec tool_result(
            String.t(),
            ReqLLM.ToolResult.t() | String.t() | [ReqLLM.Message.ContentPart.t()] | term()
          ) :: ReqLLM.Message.t()
    @spec tool_result(
            String.t(),
            String.t(),
            ReqLLM.ToolResult.t() | String.t() | [ReqLLM.Message.ContentPart.t()] | term()
          ) :: ReqLLM.Message.t()
    @spec tool_result_message(String.t() | nil, String.t(), term(), map()) :: ReqLLM.Message.t()
    @spec user(String.t() | [ReqLLM.Message.ContentPart.t()], keyword() | map()) ::
            ReqLLM.Message.t()
    @spec validate!(t()) :: t()
    @spec validate(t()) :: {:error, String.t()} | {:ok, t()}
    @spec with_image(atom(), String.t(), String.t(), map()) :: ReqLLM.Message.t()
    @spec wrap(t(), LLMDB.Model.t()) :: term()
    @struct messages: :optional, tools: :optional
    @type prompt() ::
            ReqLLM.Message.t()
            | String.t()
            | [ReqLLM.Message.t() | String.t() | map() | t()]
            | map()
            | t()
    @type t() :: %ReqLLM.Context{messages: [any()], tools: [any()]}
  end
end
