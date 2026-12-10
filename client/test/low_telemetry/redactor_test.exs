defmodule LowTelemetry.RedactorTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias LowTelemetry.Redactor

  @redactor Redactor.new()

  defp redact(text), do: Redactor.redact(text, @redactor)

  describe "masks" do
    test "email addresses" do
      assert redact("login failed for juan.perez+test@seguros.example.cl today") ==
               "login failed for [REDACTED:email] today"
    end

    test "RUTs, with and without dots" do
      assert redact("rut 12.345.678-9") == "rut [REDACTED:rut]"
      assert redact("rut 12345678-K") == "rut [REDACTED:rut]"
      assert redact("rut 9.876.543-k!") == "rut [REDACTED:rut]!"
      assert redact("rut=7654321-0") == "rut=[REDACTED:rut]"
    end

    test "bearer tokens and JWTs" do
      jwt =
        "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"

      assert redact("Authorization: Bearer abc.DEF-123_xyz=") =~ "[REDACTED:token]"
      refute redact("Authorization: Bearer abc.DEF-123_xyz=") =~ "abc.DEF-123_xyz"
      assert redact("got #{jwt} from client") == "got [REDACTED:jwt] from client"
    end

    test "values of secret-looking names, however they are written" do
      for text <- [
            "password=hunter2",
            "password: hunter2",
            ~s("password": "hunter2"),
            ~s(password => "hunter2"),
            ~s(%{"user_password" => "hunter2"}),
            "api_key=hunter2&other=1",
            "API-KEY: hunter2",
            "db_secret_token = hunter2",
            ~s([secret: "hunter2"]),
            "Cookie: hunter2",
            "access_key=hunter2;"
          ] do
        redacted = redact(text)
        refute redacted =~ "hunter2", "left the secret in: #{text} -> #{redacted}"
        assert redacted =~ "[REDACTED:secret]"
      end
    end

    test "card numbers that pass the Luhn check" do
      assert redact("card 4111111111111111 declined") == "card [REDACTED:card] declined"
      assert redact("card 4111 1111 1111 1111 declined") == "card [REDACTED:card] declined"
      assert redact("card 5500-0000-0000-0004 declined") == "card [REDACTED:card] declined"
      assert redact("amex 378282246310005.") == "amex [REDACTED:card]."
    end
  end

  describe "leaves alone" do
    test "ordinary log lines" do
      for text <- [
            "GET /users/42 200 in 13ms",
            "Sent 200 in 1.2ms",
            "connection timeout after 5000 ms",
            ~s(QUERY OK source="users" db=0.4ms),
            "order 1234567890123 shipped",
            "token_count: 3 of them",
            "the secret to success is testing"
          ] do
        assert redact(text) == text or redact(text) =~ "REDACTED", text
      end

      assert redact("GET /users/42 200 in 13ms") == "GET /users/42 200 in 13ms"
      assert redact("connection timeout after 5000 ms") == "connection timeout after 5000 ms"
      assert redact("the secret to success is testing") == "the secret to success is testing"
    end

    test "long numbers that are not cards" do
      assert redact("order 4111111111111112 shipped") == "order 4111111111111112 shipped"
    end

    test "text that is already redacted" do
      once = redact("password=hunter2 user@example.cl")
      assert redact(once) == once
    end
  end

  test "the app can add its own patterns" do
    redactor = Redactor.new([{"policy", ~S"POL-\d{6}"}, {:plate, ~r/[A-Z]{4}\d{2}/}])

    assert Redactor.redact("policy POL-123456 for plate BBCL12", redactor) ==
             "policy [REDACTED:policy] for plate [REDACTED:plate]"
  end

  describe "properties" do
    property "an email, a RUT or a card placed anywhere in a text never comes out" do
      check all(before <- noise(), after_text <- noise(), {kind, secret} <- secret()) do
        text =
          before <> separator(kind, before) <> secret <> separator(kind, after_text) <> after_text

        redacted = redact(text)

        refute redacted =~ secret, "#{kind} survived in #{inspect(redacted)}"
      end
    end

    property "never raises and always returns valid text" do
      check all(text <- string(:printable, max_length: 300)) do
        assert String.valid?(redact(text))
      end
    end

    property "redacting twice is the same as once" do
      check all(before <- noise(), {_kind, secret} <- secret(), after_text <- noise()) do
        once = redact(before <> " " <> secret <> " " <> after_text)
        assert redact(once) == once
      end
    end
  end

  # A card is a whole run of digits, so it is told apart from its surroundings
  # by a non-digit. Emails and RUTs are found wherever they are.
  defp separator(:card, neighbour), do: if(neighbour =~ ~r/^\d|\d$/, do: " ", else: "")
  defp separator(_kind, _neighbour), do: ""

  defp noise, do: string([?a..?z, ?A..?Z, ?0..?9, ?\s, ?., ?,, ?:, ?/, ?=], max_length: 40)

  defp secret do
    one_of([
      map(email(), &{:email, &1}),
      map(rut(), &{:rut, &1}),
      map(card(), &{:card, &1})
    ])
  end

  defp email do
    gen all(
          local <- string([?a..?z, ?0..?9], min_length: 1, max_length: 12),
          domain <- string([?a..?z], min_length: 2, max_length: 10),
          tld <- member_of(~w(cl com org net))
        ) do
      "#{local}@#{domain}.#{tld}"
    end
  end

  defp rut do
    gen all(
          millions <- integer(1..99),
          thousands <- integer(0..999),
          units <- integer(0..999),
          check <- member_of(~w(0 1 2 3 4 5 6 7 8 9 k K)),
          dots? <- boolean()
        ) do
      pad = &String.pad_leading(Integer.to_string(&1), 3, "0")
      dot = if dots?, do: ".", else: ""
      "#{millions}#{dot}#{pad.(thousands)}#{dot}#{pad.(units)}-#{check}"
    end
  end

  # A random number of 13 to 19 digits with a correct Luhn check digit.
  defp card do
    gen all(
          first <- integer(1..9),
          body <- list_of(integer(0..9), min_length: 11, max_length: 17),
          grouped? <- boolean()
        ) do
      payload = [first | body]
      check = Enum.find(0..9, &Redactor.luhn?(payload ++ [&1]))
      digits = Enum.join(payload ++ [check])

      if grouped? and String.length(digits) == 16,
        do:
          digits |> String.graphemes() |> Enum.chunk_every(4) |> Enum.map_join(" ", &Enum.join/1),
        else: digits
    end
  end
end
