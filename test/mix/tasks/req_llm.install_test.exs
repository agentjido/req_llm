defmodule Mix.Tasks.ReqLlm.InstallTest do
  use ExUnit.Case, async: true
  import Igniter.Test

  test "installer posts correct notice" do
    test_project()
    |> Igniter.compose_task("req_llm.install", [])
    |> assert_has_notice("""
    ReqLLM installed successfully !

    Next Steps:
      1. Check out the Quickstart guide: 
        https://hexdocs.pm/req_llm/getting-started.html

      2. Explore demo usage:
        https://github.com/agentjido/req_llm/tree/main/examples
    """)
  end

  test "the task documentation shows the install command" do
    docs = Mix.Tasks.ReqLlm.Install.Docs.long_doc()

    assert String.starts_with?(docs, Mix.Tasks.ReqLlm.Install.Docs.short_doc())
    assert docs =~ "```sh\nmix req_llm.install\n```"
  end
end
