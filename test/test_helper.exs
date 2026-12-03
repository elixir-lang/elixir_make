# Mix prunes the code paths of applications elixir_make does not depend on
if function_exported?(Mix, :ensure_application!, 1) do
  Mix.ensure_application!(:inets)
  Mix.ensure_application!(:ssl)
end

{:ok, _} = Application.ensure_all_started(:ssl)

# Tests tagged :pqc need Erlang/OTP 28.3+ with crypto linked against OpenSSL 3.5+
ExUnit.start(exclude: if(:x25519mlkem768 in :ssl.groups(), do: [], else: [:pqc]))
