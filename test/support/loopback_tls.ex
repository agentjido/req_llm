defmodule ReqLLM.Test.LoopbackTLS do
  @moduledoc "Makes a temporary CA and a TLS certificate for a local test server."

  import ExUnit.Callbacks, only: [on_exit: 1]

  def write_cacertfile(cacerts) do
    path =
      Path.join(
        System.tmp_dir!(),
        "req-llm-ca-#{Base.url_encode64(:crypto.strong_rand_bytes(12))}.pem"
      )

    pem_entries = Enum.map(cacerts, &{:Certificate, &1, :not_encrypted})
    File.write!(path, :public_key.pem_encode(pem_entries))
    on_exit(fn -> File.rm(path) end)
    path
  end

  def options(host) do
    chain = %{
      root: [key: {:namedCurve, :secp256r1}, digest: :sha256],
      intermediates: [],
      peer: [
        key: {:namedCurve, :secp256r1},
        digest: :sha256,
        extensions: [{:Extension, {2, 5, 29, 17}, false, [{:dNSName, host}]}]
      ]
    }

    data = :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})
    {Keyword.take(data[:server_config], [:cert, :key]), data[:client_config][:cacerts]}
  end
end
