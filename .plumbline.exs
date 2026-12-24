Code.require_file("checks/provider_replay.exs", __DIR__)

[
  {:jido, coverage: 91},
  ReqLLM.Checks.ProviderReplay,
  {:behavior, requirements: ["req_llm.routing.I1", "req_llm.stream.I1"]},
  {:test_suite,
   routing_cases: [
     file: "test/plumbline/behavior/routing_test.exs",
     scenarios: %{"inline" => 1, "isolation" => 1, "invalid" => 1}
   ],
   stream_cases: [
     file: "test/plumbline/behavior/stream_test.exs",
     scenarios: %{
       "interleaved" => 1,
       "opening_fragment" => 1,
       "mixed_output" => 1,
       "non_object" => 1,
       "truncated" => 1
     }
   ]}
]
