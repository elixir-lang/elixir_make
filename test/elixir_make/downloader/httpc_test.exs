defmodule ElixirMake.Downloader.HttpcTest do
  use ExUnit.Case

  alias ElixirMake.Downloader.Httpc

  @classic [
    :x25519,
    :x448,
    :secp521r1,
    :secp384r1,
    :secp256r1,
    :brainpoolP512r1tls13,
    :brainpoolP384r1tls13,
    :brainpoolP256r1tls13
  ]
  @plain_mlkem [:mlkem512, :mlkem768, :mlkem1024]
  @hybrid_mlkem [:x25519mlkem768, :secp384r1mlkem1024, :secp256r1mlkem768]

  # Erlang/OTP before 28.1, or crypto linked against OpenSSL before 3.5
  @no_mlkem %{available: @classic, default: @classic, tls13: true}

  # Erlang/OTP 28.1 and 28.2
  @plain_mlkem_only %{
    available: @classic ++ @plain_mlkem,
    default: @classic ++ @plain_mlkem,
    tls13: true
  }

  # Erlang/OTP 28.3 to 28.5
  @hybrid_last %{
    available: @classic ++ @plain_mlkem ++ @hybrid_mlkem,
    default: @classic ++ @plain_mlkem ++ @hybrid_mlkem,
    tls13: true
  }

  # Erlang/OTP 29 and later
  @hybrid_first %{
    available: @hybrid_mlkem ++ @classic ++ @plain_mlkem,
    default: [:x25519mlkem768 | @classic],
    tls13: true
  }

  @pqc_server [versions: [:"tlsv1.3"], supported_groups: [:x25519mlkem768]]

  setup do
    on_exit(&clear_pqc_config/0)
    clear_pqc_config()
  end

  defp clear_pqc_config do
    System.delete_env("ELIXIR_MAKE_PQC")
    System.delete_env("ELIXIR_MAKE_PQC_GROUPS")
    Application.delete_env(:elixir_make, :pqc)
  end

  describe "pqc_config/0" do
    test "prefers x25519mlkem768 by default" do
      assert Httpc.pqc_config() == {:prefer, [:x25519mlkem768]}
    end

    test "reads config :elixir_make, :pqc" do
      Application.put_env(:elixir_make, :pqc,
        mode: :only,
        groups: [:secp384r1mlkem1024, :x25519mlkem768]
      )

      assert Httpc.pqc_config() == {:only, [:secp384r1mlkem1024, :x25519mlkem768]}

      Application.put_env(:elixir_make, :pqc, mode: :off)
      assert Httpc.pqc_config() == {:off, [:x25519mlkem768]}
    end

    test "gives the environment variables precedence" do
      Application.put_env(:elixir_make, :pqc, mode: :only, groups: [:mlkem1024])
      System.put_env("ELIXIR_MAKE_PQC", "off")
      System.put_env("ELIXIR_MAKE_PQC_GROUPS", "secp384r1mlkem1024, x25519mlkem768")

      assert Httpc.pqc_config() == {:off, [:secp384r1mlkem1024, :x25519mlkem768]}
    end

    test "treats empty environment variables as unset" do
      System.put_env("ELIXIR_MAKE_PQC", "")
      System.put_env("ELIXIR_MAKE_PQC_GROUPS", "")

      assert Httpc.pqc_config() == {:prefer, [:x25519mlkem768]}
    end

    test "raises on a config that is not a keyword list with :mode and :groups" do
      for config <- [:only, [mode: :only, group: [:mlkem1024]]] do
        Application.put_env(:elixir_make, :pqc, config)

        assert_raise Mix.Error,
                     ~r/^Expected config :elixir_make, :pqc to be a keyword list/,
                     fn ->
                       Httpc.pqc_config()
                     end
      end
    end

    test "raises on unknown modes" do
      Application.put_env(:elixir_make, :pqc, mode: true)
      assert_raise Mix.Error, ~r/to be :prefer, :only or :off, got: true$/, &Httpc.pqc_config/0

      System.put_env("ELIXIR_MAKE_PQC", "onyl")
      assert_raise Mix.Error, ~r/to be :prefer, :only or :off, got: :onyl$/, &Httpc.pqc_config/0
    end

    test "raises on groups that are not post-quantum" do
      System.put_env("ELIXIR_MAKE_PQC_GROUPS", "x25519mlkem768,x25519")
      assert_raise Mix.Error, ~r/got: \[:x25519mlkem768, :x25519\]$/, &Httpc.pqc_config/0

      System.delete_env("ELIXIR_MAKE_PQC_GROUPS")

      for groups <- [[], :x25519mlkem768] do
        Application.put_env(:elixir_make, :pqc, groups: groups)
        assert_raise Mix.Error, ~r/got: #{Regex.escape(inspect(groups))}$/, &Httpc.pqc_config/0
      end
    end
  end

  describe "pqc_ssl_options/3 with :prefer" do
    test "moves x25519mlkem768 to the front when it is supported but not preferred" do
      assert {:ok, [supported_groups: [:x25519mlkem768 | rest]]} =
               Httpc.pqc_ssl_options(:prefer, [:x25519mlkem768], @hybrid_last)

      assert rest == @hybrid_last.default -- [:x25519mlkem768]
    end

    test "keeps the default order when x25519mlkem768 is already preferred" do
      assert Httpc.pqc_ssl_options(:prefer, [:x25519mlkem768], @hybrid_first) ==
               {:ok, [supported_groups: @hybrid_first.default]}
    end

    test "leaves the TLS options untouched when x25519mlkem768 is not supported" do
      assert Httpc.pqc_ssl_options(:prefer, [:x25519mlkem768], @no_mlkem) == {:ok, []}
      assert Httpc.pqc_ssl_options(:prefer, [:x25519mlkem768], @plain_mlkem_only) == {:ok, []}
    end

    test "leaves the TLS options untouched when TLS 1.3 is disabled" do
      capabilities = %{@hybrid_last | tls13: false}
      assert Httpc.pqc_ssl_options(:prefer, [:x25519mlkem768], capabilities) == {:ok, []}
    end
  end

  describe "pqc_ssl_options/3 with :only" do
    test "allows only TLS 1.3 with the supported post-quantum groups" do
      for capabilities <- [@hybrid_last, @hybrid_first, %{@hybrid_last | tls13: false}] do
        assert Httpc.pqc_ssl_options(:only, [:x25519mlkem768], capabilities) ==
                 {:ok, [versions: [:"tlsv1.3"], supported_groups: [:x25519mlkem768]]}
      end
    end

    test "keeps the configured order and drops unsupported groups" do
      groups = [:secp384r1mlkem1024, :x25519mlkem768]

      assert Httpc.pqc_ssl_options(:only, groups, @hybrid_last) ==
               {:ok, [versions: [:"tlsv1.3"], supported_groups: groups]}

      assert Httpc.pqc_ssl_options(:only, [:mlkem1024 | groups], @plain_mlkem_only) ==
               {:ok, [versions: [:"tlsv1.3"], supported_groups: [:mlkem1024]]}
    end

    test "fails when none of the groups is supported" do
      for capabilities <- [@no_mlkem, @plain_mlkem_only] do
        assert {:error, message} = Httpc.pqc_ssl_options(:only, [:x25519mlkem768], capabilities)
        assert message =~ "supports none of [:x25519mlkem768]"
        assert message =~ "(Erlang/OTP 28.3+ with OpenSSL 3.5+ is required)"
      end
    end
  end

  describe "pqc_ssl_options/3 with :off" do
    test "never changes the TLS options" do
      for capabilities <- [@no_mlkem, @plain_mlkem_only, @hybrid_last, @hybrid_first] do
        assert Httpc.pqc_ssl_options(:off, [:x25519mlkem768], capabilities) == {:ok, []}
      end
    end
  end

  describe "download/1" do
    @describetag :capture_log

    setup do
      conf = [key: {:namedCurve, :secp256r1}, digest: :sha256]
      localhost = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}

      %{server_config: server_config, client_config: client_config} =
        :public_key.pkix_test_data(%{
          server_chain: %{root: conf, intermediates: [], peer: [extensions: [localhost]] ++ conf},
          client_chain: %{root: conf, intermediates: [], peer: conf}
        })

      cacerts =
        Path.join(System.tmp_dir!(), "elixir_make_#{System.unique_integer([:positive])}.pem")

      pem = for der <- client_config[:cacerts], do: {:Certificate, der, :not_encrypted}
      File.write!(cacerts, :public_key.pem_encode(pem))
      System.put_env("HEX_CACERTS_PATH", cacerts)

      on_exit(fn ->
        System.delete_env("HEX_CACERTS_PATH")
        File.rm!(cacerts)
      end)

      %{cert: Keyword.take(server_config, [:cert, :key])}
    end

    test "prefer and off download from classical and TLS 1.2 servers", context do
      for mode <- ["prefer", "off"],
          tls_options <- [[supported_groups: [:x25519]], [versions: [:"tlsv1.2"]]] do
        System.put_env("ELIXIR_MAKE_PQC", mode)
        url = https_server(context, tls_options, %{"/nif" => ok("nif")})
        assert Httpc.download(url <> "/nif") == {:ok, "nif"}
      end
    end

    @tag :pqc
    test "prefer downloads from post-quantum servers", context do
      url = https_server(context, @pqc_server, %{"/nif" => ok("nif")})
      assert Httpc.download(url <> "/nif") == {:ok, "nif"}
    end

    @tag :pqc
    test "only downloads with post-quantum key exchange", context do
      System.put_env("ELIXIR_MAKE_PQC", "only")
      tls_options = [supported_groups: [:x25519, :x25519mlkem768]]
      url = https_server(context, tls_options, %{"/nif" => ok("nif")})

      assert Httpc.download(url <> "/nif") == {:ok, "nif"}
    end

    @tag :pqc
    test "only never falls back to classical key exchange or TLS 1.2", context do
      System.put_env("ELIXIR_MAKE_PQC", "only")

      for tls_options <- [
            [supported_groups: [:x25519, :secp256r1]],
            [versions: [:"tlsv1.2"]],
            [versions: [:"tlsv1.3"], supported_groups: [:secp384r1mlkem1024]]
          ] do
        url = https_server(context, tls_options, %{"/nif" => ok("nif")})

        assert {:error, message} = Httpc.download(url <> "/nif")
        assert message =~ "the server must support one of [:x25519mlkem768]"
      end
    end

    @tag :pqc
    test "only follows redirects to https URLs only", context do
      System.put_env("ELIXIR_MAKE_PQC", "only")
      classical = https_server(context, [supported_groups: [:x25519]], %{"/nif" => ok("nif")})

      url =
        https_server(context, @pqc_server, %{
          "/nif" => ok("nif"),
          "/relative" => redirect("/nif"),
          "/loop" => redirect("/loop"),
          "/http" => redirect("http://localhost/nif"),
          "/classical" => redirect(classical <> "/nif")
        })

      assert Httpc.download(url <> "/relative") == {:ok, "nif"}

      assert {:error, message} = Httpc.download(url <> "/loop")
      assert message =~ "couldn't fetch NIF from #{url}/loop: {:ok, {{"
      assert message =~ ", 302, "

      for http_url <- ["http://localhost/nif", url <> "/http"] do
        assert {:error, "refusing to fetch NIF from http://localhost/nif: " <> _} =
                 Httpc.download(http_url)
      end

      assert {:error, message} = Httpc.download(url <> "/classical")
      assert message =~ "couldn't fetch NIF from #{classical}/nif"
    end

    @tag :pqc
    test "only never reuses a connection opened with other TLS options", context do
      url = https_server(context, [supported_groups: [:x25519]], %{"/nif" => ok("nif")})
      assert Httpc.download(url <> "/nif") == {:ok, "nif"}

      System.put_env("ELIXIR_MAKE_PQC", "only")
      assert {:error, "couldn't fetch NIF from " <> _} = Httpc.download(url <> "/nif")
    end
  end

  defp https_server(%{cert: cert}, tls_options, routes) do
    options = [:binary, packet: :line, active: false, log_level: :none] ++ cert ++ tls_options
    {:ok, listen} = :ssl.listen(0, options)
    {:ok, {_address, port}} = :ssl.sockname(listen)
    spawn_link(fn -> accept(listen, routes) end)
    "https://localhost:#{port}"
  end

  defp accept(listen, routes) do
    with {:ok, socket} <- :ssl.transport_accept(listen) do
      spawn_link(fn ->
        with {:ok, socket} <- :ssl.handshake(socket, 5000), do: serve(socket, routes)
      end)

      accept(listen, routes)
    end
  end

  # Keeps the connection alive, like most servers do
  defp serve(socket, routes) do
    with {:ok, "GET " <> request} <- :ssl.recv(socket, 0) do
      [path | _] = String.split(request, " ")
      skip_headers(socket)
      :ssl.send(socket, Map.fetch!(routes, path))
      serve(socket, routes)
    end
  end

  defp skip_headers(socket) do
    with {:ok, line} when line != "\r\n" <- :ssl.recv(socket, 0), do: skip_headers(socket)
  end

  defp ok(body), do: "HTTP/1.1 200 OK\r\ncontent-length: #{byte_size(body)}\r\n\r\n" <> body

  defp redirect(location) do
    "HTTP/1.1 302 Found\r\nlocation: #{location}\r\ncontent-length: 0\r\n\r\n"
  end
end
