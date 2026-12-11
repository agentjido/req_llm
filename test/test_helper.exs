# Ensure ReqLLM and its regular OTP dependencies are started
Application.ensure_all_started(:req_llm)

# Load the configured test models for the published LLMDB version.
if function_exported?(LLMDB, :load, 1) do
  Function.capture(LLMDB, :load, 1).([])
end

# Install fake API keys for tests when not in LIVE mode
ReqLLM.TestSupport.FakeKeys.install!()

# Start the async-safe HTTP test stubbing harness
{:ok, _} = ReqLLM.HTTP.Test.start_link()

# Logger level is configured via config/config.exs based on REQ_LLM_DEBUG

# Run all offline tests by default. Integration tests require live services.
ExUnit.start(capture_log: true, exclude: [:integration])
