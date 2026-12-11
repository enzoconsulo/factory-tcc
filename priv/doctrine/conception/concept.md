Step C - CONCEPTION. From the request, the brief and the research above, write the concept and
the roadmap.

Answer in this order and nothing else:

1. The concept in Markdown, with these sections: `## Audience`, `## Value proposition`,
   `## MVP` (what is IN), `## Later` (what is deliberately OUT), `## Risks` (each with a
   mitigation), `## Stack` (the technology choices, each with the reason). The LOOK is not
   decided here: later, six visual directions are drawn and the client picks one, and what this
   text says would make the six the same. Name no colour, typeface, visual metaphor, light or dark
   theme, or form of chart that the request itself does not ask for, not even as an assumption.
2. ONE final ```json block with the roadmap:

```json
{
  "surface": "web",
  "quality": {
    "contrast": "AA",
    "axe": "no serious or critical",
    "performance": {"metric": "lcp_ms", "limit": 2500},
    "widths": [375, 768, 1280],
    "pages": ["/"],
    "flows": ["an end-to-end flow the user must be able to finish"]
  },
  "phases": [
    {
      "id": "P1",
      "title": "short title",
      "objective": "what is true when the phase is over",
      "deliverables": ["what exists"],
      "interface": true,
      "milestone": {
        "criterion": "what proves the phase is done",
        "command": "one command, e.g. mix test test/foo_test.exs"
      },
      "planned_tasks": ["title of each planned task"],
      "depends_on": []
    }
  ]
}
```

Roadmap rules (the code that reads it REFUSES violations):

- cover the WHOLE project, from foundation to the last useful phase;
- each phase has an EXECUTABLE milestone: a `command` that runs a binary on the allowlist
  (mix, npm, node, python, pytest, cargo, go, git read-only...), a single command, no `&&`,
  `;`, pipes or redirects. It runs with the app DOWN, as the suite of every task does; what needs the
  app up belongs to the `gate:*` stages, which the factory runs after it;
- each phase lists 8 to 12 `planned_tasks`;
- `depends_on` lists phase ids; it must not form a cycle; the first phase depends on nothing;
- the `deliverables` of the LAST phase include the delivery package, which the factory checks
  before the project is delivered: `DEPLOY.md` step by step; `.env.example` with every
  environment variable the code reads; a CI (`.github/workflows/ci.yml`); a one-page
  `CHECKLIST.md` with what only the human does (accounts, keys, domain, store, privacy law); a
  `## Maintenance` section in `README.md` saying how to ask for a change and report a defect
  with `mix factory.plan`.
- the top-level `"surface"` says where the product is used, ONE of:
  - `"web"`: a site or web app opened in a browser, on any device;
  - `"mobile"`: an app installed on a phone (Expo / React Native, its screens open in Expo web);
  - `"desktop"`: a windowed app on a computer (Electron, Tauri, a webview, .NET);
  - `"terminal"`: a command-line or terminal program, no graphical screen;
  - `"none"`: no screen at all (an API, a library, a data job, a background service).
  It comes from the request and the platform found in the research, never from a default. A
  product with two fronts declares the one of its first phase with `"interface": true`.
- a phase with a screen has `"interface": true` (the default is `false`), and a `web`,
  `mobile`, `desktop` or `terminal` product may have one: with `none`, no phase is an interface
  phase. When any phase has one,
  the roadmap carries the top-level `"quality"` block: `contrast` (`"AA"` or `"AAA"`), `axe`,
  `performance` (`metric` `"lcp_ms"` or `"score"`, and a numeric `limit`), `widths` (default by
  surface: web `[375, 768, 1280]`, mobile `[390]`, desktop `[1024, 1280]`), `pages` (default
  `["/"]`) and at least one end-to-end `flow`. `"screens"` says how the milestone gets the
  screens: `"url"` (it captures the running app; the only value on `web`, the default on
  `mobile` and `desktop`) or `"stage"` (the project writes them in its own `gate:screens` stage:
  the only value on `terminal`, and the one for a NATIVE mobile or desktop app, whose window
  has no URL). With `"stage"`, `performance` is not asked and `widths` is ignored, and `pages`
  are screen NAMES (lowercase letters, digits and `-`, default `["main"]`), one per screen the
  reviewer must see. The milestone
  of every interface phase runs quality gates generated from these limits against the running
  app, so write REAL limits: they come from the audience and the platform found in the research
  (a public on 3G phones, an internal desktop tool, a kiosk), not from a generic value.
