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

  setup_all do
    # Mix prunes the code paths of applications elixir_make does not depend on
    if function_exported?(Mix, :ensure_application!, 1) do
      apply(Mix, :ensure_application!, [:ssl])
    end

    {:ok, _} = Application.ensure_all_started(:ssl)
    :ok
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
end
