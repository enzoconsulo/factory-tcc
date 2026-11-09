---
id: ci-github-actions
version: 1
origin: "distilled from wshobson/agents plugins/cicd-automation/skills/github-actions-templates/SKILL.md @4bde3168b43c0655c4d00ea2726e631719908a6d (MIT). The source is mostly workflow templates and a ten-line best-practice list, so the rules below come from docs.github.com (Secure use reference, Workflow syntax, Control the concurrency of workflows and jobs), consulted 2026-11-09. Source patterns corrected, not copied: tags as the only pinning, static AWS access keys for a Kubernetes deploy, test and deploy workflows with no permissions block, on push and pull_request unfiltered, no concurrency and no timeout, a Node 18 matrix, and a failure notification written as if success()."
license: "MIT (wshobson/agents); docs.github.com facts, no text copied"
reviewed: 2026-11-09
remove-when: "actionlint and a read of the workflows find no difference in permissions, pinning, injection, credentials and concurrency against the generic role, or the factory stops targeting GitHub Actions"
proof: "actionlint .github/workflows/* reports nothing; every uses: of a third-party action is a 40-hex SHA; no secret AWS key; the deploy job names an environment"
labels: ci-github-actions
---

## Token and triggers

- Start from `permissions: contents: read` at the top of the file and raise one job at a time.
  Naming any permission sets every unnamed one to `none`, so name what the job needs.
- `pull_request_target` and `workflow_run` run with secrets and a write-capable token. Never
  check out or run the pull request's code in them (a `ref` of the PR head followed by
  `npm ci` is the classic hole). Build and test on `pull_request`.
- `on: [push, pull_request]` runs a branch's commits twice once a PR is open. Give `push` a
  `branches: [main]` filter and leave `pull_request` open.

## Untrusted text

- `${{ github.event.pull_request.title }}` (also `body`, `head.ref`, `github.head_ref`, issue
  and comment bodies, commit messages) is pasted into the script before the shell parses it:
  a title containing a quote and a command runs that command. Pass it through `env:` and read
  `"$TITLE"` in `run:`.

## Actions and credentials

- Pin every third-party action to a full 40-hex commit SHA from the action's own repository,
  with the version as a comment (`# v4.1.0`). A tag can be moved or deleted. Never invent a
  SHA: copy it from the project's reviewed list or resolve it
  (`gh api repos/<owner>/<repo>/commits/<tag> --jq .sha`), and say in the notes if you could not.
- Cloud access goes through OIDC: `permissions: id-token: write` on the deploy job and
  `role-to-assume`, not `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` kept as secrets.
- A secret is one value per secret (redaction matches exact strings); mask any value derived
  from one with `::add-mask::`.

## Concurrency, time and cost

- CI: a `concurrency` group per ref with `cancel-in-progress: true`, so a new push replaces the
  stale run. Deploy: its own group with `cancel-in-progress: false`; cancelling a deploy
  midway leaves a half-applied release.
- `timeout-minutes` on every job: the default is 360, and a hung test bills six hours.
- `actions/setup-node` with `cache: npm`, and `npm ci` (lockfile) instead of `npm install`.
  Build the matrix from Node lines that are still maintained.

## Deploy

- Run deploys on a version tag or `workflow_dispatch`, and give the job an `environment:`
  (required reviewers, secrets scoped to it). A pipeline that cannot run in this environment is
  checked by reading it and by `actionlint`, never by pushing.
