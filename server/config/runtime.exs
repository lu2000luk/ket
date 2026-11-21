import Config

case Ket.Config.from_env(System.get_env(), prod?: config_env() == :prod) do
  {:ok, boot} ->
    config :ket, :boot, boot

  {:error, message} ->
    IO.puts(:stderr, "ket: invalid configuration: " <> message)
    System.halt(1)
end
