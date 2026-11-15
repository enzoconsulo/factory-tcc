---
id: react-typescript
version: 2
origin: "distilled from affaan-m/everything-claude-code agents/react-reviewer.md (consulted 2026-10-26), plus pitfalls from this factory's own web dashboards"
license: "MIT (everything-claude-code)"
reviewed: 2026-10-26
remove-when: "no active project uses React, or the per-version metric shows no gain over 10 tasks"
proof: "npm test && npx tsc --noEmit"
labels: react, typescript
---

## Hooks

- Hooks only at the top of a component or of a `use*` hook: never after an early `return`,
  inside an `if` or inside a loop.
- Complete dependency arrays on `useEffect`/`useMemo`/`useCallback`; an `eslint-disable` for
  `exhaustive-deps` only with the reason written beside it.
- An effect that subscribes to something cleans up: listener, interval,
  `EventSource`/WebSocket and `fetch` (with `AbortController`). Without cleanup the screen
  leaks and receives updates after it is gone.
- A value computed from props/state is computed during render, not stored in `useState` and
  synchronised by an effect. An update that depends on the previous value uses the functional
  form (`setX(x => ...)`), against a stale closure.

## State and lists

- Never mutate state (`push`, field assignment) and then call `setState` with the same
  reference.
- The `key` of a dynamic list is the item id, never the index.
- State initialised from a prop needs a `key` on the parent to reset when the prop changes.
- `memo`/`useMemo` only with a measured gain.

## Security

- `dangerouslySetInnerHTML` only with sanitised content; an `href`/`src` coming from external
  data rejects `javascript:` and `data:`.
- A secret never goes in a client-exposed variable (`VITE_*`, `NEXT_PUBLIC_*`,
  `REACT_APP_*`); a session token does not go in `localStorage`.

## Accessibility and forms

- Anything clickable is a `<button>`/`<a>`, never `<div onClick>`. Every field has a
  `<label>` and a `name`.
- An error is not colour alone; `target="_blank"` carries `rel="noopener noreferrer"`;
  heading levels do not skip.
- A form is a `<form>` with `onSubmit` and `preventDefault()`.

## TypeScript

- Anything of unknown shape (a response body, `JSON.parse`, a caught error, an event target,
  a DOM lookup, storage) is `unknown` until a real check narrows it: a schema parse (e.g.
  `zod`), a type guard, `typeof`/`in`/`instanceof`. A type assertion only tells the compiler
  to stop looking, so the failure moves to runtime. When the compiler complains, fix the
  model of the data (a generic argument, a guard), never silence it: no `any`, no
  assertion to a concrete type, no `@ts-ignore`.
- A Promise without `await` or `.catch` is a defect: the error vanishes silently.

## Tests

- Testing Library by what the user sees (`getByRole`, `getByLabelText`), not by CSS class. A
  network-call test mocks `fetch`, with no server running.
- `_management/` (the factory's) goes in `.prettierignore` and in the `ignores` of
  `eslint.config.js`, or a project-wide format check fails on files no task may touch.
