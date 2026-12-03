defmodule ElixirMake.Downloader.Httpc do
  @moduledoc false

  @behaviour ElixirMake.Downloader

  @default_pqc_groups [:x25519mlkem768]

  @impl ElixirMake.Downloader
  def download(url) do
    url_charlist = String.to_charlist(url)

    # TODO: Remove me when we require Elixir v1.15
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)
    {:ok, _} = Application.ensure_all_started(:public_key)

    if proxy = proxy_env(:http) do
      Mix.shell().info("Using HTTP_PROXY: #{proxy}")
      %{host: host, port: port} = URI.parse(proxy)

      :httpc.set_options([{:proxy, {{String.to_charlist(host), port}, []}}])
    end

    if proxy = proxy_env(:https) do
      Mix.shell().info("Using HTTPS_PROXY: #{proxy}")
      %{host: host, port: port} = URI.parse(proxy)
      :httpc.set_options([{:https_proxy, {{String.to_charlist(host), port}, []}}])
    end

    {:ok, pqc_options} = pqc_ssl_options(:prefer, @default_pqc_groups, tls_capabilities())

    # https://erlef.github.io/security-wg/secure_coding_and_deployment_hardening/inets
    # TODO: This may no longer be necessary from Erlang/OTP 25.0 or later.
    https_options = [
      ssl:
        [
          verify: :verify_peer,
          customize_hostname_check: [
            match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
          ]
        ] ++ cacerts_options() ++ pqc_options
    ]

    options = [body_format: :binary, max_header_size: 65_536]

    case :httpc.request(:get, {url_charlist, []}, https_options, options) do
      {:ok, {{_, 200, _}, _headers, body}} ->
        {:ok, body}

      other ->
        {:error, "couldn't fetch NIF from #{url}: #{inspect(other)}"}
    end
  end

  @doc false
  def tls_capabilities do
    # Mix may prune :ssl from the code path, plain http downloads still work then
    if Code.ensure_loaded?(:ssl) do
      %{
        available: :ssl.groups(),
        default: :ssl.groups(:default),
        tls13: :"tlsv1.3" in Keyword.get(:ssl.versions(), :supported, [])
      }
    else
      %{available: [], default: [], tls13: false}
    end
  end

  @doc false
  def pqc_ssl_options(:prefer, groups, %{available: available, default: default, tls13: tls13?}) do
    case Enum.filter(groups, &(&1 in available)) do
      supported when supported != [] and tls13? ->
        {:ok, [supported_groups: supported ++ (default -- supported)]}

      _ ->
        {:ok, []}
    end
  end

  defp cacerts_options do
    cond do
      path = System.get_env("HEX_CACERTS_PATH") ->
        [cacertfile: path]

      path = System.get_env("ELIXIR_MAKE_CACERT") ->
        IO.warn("Setting ELIXIR_MAKE_CACERT is deprecated, please set HEX_CACERTS_PATH instead")
        [cacertfile: path]

      certs = otp_cacerts() ->
        [cacerts: certs]

      true ->
        warn_no_cacerts()
        []
    end
  end

  defp otp_cacerts do
    # cacerts_get/0 raises if no certs found
    try do
      :public_key.cacerts_get()
    rescue
      _ -> nil
    end
  end

  defp proxy_env(:http), do: get_env("HTTP_PROXY") || get_env("http_proxy")
  defp proxy_env(:https), do: get_env("HTTPS_PROXY") || get_env("https_proxy")

  defp get_env(var) do
    case System.get_env(var) do
      "" -> nil
      value -> value
    end
  end

  defp warn_no_cacerts do
    Mix.shell().error("""
    No certificate trust store was found.

    A certificate trust store is required in
    order to download locales for your configuration.
    Since elixir_make could not detect a system
    installed certificate trust store one of the
    following actions may be taken:

    1. Specify the location of a certificate trust store
       by configuring it in environment variable:

         export HEX_CACERTS_PATH="/path/to/cacerts.pem"

    2. Use OTP 25+ on an OS that has built-in certificate
       trust store.
    """)
  end
end
