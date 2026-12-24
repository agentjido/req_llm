defmodule Plumbline.Api.ModelHelpersTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.ModelHelpers do
    @spec adaptive_thinking_required?(term()) :: boolean()
    @spec anthropic_thinking_off?(term()) :: boolean()
    @spec anthropic_thinking_off_type(LLMDB.Model.t() | term()) :: String.t() | nil
    @spec anthropic_thinking_types(LLMDB.Model.t() | term()) :: [String.t()]
    @spec chat?(term()) :: boolean()
    @spec json_native?(term()) :: boolean()
    @spec json_schema?(term()) :: boolean()
    @spec json_strict?(term()) :: boolean()
    @spec list_helpers() :: [atom()]
    @spec reasoning_enabled?(term()) :: boolean()
    @spec streaming_text?(term()) :: boolean()
    @spec streaming_tool_calls?(term()) :: boolean()
    @spec tools_enabled?(term()) :: boolean()
    @spec tools_parallel?(term()) :: boolean()
    @spec tools_streaming?(term()) :: boolean()
    @spec tools_strict?(term()) :: boolean()
    @spec with_anthropic_effort_metadata(LLMDB.Model.t()) :: LLMDB.Model.t()
  end
end
