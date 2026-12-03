defmodule ElixirMake.Downloader.Httpc do
  @moduledoc false

  @behaviour ElixirMake.Downloader

  @pqc_modes [:prefer, :only, :off]
  @pqc_groups [
    :x25519mlkem768,
    :secp256r1mlkem768,
    :secp384r1mlkem1024,
    :mlkem512,
    :mlkem768,
    :mlkem1024
  ]
  @default_pqc_groups [:x25519mlkem768]
  @pqc_only_profile :elixir_make_pqc_only
  @redirect_statuses [301, 302, 303, 307, 308]
  @max_redirects 4

  @impl ElixirMake.Downloader
  def download(url) do
    # TODO: Remove me when we require Elixir v1.15
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)
    {:ok, _} = Application.ensure_all_started(:public_key)

    with {:ok, mode, groups} <- pqc_config(),
         {:ok, pqc_options} <- pqc_ssl_options(mode, groups, tls_capabilities()) do
      profile = httpc_profile(mode)
      set_proxies(profile)

      # https://erlef.github.io/security-wg/secure_coding_and_deployment_hardening/inets
      # TODO: This may no longer be necessary from Erlang/OTP 25.0 or later.
      ssl_options =
        [
          verify: :verify_peer,
          customize_hostname_check: [
            match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
          ]
        ] ++ cacerts_options() ++ pqc_options

      fetch(url, mode, ssl_options, profile)
    end
  end

  @doc false
  def pqc_config do
    with {:ok, mode} <- pqc_mode(),
         {:ok, groups} <- pqc_groups() do
      {:ok, mode, groups}
    end
  end

  defp pqc_mode do
    mode =
      case get_env("ELIXIR_MAKE_PQC") do
        nil -> Application.get_env(:elixir_make, :pqc, :prefer)
        name -> find_by_name(@pqc_modes, name)
      end

    if mode in @pqc_modes do
      {:ok, mode}
    else
      {:error,
       "invalid post-quantum TLS mode #{inspect(mode)}, expected one of: prefer, only, off"}
    end
  end

  defp pqc_groups do
    groups =
      case get_env("ELIXIR_MAKE_PQC_GROUPS") do
        nil ->
          Application.get_env(:elixir_make, :pqc_groups, @default_pqc_groups)

        names ->
          for name <- String.split(names, ","), name = String.trim(name), name != "" do
            find_by_name(@pqc_groups, name)
          end
      end

    if is_list(groups) and groups != [] and Enum.all?(groups, &(&1 in @pqc_groups)) do
      {:ok, Enum.uniq(groups)}
    else
      {:error,
       "invalid post-quantum TLS groups #{inspect(groups)}, expected a non-empty list of: " <>
         Enum.join(@pqc_groups, ", ")}
    end
  end

  defp find_by_name(atoms, name) do
    name = String.downcase(name)
    Enum.find(atoms, name, &(Atom.to_string(&1) == name))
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
  def pqc_ssl_options(:off, _groups, _capabilities), do: {:ok, []}

  def pqc_ssl_options(:prefer, groups, %{available: available, default: default, tls13: tls13?}) do
    case Enum.filter(groups, &(&1 in available)) do
      supported when supported != [] and tls13? ->
        {:ok, [supported_groups: supported ++ (default -- supported)]}

      _ ->
        {:ok, []}
    end
  end

  def pqc_ssl_options(:only, groups, %{available: available}) do
    case Enum.filter(groups, &(&1 in available)) do
      [] ->
        {:error,
         "post-quantum TLS is required (pqc: :only), but this Erlang/OTP supports none of " <>
           "#{inspect(groups)}. It needs Erlang/OTP 28.3+ with crypto linked against " <>
           "OpenSSL 3.5+ (found Erlang/OTP #{System.otp_release()}, #{crypto_library()})"}

      supported ->
        {:ok, [versions: [:"tlsv1.3"], supported_groups: supported]}
    end
  end

  defp crypto_library do
    case :crypto.info_lib() do
      [{_name, _version, description} | _] -> description
      _ -> "unknown crypto library"
    end
  end

  # The default profile may hold keep-alive connections opened with other TLS options
  defp httpc_profile(:only) do
    case :inets.start(:httpc, profile: @pqc_only_profile) do
      {:ok, _pid} -> @pqc_only_profile
      {:error, {:already_started, _pid}} -> @pqc_only_profile
    end
  end

  defp httpc_profile(_mode), do: :default

  defp set_proxies(profile) do
    if proxy = proxy_env(:http) do
      Mix.shell().info("Using HTTP_PROXY: #{proxy}")
      %{host: host, port: port} = URI.parse(proxy)

      :httpc.set_options([{:proxy, {{String.to_charlist(host), port}, []}}], profile)
    end

    if proxy = proxy_env(:https) do
      Mix.shell().info("Using HTTPS_PROXY: #{proxy}")
      %{host: host, port: port} = URI.parse(proxy)
      :httpc.set_options([{:https_proxy, {{String.to_charlist(host), port}, []}}], profile)
    end
  end

  # httpc's autoredirect would follow a redirect to plain http
  defp fetch(url, :only, ssl_options, profile) do
    fetch_https_only(url, [ssl: ssl_options, autoredirect: false], profile, @max_redirects)
  end

  defp fetch(url, _mode, ssl_options, profile) do
    url
    |> request([ssl: ssl_options], profile)
    |> handle_response(url)
  end

  defp fetch_https_only(url, http_options, profile, redirects_left) do
    if URI.parse(url).scheme == "https" do
      response = request(url, http_options, profile)

      case {redirect_location(response), response} do
        {location, _} when is_binary(location) and redirects_left > 0 ->
          url
          |> URI.merge(location)
          |> URI.to_string()
          |> fetch_https_only(http_options, profile, redirects_left - 1)

        {_, {:error, _}} ->
          groups = http_options[:ssl][:supported_groups]

          {:error,
           "couldn't fetch NIF from #{url}: #{inspect(response)}. Post-quantum TLS is " <>
             "required (pqc: :only), the server must support one of #{inspect(groups)}"}

        _ ->
          handle_response(response, url)
      end
    else
      {:error,
       "refusing to fetch NIF from #{url}: post-quantum TLS is required (pqc: :only), " <>
         "so only https URLs are allowed"}
    end
  end

  defp redirect_location({:ok, {{_, status, _}, headers, _body}})
       when status in @redirect_statuses do
    case List.keyfind(headers, ~c"location", 0) do
      {_, location} -> List.to_string(location)
      nil -> nil
    end
  end

  defp redirect_location(_response), do: nil

  defp request(url, http_options, profile) do
    options = [body_format: :binary, max_header_size: 65_536]
    :httpc.request(:get, {String.to_charlist(url), []}, http_options, options, profile)
  end

  defp handle_response({:ok, {{_, 200, _}, _headers, body}}, _url), do: {:ok, body}

  defp handle_response(other, url) do
    {:error, "couldn't fetch NIF from #{url}: #{inspect(other)}"}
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
