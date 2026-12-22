defmodule ReqLLM.DebugTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import ReqLLM.Debug, only: [dbug: 1, dbug: 2]

  alias ReqLLM.Debug
  alias ReqLLM.TestSupport.ApplicationConfig

  setup do
    ReqLLM.Test.Env.isolate!(["REQ_LLM_DEBUG"])
    ApplicationConfig.put_env(debug: nil)
    Logger.put_process_level(self(), :debug)
    on_exit(fn -> Logger.delete_process_level(self()) end)
    :ok
  end

  describe "enabled?/0" do
    test "reads truthy REQ_LLM_DEBUG values when the application config is unset" do
      for value <- ["1", "true", "yes", "on"] do
        System.put_env("REQ_LLM_DEBUG", value)
        assert Debug.enabled?()
      end

      for value <- ["0", "false", "TRUE", ""] do
        System.put_env("REQ_LLM_DEBUG", value)
        refute Debug.enabled?()
      end

      System.delete_env("REQ_LLM_DEBUG")
      refute Debug.enabled?()
    end

    test "prefers the application config over the environment" do
      System.put_env("REQ_LLM_DEBUG", "1")
      ApplicationConfig.put_env(debug: false)
      refute Debug.enabled?()

      System.delete_env("REQ_LLM_DEBUG")
      ApplicationConfig.put_env(debug: true)
      assert Debug.enabled?()
    end
  end

  describe "log/2, info/2 and dbug/2" do
    test "emit messages at their level with ReqLLM metadata when enabled" do
      ApplicationConfig.put_env(debug: true)

      log =
        capture_log([level: :debug, metadata: [:req_llm, :component]], fn ->
          assert :ok = Debug.log("debug message", component: :fixtures)
          assert :ok = Debug.info(fn -> "info message" end)
          dbug("macro message", component: :stream_server)
        end)

      assert log =~ ~r/\[debug\].*debug message/
      assert log =~ ~r/\[info\].*info message/
      assert log =~ ~r/\[debug\].*macro message/
      assert log =~ "component=fixtures"
      assert log =~ "req_llm=true"
    end

    test "do not log or evaluate lazy messages when disabled" do
      ApplicationConfig.put_env(debug: false)
      test_pid = self()

      log =
        capture_log([level: :debug], fn ->
          assert :ok =
                   Debug.log(fn ->
                     send(test_pid, :evaluated)
                     "hidden"
                   end)

          assert :ok = Debug.info("hidden info")
          dbug("hidden macro")
        end)

      refute log =~ "hidden"
      refute_received :evaluated
    end
  end
end
