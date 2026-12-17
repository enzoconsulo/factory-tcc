defmodule Factory.Index.CodeMapSourcesTest do
  @moduledoc """
  Locks the map of a project that is not Elixir (FAB-303.3): one line per top-level symbol of
  JS/TS, Python, Go and Rust files, the same budget and priorities as the module map, and
  relative imports raising the files a focus file cites.
  """

  use ExUnit.Case, async: true

  alias Factory.Index.CodeMap
  alias Factory.Index.CodeMap.Sources

  @fixtures Path.expand("../../support/fixtures/code_map", __DIR__)

  setup do
    root = Path.join(System.tmp_dir!(), "code-map-src-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root}
  end

  defp write(root, relative, content) do
    path = Path.join(root, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp map(root, opts \\ []) do
    [root: root] |> CodeMap.extract() |> CodeMap.render(Keyword.put_new(opts, :root, root))
  end

  # The symbol lines of `file`'s block, in order.
  defp block(map, file) do
    case String.split(map, "\n### `#{file}`\n\n", parts: 2) do
      [_, rest] ->
        rest
        |> String.split("\n", trim: true)
        |> Enum.take_while(&String.starts_with?(&1, "- "))

      _ ->
        nil
    end
  end

  defp position(map, text) do
    case :binary.match(map, text) do
      {at, _} -> at
      :nomatch -> flunk("#{inspect(text)} is not in the map")
    end
  end

  describe "one line per top-level symbol, in source order (test 1)" do
    @expected %{
      "sample.ts" => [
        ~s|- `export function formatPrice(cents: number, currency = "BRL"): string` — Formats a price in cents as a currency string.|,
        "- `export const MAX_ITEMS = 50` — The largest cart the shop accepts.",
        "- `export interface CartLine`",
        "- `export type Money`",
        "- `export const add = (a: number, b: number): number` — Adds two amounts.",
        "- `export class Cart`",
        "- `export { internal }`",
        "- `export default Cart`"
      ],
      "sample.tsx" => [
        "- `export function CartPage({ lines }: { lines: string[] })` (component) — The cart page, with its totals.",
        "- `export const Badge = ({ count }: { count: number })` (component)",
        ~s|- `export const pageTitle = "Cart"`|,
        "- `export const Button = React.forwardRef<HTMLButtonElement, Props>(…)` (component) — A button that forwards its ref."
      ],
      "sample.js" => [
        "- `GET /products` — Lists the products.",
        "- `POST /cart/:id`",
        "- `export async function start(port)` — Starts the server on `port`.",
        "- `module.exports = { app, router }`"
      ],
      "sample.py" => [
        "- `def round_half_up(value: float) -> int` — Rounds half up, the way the shop's receipts do.",
        "- `def total(lines: list[int], discount: float = 0.0) -> float` — Sums the lines and applies the discount.",
        "- `class Cart(object)` — A shopping cart.",
        "- `class Line`"
      ],
      "sample.go" => [
        "- `type Price int64` — Price is an amount in cents.",
        "- `func Total(prices []Price) Price` — Total sums the prices.",
        "- `func (c *Cart) Add(p Price) error`"
      ],
      "sample.rs" => [
        "- `pub struct Price(i64)` — An amount in cents.",
        "- `pub enum Currency`",
        "- `pub fn total<'a>(prices: &'a [Price]) -> Price` — Sums the prices.",
        "- `pub trait Priced`"
      ]
    }

    for {fixture, lines} <- @expected do
      @fixture fixture
      @lines lines
      test "#{fixture}", %{root: root} do
        write(root, "src/#{@fixture}", File.read!(Path.join(@fixtures, @fixture)))

        assert block(map(root), "src/#{@fixture}") == @lines
      end
    end

    test "the purpose is cut at 100 characters" do
      long = String.duplicate("word ", 40)
      [symbol] = Sources.symbols("a.ts", "// #{long}\nexport const x = 1;\n")

      assert String.length(symbol.purpose) == 100
    end
  end

  describe "determinism (test 2)" do
    defp ordered_tree(root) do
      write(
        root,
        "src/z/last.ts",
        ~s(import { first } from "../a/first";\nexport const last = first;\n)
      )

      write(root, "src/a/first.ts", "// The first.\nexport const first = 1;\n")

      for n <- 1..40 do
        pad = String.pad_leading("#{n}", 2, "0")

        write(
          root,
          "src/m/fill-#{pad}.ts",
          "// Filler #{pad}.\nexport function fill#{pad}(a, b) {}\n"
        )
      end
    end

    test "two generations of the same tree give the same bytes, budgeted or not", %{root: root} do
      ordered_tree(root)
      full = map(root)
      opts = [budget: byte_size(full) - 500, focus: ["src/z/last.ts"]]
      budgeted = map(root, opts)

      assert map(root) == full
      assert map(root, opts) == budgeted
      assert byte_size(budgeted) <= byte_size(full) - 500
      assert budgeted =~ "[symbols of "

      # Kept in PATH order, not in priority order: the focus (z) is first by priority and last here.
      assert position(budgeted, "- `src/a/first.ts`") < position(budgeted, "- `src/m/fill-01.ts`")

      assert position(budgeted, "### `src/a/first.ts`") <
               position(budgeted, "### `src/m/fill-01.ts`")

      assert position(budgeted, "### `src/m/fill-01.ts`") <
               position(budgeted, "### `src/z/last.ts`")
    end
  end

  describe "budget (test 3)" do
    test "a large tree fits in 24 000 bytes and keeps every symbol of the task's areas", %{
      root: root
    } do
      for d <- 1..20 do
        dir = Path.join(root, "pkg/d#{d}")
        File.mkdir_p!(dir)

        for n <- 1..20 do
          File.write!(
            Path.join(dir, "file-#{n}.ts"),
            Enum.map_join(
              1..3,
              "",
              &"// Does thing #{&1} of file #{n}.\nexport function thing#{&1}(a, b) {}\n"
            )
          )
        end
      end

      area =
        Enum.map_join(
          1..5,
          "",
          &"// Route handler #{&1}.\nexport async function handler#{&1}(req, res) {}\n"
        )

      write(root, "src/routes/users.ts", area)

      assert byte_size(map(root)) > 24_000

      budgeted = map(root, budget: 24_000, focus: ["src/routes/users.ts"])

      assert byte_size(budgeted) <= 24_000
      assert budgeted =~ "more files"

      assert block(budgeted, "src/routes/users.ts") ==
               Enum.map(
                 1..5,
                 &"- `export async function handler#{&1}(req, res)` — Route handler #{&1}."
               )
    end
  end

  describe "cited by the focus (test 4)" do
    @exports Enum.map_join(1..6, "", &"// Helper #{&1}.\nexport function helper#{&1}(value) {}\n")

    test "the file a focus file imports outranks an uncited one", %{root: root} do
      write(
        root,
        "src/pages/Cart.tsx",
        ~s|import { helper1 } from "../lib/price";\nexport function Cart() {}\n|
      )

      write(root, "src/lib/price.ts", @exports)

      for n <- 1..30, do: write(root, "src/a/f#{String.pad_leading("#{n}", 2, "0")}.ts", @exports)

      full = map(root)
      lines = full |> block("src/a/f01.ts") |> Enum.map_join("", &(&1 <> "\n"))
      size = byte_size("\n### `src/a/f01.ts`\n\n" <> lines)
      # Room for the focus, the cited file and about one and a half uncited blocks.
      budget = byte_size(full) - 28 * size - div(size, 2) + 120

      budgeted = map(root, budget: budget, focus: ["src/pages/Cart.tsx"])

      assert block(budgeted, "src/pages/Cart.tsx") != nil
      assert block(budgeted, "src/lib/price.ts") != nil, "the imported file was cut"
      assert block(budgeted, "src/a/f02.ts") == nil
    end

    test "relative imports resolve to project files in JS/TS and Python", %{root: root} do
      write(root, "src/main.ts", """
      import { a } from "./a.js";
      import b from '../lib/b';
      export * from "./c";
      const d = require("./d");
      import "./styles.css";
      import React from "react";
      """)

      write(
        root,
        "pkg/app.py",
        "from .pricing import total\nfrom . import cart, util as u\nimport os\n"
      )

      files =
        ~w(src/a.ts lib/b.tsx src/c/index.ts src/d.js src/styles.css pkg/pricing.py pkg/cart/__init__.py pkg/util.py)

      assert Sources.cited(root, ["src/main.ts"], files) ==
               ~w(src/a.ts lib/b.tsx src/c/index.ts src/d.js src/styles.css)

      assert Sources.cited(root, ["pkg/app.py"], files) ==
               ~w(pkg/pricing.py pkg/cart/__init__.py pkg/util.py)
    end
  end

  describe "what stays out (test 5)" do
    test "node_modules, builds, locks, minified, d.ts out; a file above 200 KB only in the tree",
         %{root: root} do
      export = "export function f() {}\n"
      write(root, "src/app.ts", export)
      write(root, "node_modules/lib/index.js", export)
      write(root, "dist/app.js", export)
      write(root, ".next/server.js", export)
      write(root, "coverage/x.js", export)
      write(root, "py/__pycache__/x.py", "def f():\n    pass\n")
      write(root, "package-lock.json", "{}")
      write(root, "yarn.lock", "")
      write(root, "src/vendor.min.js", export)
      write(root, "src/types.d.ts", "export type T = string;\n")
      write(root, "src/big.js", export <> String.duplicate("// filler\n", 21_000))

      map = map(root)

      assert block(map, "src/app.ts") == ["- `export function f()`"]
      assert map =~ "- `src/big.js`\n"
      assert block(map, "src/big.js") == nil

      for out <-
            ~w(node_modules dist/ .next coverage __pycache__ package-lock yarn.lock vendor.min types.d.ts) do
        refute map =~ out, "#{out} is in the map"
      end
    end
  end

  describe "import aliases declared in tsconfig or jsconfig (FAB-303.4)" do
    @page ~s|import { helper1 } from "@/lib/price";\nexport default function Page() {}\n|

    @tsconfig """
    {
      // Next's default alias.
      "compilerOptions": {
        "strict": true, /* a block comment */
        "paths": {
          "@/*": ["./src/*"],
        },
      },
    }
    """

    # The focus page, the file it cites, and 30 uncited files of the same size.
    defp shop(root, page) do
      write(root, "src/app/page.tsx", page)
      write(root, "src/lib/price.ts", @exports)
      for n <- 1..30, do: write(root, "src/a/f#{String.pad_leading("#{n}", 2, "0")}.ts", @exports)
    end

    # Room for the focus, the cited file and about one and a half uncited blocks.
    defp tight(root) do
      full = map(root)
      lines = full |> block("src/a/f01.ts") |> Enum.map_join("", &(&1 <> "\n"))
      size = byte_size("\n### `src/a/f01.ts`\n\n" <> lines)

      map(root,
        budget: byte_size(full) - 28 * size - div(size, 2) + 120,
        focus: ["src/app/page.tsx"]
      )
    end

    test "a `paths` alias raises the file it names over an uncited one (test 1)", %{root: root} do
      write(root, "tsconfig.json", @tsconfig)
      shop(root, @page)

      files = ~w(src/app/page.tsx src/lib/price.ts src/a/f01.ts)
      assert Sources.cited(root, ["src/app/page.tsx"], files) == ["src/lib/price.ts"]

      budgeted = tight(root)
      assert block(budgeted, "src/app/page.tsx") != nil
      assert block(budgeted, "src/lib/price.ts") != nil, "the aliased file was cut"
      assert block(budgeted, "src/a/f02.ts") == nil
    end

    test "`baseUrl` without `paths` resolves a non-relative import (test 2)", %{root: root} do
      write(root, "tsconfig.json", ~s|{"compilerOptions": {"baseUrl": "src"}}|)

      write(
        root,
        "src/app/page.tsx",
        ~s|import { a } from "lib/price";\nimport React from "react";\n|
      )

      files = ~w(src/app/page.tsx src/lib/price.ts)
      assert Sources.cited(root, ["src/app/page.tsx"], files) == ["src/lib/price.ts"]
    end

    test "an exact pattern, a list of targets, the config order and baseUrl under paths",
         %{root: root} do
      write(root, "tsconfig.json", ~s|{"compilerOptions": {"strict": true}}|)

      write(root, "tsconfig.app.json", """
      {"compilerOptions": {"baseUrl": "./web", "paths": {
        "@lib": ["./src/lib/index.ts"],
        "~/*": ["./missing/*", "./src/*"]
      }}}
      """)

      write(root, "jsconfig.json", ~s|{"compilerOptions": {"paths": {"@/*": ["./src/*"]}}}|)

      write(root, "web/main.ts", """
      import { x } from "@lib";
      import { y } from "~/util";
      import { z } from "@/lib/price";
      """)

      files =
        ~w(web/main.ts web/src/lib/index.ts web/src/util/index.tsx web/missing/other.ts src/lib/price.ts)

      # tsconfig.json has no `paths`: tsconfig.app.json wins and jsconfig.json is not read.
      assert Sources.cited(root, ["web/main.ts"], files) ==
               ~w(web/src/lib/index.ts web/src/util/index.tsx)
    end

    test "with no config file the alias resolves to nothing and the map is unchanged (test 3)",
         %{root: root} do
      shop(root, @page)
      aliased = tight(root)

      assert Sources.cited(root, ["src/app/page.tsx"], ~w(src/app/page.tsx src/lib/price.ts)) ==
               []

      assert block(aliased, "src/lib/price.ts") == nil

      # The same tree with no import at all: the bytes are the same.
      write(root, "src/app/page.tsx", "export default function Page() {}\n")
      assert tight(root) == aliased
    end

    test "an illegible or odd config gives no alias and no error (test 4)", %{root: root} do
      write(root, "src/app/page.tsx", @page)
      files = ~w(src/app/page.tsx src/lib/price.ts)

      for broken <- [
            ~s|{"compilerOptions": {"paths": {"@/*": ["./src/*"]|,
            "[1, 2]",
            ~s|{"compilerOptions": {"paths": ["./src/*"], "baseUrl": 3}}|,
            ~s|{"compilerOptions": {"paths": {"@/*": "./src/*"}}}|,
            <<0xFF, 0xFE, 0x00>>
          ] do
        write(root, "tsconfig.json", broken)
        assert Sources.cited(root, ["src/app/page.tsx"], files) == [], inspect(broken)
      end
    end
  end

  describe "an Elixir project does not change (test 6)" do
    test "JS files next to Elixir modules get no symbol section", %{root: root} do
      write(root, "lib/a.ex", "defmodule A do\n  @moduledoc \"A.\"\n  def f, do: 1\nend\n")
      write(root, "assets/js/app.js", "export function boot() {}\n")

      modules = CodeMap.extract(root: root)

      assert CodeMap.render(modules, root: root) == CodeMap.render(modules)
      refute CodeMap.render(modules, root: root) =~ "## Symbols"
    end
  end
end
