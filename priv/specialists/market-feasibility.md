---
id: market-feasibility
version: 1
origin: "distilled from affaan-m/everything-claude-code .agents/skills/market-research/SKILL.md @d2ef2680594f9a17526a6e1a2e18b3d242c5d17b, MERGED with phuryn/pm-skills @2a12295a7717569baa7be181b4cfebe3ca38a6bb pm-product-discovery/skills/identify-assumptions-new and prioritize-assumptions, and with the risk list of wshobson/agents @4bde3168b43c0655c4d00ea2726e631719908a6d plugins/before-you-build (all fetched 2026-11-09 via raw.githubusercontent.com; the tool returned summaries, not byte-exact files, so the wording is original). The ECC duplicated front-matter fence and the investor-diligence mode are not reproduced."
license: "MIT (everything-claude-code, pm-skills, wshobson/agents)"
reviewed: 2026-11-09
remove-when: "plans written with and without this entry show the same validation-first task order, the same named alternatives and the same go/no-go thresholds, or the factory stops planning from free-text requests"
proof: "the plan has a root task that tests the riskiest assumption cheaply, with a criterion that names a number and a command, and every build task depends on it"
labels: role-planner
---

## Scope

Whether the thing is worth building and what could make it fail, decided BEFORE the task list.
It does not cover how to build it. A narrow fix or a refactor with clear acceptance criteria
needs none of this.

## Fact, inference, recommendation

- Write three kinds of sentence and mark them: a fact has a source and a date, an inference
  says what it was derived from, a recommendation follows from both. The planner has no web
  access: a market size, a price or a competitor's traction it cannot cite is an ASSUMPTION
  to verify, never a number to invent.
- Old data is flagged as old. Include the evidence against the idea, not only for it.

## Sizing and alternatives

- Size two ways and compare: top-down (a report or public dataset) and bottom-up (customers
  reachable x share that would pay x price). If they differ by 10x, the assumption behind
  the gap is the finding.
- List what the user does today. The strongest competitor is often a spreadsheet, a phone
  call or doing nothing. Compare real behaviour and price, not marketing pages.

## Assumptions

- List assumptions across: value (does anyone urgently need it), usability, viability
  (money, budget, willingness to pay), feasibility (can it be built with what exists),
  go-to-market (how the first users hear of it), and ethics and legal limits.
- For each, rate confidence and impact. High impact with low confidence is the one to test
  first. High impact with high confidence goes straight to building.
- Keep product risk apart from engineering difficulty: hard to build is not the same as
  unlikely to be wanted.

## Tests before construction

- The cheapest test measures behaviour, not opinion: a sign-up page, a waitlist, five
  interviews with a recorded question, a manual pilot, a spike for the one unknown
  technical piece.
- Fix the success metric and the go/no-go threshold BEFORE running it ("at least 8 of 20
  visitors leave an e-mail"), so the result cannot be read to taste.
- In the plan, the riskiest assumption is a ROOT task and the build tasks depend on it.
  Its criterion names the number and a command that checks the result file.

## Delivery

- End with: a risk verdict (low, medium, high) in one sentence, the assumption most likely
  to fail, the smallest evidence to collect first, what NOT to build yet, and the open
  questions with the default the plan assumes.
