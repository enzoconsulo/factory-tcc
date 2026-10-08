defmodule Factory.SecurityTest do
  @moduledoc """
  One test per pattern, then refusal instead of warning, and the versioned exemption list
  with its reason.
  """

  use ExUnit.Case, async: true

  alias Factory.Security

  describe "each secret pattern is detected" do
    test "Anthropic key (sk-ant-)" do
      findings =
        Security.scan_text(
          "lib/x.ex",
          "key = \"sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789\""
        )

      assert [%{pattern: :anthropic_key}] = findings
    end

    test "OpenAI key (sk-...) without matching the Anthropic one" do
      findings =
        Security.scan_text("lib/x.ex", "key = \"sk-abcdefghijklmnopqrstuvwxyz012345\"")

      assert [%{pattern: :openai_key}] = findings
    end

    test "cloud token — AWS (AKIA...)" do
      findings =
        Security.scan_text(
          "terraform/main.tf",
          "aws_access_key_id = \"AKIAABCDEFGHIJKLMNOP\""
        )

      assert [%{pattern: :aws_key}] = findings
    end

    test "cloud token — Google (AIza...)" do
      findings =
        Security.scan_text(
          "config/dev.exs",
          "google_api_key: \"AIzaSyAbcdefghijklmnopqrstuvwxyz0123456\""
        )

      assert [%{pattern: :google_key}] = findings
    end

    test "cloud token — GitHub (ghp_...)" do
      findings =
        Security.scan_text(
          ".github/workflows/ci.yml",
          "GITHUB_TOKEN: ghp_abcdefghijklmnopqrstuvwxyz0123456789"
        )

      assert [%{pattern: :github_token}] = findings
    end

    test "private key (-----BEGIN ... PRIVATE KEY-----)" do
      content = """
      -----BEGIN RSA PRIVATE KEY-----
      MIIEowIBAAKCAQEAxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
      -----END RSA PRIVATE KEY-----
      """

      findings = Security.scan_text("keys/server.pem", content)

      assert [%{pattern: :private_key}] = findings
    end

    test "connection string with a password" do
      findings =
        Security.scan_text(
          "config/runtime.exs",
          "url: \"postgres://factory:secret_password@db.example.com:5432/factory\""
        )

      assert [%{pattern: :connection_string_password}] = findings
    end

    test "committed .env" do
      findings = Security.scan_text(".env", "SECRET_KEY_BASE=anything")

      assert [%{pattern: :committed_env}] = findings
    end

    test ".env.example is NOT a committed .env — it is the template, with no real secret" do
      assert Security.scan_text(".env.example", "SECRET_KEY_BASE=change-me") == []
    end

    test "text without any pattern yields no finding" do
      assert Security.scan_text("lib/normal.ex", "defmodule X do\n  def y, do: 1\nend\n") ==
               []
    end
  end

  describe "a secret REFUSES publication, it does not just warn" do
    test "scan/1 returns {:refused, findings} with a secret, and :ok without" do
      clean = [{"lib/x.ex", "def y, do: 1"}]

      with_secret = [
        {"config/runtime.exs", "key = \"sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789\""}
      ]

      assert Security.scan(clean) == :ok
      assert {:refused, [%{pattern: :anthropic_key}]} = Security.scan(with_secret)
    end

    test "the return value FORCES the caller to handle the case" do
      # :ok and {:refused, _} are the only two shapes; there is no "warned" state.
      result = Security.scan([{".env", "X=1"}])

      assert match?({:refused, _}, result)
    end

    test "several files, several findings, one per secret" do
      files = [
        {"a.ex", "sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789"},
        {"b.ex", "AKIAABCDEFGHIJKLMNOP"},
        {"c.ex", "nothing here"}
      ]

      assert {:refused, findings} = Security.scan(files)
      assert length(findings) == 2
      assert Enum.map(findings, & &1.pattern) |> Enum.sort() == [:anthropic_key, :aws_key]
    end
  end

  describe "a false positive is bypassed by a versioned exemption list, with the reason" do
    test "a finding listed in allowed/0 does not cause a refusal" do
      [allowed | _] = Security.allowed()

      # The exemption itself must carry the reason.
      assert is_binary(allowed.reason)
      assert String.trim(allowed.reason) != ""

      assert Security.scan([{allowed.file, allowed.excerpt}]) == :ok
    end

    test "the exemption is SPECIFIC (file + pattern + excerpt), it does not disable the pattern" do
      [allowed | _] = Security.allowed()

      # The same pattern in another file is still refused.
      other_file = "other/#{Path.basename(allowed.file)}"

      assert {:refused, [%{pattern: pattern}]} =
               Security.scan([{other_file, allowed.excerpt}])

      assert pattern == allowed.pattern
    end
  end
end
