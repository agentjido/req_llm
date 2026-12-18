[
  %Plumbline.Standard.Requirement{
    id: "req_llm.routing.I1",
    boundary: "ReqLLM.model/1 and ReqLLM.Router.Request.new/2",
    must:
      "Keep inline model identity and restrict router input to context and application routing data.",
    cases: %{
      "inline" => "Unlisted model maps preserve the provider, canonical ID and wire ID.",
      "isolation" => "Routing keeps the caller's map and excludes request credentials.",
      "invalid" => "Reject a routing context that is not a map."
    }
  },
  %Plumbline.Standard.Requirement{
    id: "req_llm.stream.I1",
    boundary: "ReqLLM.StreamChunk and ReqLLM.Provider.ChunkAccumulator",
    must: "Assemble tool calls by index without exposing partial arguments as a valid response.",
    cases: %{
      "interleaved" =>
        "Preserve two independent tool calls at every byte split, including inside UTF-8.",
      "opening_fragment" =>
        "Keep the opening argument fragment and later metadata on their original call.",
      "mixed_output" =>
        "Keep provider-executed calls separate from application calls and retain only final content.",
      "non_object" => "Flag non-object JSON without invalidating an adjacent call.",
      "truncated" => "Flag missing or incomplete tool arguments on the affected call only."
    }
  }
]
