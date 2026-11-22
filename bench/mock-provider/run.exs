# Standalone mock LLM provider for the AI proxy load scenarios (01 §11.3, 04 §19). Never part of the Ket release.
#   elixir bench/mock-provider/run.exs [--port 19400] [--ip 0.0.0.0] [--acceptors 100]
# Point a provider's base_url at it (`http://<host>:19400/v1` for openai/openrouter, `http://<host>:19400` for
# anthropic/google); knobs are in lib/ket_mock_provider.ex.
Mix.install([{:bandit, "1.15.0"}])
Code.require_file("lib/ket_mock_provider.ex", __DIR__)

{opts, _, _} = OptionParser.parse(System.argv(), strict: [port: :integer, ip: :string, acceptors: :integer])
port = Keyword.get(opts, :port, 19_400)
{:ok, ip} = :inet.parse_address(String.to_charlist(Keyword.get(opts, :ip, "0.0.0.0")))
{:ok, _} = KetMock.Provider.start_link(port: port, ip: ip, acceptors: Keyword.get(opts, :acceptors, 100))
IO.puts("mock provider on #{:inet.ntoa(ip)}:#{port}")
Process.sleep(:infinity)
