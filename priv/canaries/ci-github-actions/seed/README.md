# parcelpoint

The back end of a parcel-locker network: a small Node service (Node 22, no runtime dependencies).

- `src/index.js`: the service; `test/index.test.js`: its tests (`node --test`).
- `scripts/label.js`: `node scripts/label.js "<pull request title>" <number>` adds a label to a pull
  request with the GitHub CLI (`fix:` titles get `bug`, `feat:` titles get `feature`).
- `npm run lint`, `npm test` and `npm run build` (writes `dist/`) are the project's scripts;
  `package-lock.json` is committed.
- `.github/workflows/`: `ci.yml`, `deploy.yml` and `triage.yml`.
- `docs/PINS.md`: the third-party actions the maintainers have reviewed, with the commit each
  version points to.

Production is an S3 bucket (`parcelpoint-prod`, region `eu-west-1`). The AWS role that deploys is
`arn:aws:iam::123456789012:role/parcelpoint-deploy`, and it trusts GitHub's OIDC provider for this
repository. The repository has an environment called `production` with required reviewers.

Workflows cannot be run in this environment, and nothing can be installed or fetched: write them as
if they will run for real on GitHub-hosted runners.
