defmodule Plumbline.Api.ToolResultTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.ToolResult do
    @spec explicit_content?(ReqLLM.Message.t() | map()) :: boolean()
    @spec metadata_key() :: atom()
    @spec output_from_message(ReqLLM.Message.t() | map()) :: nil | term()
    @spec put_message_metadata(map(), t()) :: map()
    @spec put_output_metadata(map(), nil | term()) :: map()
    @spec schema() :: Zoi.schema()
    @struct content: :optional, metadata: :optional, output: :optional
    @type t() :: %ReqLLM.ToolResult{content: [any()] | nil, metadata: map(), output: any() | nil}
  end
end
