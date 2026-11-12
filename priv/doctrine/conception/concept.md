Step C - CONCEPTION. From the request, the brief and the research above, write the concept and
the roadmap.

Answer in this order and nothing else:

1. The concept in Markdown, with these sections: `## Audience`, `## Value proposition`,
   `## MVP` (what is IN), `## Later` (what is deliberately OUT), `## Risks` (each with a
   mitigation), `## Stack` (the technology choices, each with the reason).
2. ONE final ```json block with the roadmap:

```json
{
  "phases": [
    {
      "id": "P1",
      "title": "short title",
      "objective": "what is true when the phase is over",
      "deliverables": ["what exists"],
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
  `;`, pipes or redirects;
- each phase lists 8 to 12 `planned_tasks`;
- `depends_on` lists phase ids; it must not form a cycle; the first phase depends on nothing;
- the `deliverables` of the LAST phase include the delivery package, which the factory checks
  before the project is delivered: `DEPLOY.md` step by step; `.env.example` with every
  environment variable the code reads; a CI (`.github/workflows/ci.yml`); a one-page
  `CHECKLIST.md` with what only the human does (accounts, keys, domain, store, privacy law); a
  `## Maintenance` section in `README.md` saying how to ask for a change and report a defect
  with `mix factory.plan`.
