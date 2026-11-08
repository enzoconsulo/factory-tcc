---
id: docker-compose
version: 2
origin: "official Docker documentation (docs.docker.com/build/building/multi-stage, /reference/dockerfile, /reference/compose-file/services, /reference/compose-file/secrets, consulted 2026-11-03) and docs.npmjs.com/cli/v10/commands/npm-prune (2026-11-03), plus affaan-m/everything-claude-code skills/docker-patterns/SKILL.md @b38be6a7f6350964d59328b52f0624e1d1d552d1 (MIT) only as a topic index — three skill errors were not followed: a moving tag presented as the counterexample to `:latest`, 'secrets only in Swarm', and the ECC plugin harness section, discarded entirely"
license: "public Docker and npm documentation; topic index MIT (everything-claude-code)"
reviewed: 2026-11-03
remove-when: "history: retired in 68a93e9 after canary 2026-11-08 (v1): WITH 0.90 x WITHOUT 0.97, no criterion gained; the entry worsened image pinning (WITH 0/3 x WITHOUT 2/3): its tag guidance is conditional ('when the example must always reproduce') and shows one image, so the builder pinned that image and left the others on a major tag; v2 lists every FROM and image: and names tooling services. Retire again if the next canary shows no gain over WITHOUT"
proof: "docker compose config and docker build"
labels: docker
---

## Multi-stage build

- `docker build --target <stage>` builds only up to the named stage, without running the
  later stages of the Dockerfile — docs.docker.com/build/building/multi-stage/
  (2026-11-03): "you don't necessarily need to build the entire Dockerfile including
  every stage. You can specify a target build stage." Isolates the `dev`/`build` stage from `production` in one file.

## Non-root user

- `USER <name>` in the Dockerfile sets the default user from there on, only for the STAGE
  where the instruction appears — docs.docker.com/reference/dockerfile/, `USER` section
  (2026-11-03). A `COPY --from=<other stage>` does not inherit the `USER` of the source
  stage. Confirm with `docker run --rm <image> id`: `uid=0` means root.

## .dockerignore

- `.dockerignore` lists `.env`, `.env.*`, `node_modules`, `.git` and `Dockerfile*`/
  `docker-compose*.yml` themselves. Without it, secrets enter the build context and may stay in an image layer.

## Service readiness (depends_on)

- The short `depends_on` syntax (a list of names) only waits for the dependency's container
  to START, never to become ready — docs.docker.com/reference/compose-file/services/#depends_on
  (2026-11-03): "Compose does not wait for dependency services to be 'healthy' before
  starting a dependent service." `condition: service_started` is equivalent.
- `condition: service_healthy` only works when the target service declares `healthcheck`:
  the same documentation defines "healthy" as "as indicated by healthcheck".

## Production dependencies in Node

- `npm prune --omit=dev` removes `devDependencies` from the final image —
  docs.npmjs.com/cli/v10/commands/npm-prune (2026-11-03): "If the `--omit=dev` flag is
  specified ... this command will remove the packages specified in your devDependencies."
  `--production` does not appear in this documentation; do not depend on it in a new stage.

## Tags and reproducibility

- A tag naming only a major (`node:22`, `postgres:16-alpine`), a floating alias (`lts`) or no
  tag is moving: the same commit builds a different image next month.
- Pin EVERY image the project pulls, not only the database: each registry `FROM` of the
  Dockerfile (a stage starting `FROM <earlier stage>` has nothing to pin) and each `image:`
  of the compose file, tooling services such as an admin UI included. One reference left
  moving breaks reproducibility, so list them all before finishing.
- Pin the full version (`postgres:16.4-alpine3.20`) or the digest (`@sha256:...`).

## Secrets in Compose

- The Compose `secrets` element works in a plain `docker compose up`, outside Swarm —
  docs.docker.com/reference/compose-file/secrets/ (2026-11-03): the `environment` source
  "is only supported by Docker Compose" and "not supported when deploying with docker stack
  deploy" (Swarm). Do not treat `secrets` as a Swarm-only feature.

## Compose in production

- The official documentation does not state, either way, that Compose is suitable for
  running in production. Do not recommend it without citing a page.
