defmodule Collector.KeysTest do
  use ExUnit.Case, async: true

  alias Collector.Keys

  defp hex(string), do: Base.decode16!(string, case: :lower)

  describe "hkdf/4 against RFC 5869" do
    test "test case 1" do
      okm =
        Keys.hkdf(
          hex("0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b"),
          hex("f0f1f2f3f4f5f6f7f8f9"),
          42,
          hex("000102030405060708090a0b0c")
        )

      assert okm ==
               hex(
                 "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"
               )
    end

    test "test case 2, longer inputs and output" do
      ikm = for byte <- 0x00..0x4F, into: <<>>, do: <<byte>>
      salt = for byte <- 0x60..0xAF, into: <<>>, do: <<byte>>
      info = for byte <- 0xB0..0xFF, into: <<>>, do: <<byte>>

      assert Keys.hkdf(ikm, info, 82, salt) ==
               hex(
                 "b11e398dc80327a1c8e7f78c596a49344f012eda2d4efad8a050cc4c19afa97c" <>
                   "59045a99cac7827271cb41c65e590e09da3275600c2f09b8367793a9aca3db71" <>
                   "cc30c58179ec3e87c14c01d5c1f3434f1d87"
               )
    end

    test "test case 3, no salt and no info" do
      assert Keys.hkdf(hex("0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b"), <<>>, 42) ==
               hex(
                 "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8"
               )
    end
  end

  describe "derived keys" do
    setup do
      %{
        keys:
          Keys.new(
            %{"k1" => :crypto.strong_rand_bytes(32), "k2" => :crypto.strong_rand_bytes(32)},
            "k2"
          )
      }
    end

    test "are 32 bytes and stable", %{keys: keys} do
      {:ok, key} = Keys.db_key(keys, "k1", "shop", ~D[2026-12-10])
      {:ok, again} = Keys.db_key(keys, "k1", "shop", ~D[2026-12-10])

      assert byte_size(key.()) == 32
      assert key.() == again.()
    end

    test "differ by purpose, app, date and master key", %{keys: keys} do
      derived =
        for {fun, kid, app, date} <- [
              {&Keys.db_key/4, "k1", "shop", ~D[2026-12-10]},
              {&Keys.journal_key/4, "k1", "shop", ~D[2026-12-10]},
              {&Keys.db_key/4, "k2", "shop", ~D[2026-12-10]},
              {&Keys.db_key/4, "k1", "backoffice", ~D[2026-12-10]},
              {&Keys.db_key/4, "k1", "shop", ~D[2026-12-11]}
            ] do
          {:ok, key} = fun.(keys, kid, app, date)
          key.()
        end

      assert derived == Enum.uniq(derived)
    end

    test "an unknown key id is an error", %{keys: keys} do
      assert Keys.db_key(keys, "k9", "shop", ~D[2026-12-10]) == {:error, :unknown_kid}
      assert Keys.journal_key(keys, "k9", "shop", ~D[2026-12-10]) == {:error, :unknown_kid}
    end

    test "the keyring lists its key ids and nothing else", %{keys: keys} do
      assert keys.active_kid == "k2"
      assert keys.kids == ["k1", "k2"]
    end
  end
end
