defmodule ReqLLM.Providers.OpenAI.ResponsesAPI.ItemTypes do
  @moduledoc """
  Responses API output item types and assistant phases shared by request encoding,
  response decoding and stream decoding.

  The modules that use these values read them at compile time, so this module
  depends on no other module.
  """

  @tool_call_atom_keys %{
    "web_search_call" => :web_search_call,
    "web_search_preview_call" => :web_search_preview_call,
    "file_search_call" => :file_search_call,
    "mcp_call" => :mcp_call,
    "x_search_call" => :x_search_call
  }
  @assistant_phases ["commentary", "final_answer"]
  @tool_search_item_types ["tool_search_call", "tool_search_output"]
  @timing_item_types ~w(reasoning_deadline current_time_reminder clock_call clock_call_output)
  @full_replay_item_types ["compaction" | @timing_item_types]
  @replayed_item_types @full_replay_item_types ++ @tool_search_item_types

  @doc "Hosted tool call item types and the atom used for each in tool usage counts."
  @spec tool_call_atom_keys() :: %{String.t() => atom()}
  def tool_call_atom_keys, do: @tool_call_atom_keys

  @doc "Phases an assistant message item can carry."
  @spec assistant_phases() :: [String.t()]
  def assistant_phases, do: @assistant_phases

  @doc "Tool search item types, replayed in place on later requests."
  @spec tool_search_item_types() :: [String.t()]
  def tool_search_item_types, do: @tool_search_item_types

  @doc "Item types that carry reasoning deadlines and clock readings."
  @spec timing_item_types() :: [String.t()]
  def timing_item_types, do: @timing_item_types

  @doc "Item types that require the whole output to be replayed: compaction and timing items."
  @spec full_replay_item_types() :: [String.t()]
  def full_replay_item_types, do: @full_replay_item_types

  @doc "Every item type that is replayed verbatim on later requests."
  @spec replayed_item_types() :: [String.t()]
  def replayed_item_types, do: @replayed_item_types
end
