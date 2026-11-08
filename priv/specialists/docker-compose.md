---
id: docker-compose
version: 1
origin: "official Docker documentation (docs.docker.com/build/building/multi-stage, /reference/dockerfile, /reference/compose-file/services, /reference/compose-file/secrets, consulted 2026-11-03) and docs.npmjs.com/cli/v10/commands/npm-prune (2026-11-03), plus affaan-m/everything-claude-code skills/docker-patterns/SKILL.md @b38be6a7f6350964d59328b52f0624e1d1d552d1 (MIT) only as a topic index — three skill errors were not followed: a moving tag presented as the counterexample to `:latest`, 'secrets only in Swarm', and the ECC plugin harness section, discarded entirely"
license: "public Docker and npm documentation; topic index MIT (everything-claude-code)"
reviewed: 2026-11-03
remove-when: "canary 2026-11-08: WITH 0.90 x WITHOUT 0.97, no criterion gained; the entry worsened image pinning (WITH 0/3 x WITHOUT 2/3): its tag guidance is conditional ('when the example must always reproduce') and shows one image, so the builder pinned that image and left the others on a major tag"
proof: "docker compose config and docker build"
labels: docker
retired: yes
---

## Multi-stage build

- `docker build --target <stage>` builds only up to the named stage, without running the
  later stages of the Dockerfile — docs.docker.com/build/building/multi-stage/
  (2026-11-03): "you don't necessarily need to build the entire Dockerfile including
  every stage. You can specify a target build stage." Use it to isolate the `dev`/`build`
  stage from `production` in the same file, without keeping two Dockerfiles.

## Non-root user

- `USER <name>` in the Dockerfile sets the default user from there on, only for the STAGE
  where the instruction appears — docs.docker.com/reference/dockerfile/, `USER` section
  (2026-11-03). A `COPY --from=<other stage>` does not inherit the `USER` of the source
  stage. Confirm the final image with `docker run --rm <image> id`: `uid=0` means the image
  runs as root, even with `USER` written in an earlier stage that is not the last.

## .dockerignore

- `.dockerignore` lists `.env`, `.env.*`, `node_modules`, `.git` and `Dockerfile*`/
  `docker-compose*.yml` themselves. Without it, environment secrets and irrelevant
  artifacts enter the build context and may stay in an image layer.

## Service readiness (depends_on)

- The short `depends_on` syntax (a list of names) only waits for the dependency's container
  to START, never to become ready — docs.docker.com/reference/compose-file/services/#depends_on
  (2026-11-03): "Compose does not wait for dependency services to be 'healthy' before
  starting a dependent service." `condition: service_started` has the same effect as that
  short syntax.
- `condition: service_healthy` only works when the target service declares `healthcheck`:
  the same documentation defines "healthy" as "as indicated by healthcheck" — without a
  `healthcheck` on the target service there is no health status to wait for.

## Production dependencies in Node

- `npm prune --omit=dev` removes `devDependencies` from the final image —
  docs.npmjs.com/cli/v10/commands/npm-prune (2026-11-03): "If the `--omit=dev` flag is
  specified ... this command will remove the packages specified in your devDependencies."
  `--production` does not appear in this documentation; do not depend on it in a new stage.

## Tags and reproducibility

- A fixed tag avoids `:latest`, but a tag like `postgres:16-alpine`, or an image with no
  tag at all, is also moving: it may point to different content the next day. When the
  example must always reproduce the same build, pin the full version
  (`postgres:16.4-alpine3.20`) or the digest (`@sha256:...`), and say so explicitly.

## Secrets in Compose

- The Compose `secrets` element works in a plain `docker compose up`, outside Swarm —
  docs.docker.com/reference/compose-file/secrets/ (2026-11-03): the `environment` source
  "is only supported by Docker Compose" and "not supported when deploying with docker stack
  deploy" (Swarm). Do not treat `secrets` as a Swarm-only feature.

## Compose in production

- The official documentation does not state, either way, that Compose is suitable for
  running in production. Do not repeat that recommendation without citing the page that
  supports it.
