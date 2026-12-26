defmodule ReqLLM.ApplicationTest do
  use ExUnit.Case, async: false

  @dotenv_key "REQ_LLM_ISSUE_527_DOTENV_KEY"

  setup do
    original_req_llm_load_dotenv = Application.get_env(:req_llm, :load_dotenv)
    original_llm_db_load_dotenv = Application.get_env(:llm_db, :load_dotenv)
    original_finch = Application.get_env(:req_llm, :finch)
    original_stream_pool_protocols = Application.get_env(:req_llm, :stream_pool_protocols)
    original_stream_pool_size = Application.get_env(:req_llm, :stream_pool_size)
    original_stream_pool_count = Application.get_env(:req_llm, :stream_pool_count)
    original_dotenv_value = System.get_env(@dotenv_key)
    original_supervisor = Process.whereis(ReqLLM.Supervisor)
    original_catalog_epoch = LLMDB.epoch()

    on_exit(fn ->
      restart? =
        Process.whereis(ReqLLM.Supervisor) != original_supervisor or
          not started?(:req_llm) or not started?(:llm_db)

      if restart? do
        stop_app(:req_llm)
        stop_app(:llm_db)
      end

      restore_app_env(:req_llm, :load_dotenv, original_req_llm_load_dotenv)
      restore_app_env(:llm_db, :load_dotenv, original_llm_db_load_dotenv)
      restore_app_env(:req_llm, :finch, original_finch)
      restore_app_env(:req_llm, :stream_pool_protocols, original_stream_pool_protocols)
      restore_app_env(:req_llm, :stream_pool_size, original_stream_pool_size)
      restore_app_env(:req_llm, :stream_pool_count, original_stream_pool_count)

      if original_dotenv_value do
        System.put_env(@dotenv_key, original_dotenv_value)
      else
        System.delete_env(@dotenv_key)
      end

      if restart? do
        Application.ensure_all_started(:req_llm)
      end

      if LLMDB.epoch() != original_catalog_epoch do
        LLMDB.load(custom: Application.get_env(:llm_db, :custom, %{}))
      end
    end)

    :ok
  end

  describe "load_dotenv configuration" do
    test "get_finch_config/0 returns default configuration" do
      for key <- [:finch, :stream_pool_protocols, :stream_pool_size, :stream_pool_count] do
        Application.delete_env(:req_llm, key)
      end

      config = ReqLLM.Application.get_finch_config()

      assert Keyword.get(config, :name) == ReqLLM.Finch
      assert config[:pools][:default] == [protocols: [:http1], size: 8, count: 1]
    end

    test "get_finch_config/0 uses stream pool sizing configuration" do
      Application.delete_env(:req_llm, :finch)
      Application.put_env(:req_llm, :stream_pool_protocols, [:http2])
      Application.put_env(:req_llm, :stream_pool_size, 2)
      Application.put_env(:req_llm, :stream_pool_count, 16)

      pool_config =
        ReqLLM.Application.get_finch_config()
        |> Keyword.fetch!(:pools)
        |> Map.fetch!(:default)

      assert pool_config[:protocols] == [:http2]
      assert pool_config[:size] == 2
      assert pool_config[:count] == 16
    end

    test "get_finch_config/0 lets explicit Finch pools override stream pool sizing" do
      pools = %{:default => [protocols: [:http1], size: 4, count: 6]}

      Application.put_env(:req_llm, :stream_pool_size, 0)
      Application.put_env(:req_llm, :stream_pool_count, "many")
      Application.put_env(:req_llm, :stream_pool_protocols, [:bad])
      Application.put_env(:req_llm, :finch, name: ReqLLM.Finch, pools: pools)

      config = ReqLLM.Application.get_finch_config()

      assert Keyword.fetch!(config, :pools) == pools
    end

    test "get_finch_config/0 rejects invalid stream pool sizing" do
      Application.delete_env(:req_llm, :finch)
      Application.put_env(:req_llm, :stream_pool_size, 0)

      assert_raise ReqLLM.Error.Invalid.Parameter, ~r/stream_pool_size/, fn ->
        ReqLLM.Application.get_finch_config()
      end

      Application.put_env(:req_llm, :stream_pool_size, 1)
      Application.put_env(:req_llm, :stream_pool_count, "many")

      assert_raise ReqLLM.Error.Invalid.Parameter, ~r/stream_pool_count/, fn ->
        ReqLLM.Application.get_finch_config()
      end

      Application.put_env(:req_llm, :stream_pool_count, 8)
      Application.put_env(:req_llm, :stream_pool_protocols, [:http3])

      assert_raise ReqLLM.Error.Invalid.Parameter, ~r/stream_pool_protocols/, fn ->
        ReqLLM.Application.get_finch_config()
      end
    end

    test "finch_name/0 returns default name" do
      assert ReqLLM.Application.finch_name() == ReqLLM.Finch
    end

    test "load_dotenv defaults to loading .env during startup under Mix" do
      assert Code.ensure_loaded?(Mix)

      with_apps_stopped(fn ->
        with_temp_dir(fn ->
          File.write!(".env", "#{@dotenv_key}=from_file\n")
          System.delete_env(@dotenv_key)
          Application.delete_env(:req_llm, :load_dotenv)
          Application.delete_env(:llm_db, :load_dotenv)

          assert {:ok, _} = Application.ensure_all_started(:req_llm)
          assert System.get_env(@dotenv_key) == "from_file"
        end)
      end)
    end

    test "load_dotenv true loads .env during startup" do
      with_apps_stopped(fn ->
        with_temp_dir(fn ->
          File.write!(".env", "#{@dotenv_key}=from_file\n")
          System.delete_env(@dotenv_key)
          Application.put_env(:req_llm, :load_dotenv, true)
          Application.delete_env(:llm_db, :load_dotenv)

          assert {:ok, _} = Application.ensure_all_started(:req_llm)
          assert System.get_env(@dotenv_key) == "from_file"
        end)
      end)
    end

    test "load_dotenv false prevents ReqLLM from loading .env during startup" do
      with_apps_stopped(fn ->
        with_temp_dir(fn ->
          File.write!(".env", "#{@dotenv_key}=from_file\n")
          System.delete_env(@dotenv_key)
          Application.put_env(:req_llm, :load_dotenv, false)
          Application.delete_env(:llm_db, :load_dotenv)

          assert {:ok, _} = Application.ensure_all_started(:req_llm)
          assert System.get_env(@dotenv_key) == nil
        end)
      end)
    end

    test "startup does not overwrite existing env vars from .env files" do
      with_apps_stopped(fn ->
        with_temp_dir(fn ->
          File.write!(".env", "#{@dotenv_key}=from_file\n")
          System.put_env(@dotenv_key, "from_env")
          Application.delete_env(:req_llm, :load_dotenv)
          Application.delete_env(:llm_db, :load_dotenv)

          assert {:ok, _} = Application.ensure_all_started(:req_llm)
          assert System.get_env(@dotenv_key) == "from_env"
        end)
      end)
    end

    test "llm_db load_dotenv configuration does not control ReqLLM startup" do
      with_apps_stopped(fn ->
        with_temp_dir(fn ->
          File.write!(".env", "#{@dotenv_key}=from_file\n")
          System.delete_env(@dotenv_key)
          Application.put_env(:req_llm, :load_dotenv, false)
          Application.put_env(:llm_db, :load_dotenv, true)

          assert {:ok, _} = Application.ensure_all_started(:req_llm)
          assert System.get_env(@dotenv_key) == nil
        end)
      end)
    end
  end

  describe "OTP dependencies" do
    test "declares llm_db as a regular application dependency" do
      applications = Application.spec(:req_llm, :applications)
      included_applications = Application.spec(:req_llm, :included_applications) || []

      assert :llm_db in applications
      refute :llm_db in included_applications
    end

    test "starts llm_db before req_llm" do
      with_apps_stopped(fn ->
        assert {:ok, started_applications} = Application.ensure_all_started(:req_llm)
        assert :llm_db in started_applications
        assert started?(:llm_db)
      end)
    end
  end

  defp with_apps_stopped(fun) do
    stop_app(:req_llm)
    stop_app(:llm_db)
    fun.()
  end

  defp with_temp_dir(fun) do
    path = Path.join(System.tmp_dir!(), "req-llm-issue-527-#{System.unique_integer([:positive])}")
    File.mkdir_p!(path)

    try do
      File.cd!(path, fun)
    after
      File.rm_rf!(path)
    end
  end

  defp stop_app(app) do
    if started?(app) do
      Application.stop(app)
    end
  end

  defp started?(app) do
    Keyword.has_key?(Application.started_applications(), app)
  end

  defp restore_app_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_app_env(app, key, value), do: Application.put_env(app, key, value)
end
