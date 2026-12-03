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

    test "follows what the ssl application of this Erlang/OTP supports" do
      capabilities = Httpc.tls_capabilities()
      assert :x25519 in capabilities.available

      assert {:ok, options} = Httpc.pqc_ssl_options(:prefer, [:x25519mlkem768], capabilities)

      if :x25519mlkem768 in capabilities.available do
        assert [:x25519mlkem768 | _] = options[:supported_groups]
      else
        assert options == []
      end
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
        assert message =~ "Erlang/OTP 28.3+ with crypto linked against OpenSSL 3.5+"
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

  describe "download/1 with ELIXIR_MAKE_PQC=only" do
    test "refuses plain http" do
      System.put_env("ELIXIR_MAKE_PQC", "only")

      assert {:error, message} = Httpc.download("http://localhost:1/my_app-nif.tar.gz")
      assert message =~ "post-quantum TLS is required (pqc: :only)"
    end
  end

  describe "TLS handshakes" do
    @describetag :pqc

    setup do
      conf = [key: {:namedCurve, :secp256r1}, digest: :sha256]

      %{server_config: server_config} =
        :public_key.pkix_test_data(%{
          server_chain: %{root: conf, intermediates: [], peer: conf},
          client_chain: %{root: conf, intermediates: [], peer: conf}
        })

      %{cert: Keyword.take(server_config, [:cert, :key])}
    end

    test "only never falls back to classical key exchange or TLS 1.2", %{cert: cert} do
      {:ok, only} = Httpc.pqc_ssl_options(:only, [:x25519mlkem768], Httpc.tls_capabilities())

      for server <- [
            [versions: [:"tlsv1.3"], supported_groups: [:x25519, :secp256r1]],
            [versions: [:"tlsv1.3", :"tlsv1.2"], supported_groups: [:x25519]],
            [versions: [:"tlsv1.2"]],
            [versions: [:"tlsv1.3"], supported_groups: [:secp384r1mlkem1024]]
          ] do
        assert {:error, {:tls_alert, _}} = handshake(only, server ++ cert)
      end

      server = [
        versions: [:"tlsv1.3", :"tlsv1.2"],
        supported_groups: [:x25519, :x25519mlkem768]
      ]

      assert handshake(only, server ++ cert) == {:ok, :"tlsv1.3"}
    end

    # Each server accepts one group, so a successful handshake used that group
    test "prefer reaches post-quantum and classical servers", %{cert: cert} do
      {:ok, prefer} =
        Httpc.pqc_ssl_options(:prefer, [:x25519mlkem768], Httpc.tls_capabilities())

      server = [versions: [:"tlsv1.3"], supported_groups: [:x25519mlkem768]]
      assert handshake(prefer, server ++ cert) == {:ok, :"tlsv1.3"}

      server = [versions: [:"tlsv1.3"], supported_groups: [:x25519]]
      assert handshake(prefer, server ++ cert) == {:ok, :"tlsv1.3"}

      assert handshake(prefer, [versions: [:"tlsv1.2"]] ++ cert) == {:ok, :"tlsv1.2"}
    end
  end

  defp handshake(client_options, server_options) do
    {:ok, listen} = :ssl.listen(0, [active: false, log_level: :none] ++ server_options)
    {:ok, {_, port}} = :ssl.sockname(listen)

    server =
      Task.async(fn ->
        {:ok, socket} = :ssl.transport_accept(listen, 5000)
        :ssl.handshake(socket, 5000)
      end)

    client_options = [active: false, verify: :verify_none, log_level: :none] ++ client_options

    result =
      case :ssl.connect(~c"localhost", port, client_options, 5000) do
        {:ok, socket} ->
          {:ok, [protocol: protocol]} = :ssl.connection_information(socket, [:protocol])
          :ssl.close(socket)
          {:ok, protocol}

        error ->
          error
      end

    Task.await(server)
    :ssl.close(listen)
    result
  end
end
