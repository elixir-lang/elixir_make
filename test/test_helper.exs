# Mix prunes the code paths of applications elixir_make does not depend on
if function_exported?(Mix, :ensure_application!, 1) do
  Enum.each([:inets, :ssl], &apply(Mix, :ensure_application!, [&1]))
end

{:ok, _} = Application.ensure_all_started(:ssl)

# Tests tagged :pqc need Erlang/OTP 28.3+ with crypto linked against OpenSSL 3.5+
ExUnit.start(exclude: if(:x25519mlkem768 in :ssl.groups(), do: [], else: [:pqc]))
