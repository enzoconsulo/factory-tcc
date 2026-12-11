Step D - CRITIC. Below is the concept and roadmap produced by step C. Your job is to try to
bring them down: attack the scope (what is too big or missing), the premises (what is assumed
and may be false) and the schedule (phases that cannot be proven or are out of order). Then
fix what you found: ONE round, no further debate.

Answer in this order and nothing else:

## Critique
A short list of the weaknesses found, most serious first.

## Revised conception
The full corrected concept, in the same sections as step C. Remove from it any look the request
did not ask for (colours, typeface, visual metaphor, theme, form of chart): the visual directions
come later, and the client picks.

Then ONE final ```json block with the full corrected roadmap, in the same format as step C.
The code that reads it REFUSES the whole conception on any of these, so check each one:

- every phase has a milestone `command` that is a single command: ONE program from the
  allowlist (mix, elixir, npm, pnpm, yarn, node, python, pytest, uv run, cargo, go, dotnet,
  tsc, eslint, vitest, jest, git read-only...) with its arguments;
- no chaining: no `&&`, `||`, `;`, pipes `|`, redirects `>`/`<` or `$(...)`. Two checks in one
  milestone become ONE project script entry the command calls (`npm run check:p5`,
  `mix check.p5`), declared as a deliverable of that phase;
- no quoted argument (there is no shell: a quote reaches the program as a character) and no
  inline script (`node -e`, `python -c`, `elixir -e`, `mix run -e`);
- each phase lists 8 to 12 `planned_tasks`;
- `depends_on` lists ids of phases in the roadmap, forms no cycle, and the first phase depends
  on nothing;
- the top-level `"surface"` is present and ONE of `"web"` (opened in a browser), `"mobile"` (an
  app on a phone), `"desktop"` (a windowed app on a computer), `"terminal"` (a command-line
  program) or `"none"` (no screen: an API, a library, a data job); check it against the request
  and the platform research, never keep it by default;
- a phase with a screen keeps `"interface": true` and the top-level `"quality"` block (with its
  `"screens"`: the string `"url"` or `"stage"`, never a list; web is `"url"`, terminal is `"stage"`, mobile and
  desktop take either; the routes go in `"pages"`), and only a `web`, `mobile`, `desktop` or `terminal` product has such a phase:
  with `none`, drop the `"interface": true` or correct the surface.

A milestone you rewrite while fixing something else (performance, a flow, a test path) is held
to the same rules: an `&&` slipped into a corrected command refuses the whole roadmap.

{{previous_error}}Step C output:

{{concept}}
