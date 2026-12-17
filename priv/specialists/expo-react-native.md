---
id: expo-react-native
version: 1
origin: "distilled from expo/skills plugins/expo/skills (expo-router, expo-data-fetching, expo-project-structure, expo-design-system, expo-native-ui; plugin 1.14.3) @a9e5bd3fa00b4e61f632e43f85da73aee1942582 (MIT), SKILL.md text only, no plugin or MCP installed. Written against Expo SDK 56: the skills name `SDK 56+` options (`expo-router/react-navigation`, `headerLargeTitleEnabled`) and `SDK 55+` loaders; the newest `expo-template-tabs` published on 2026-11-08 is already 58.x, so the version-tied lines are marked and must be rechecked on an upgrade. Left out: SwiftUI/Liquid Glass flourishes, `@expo/ui`, animation, EAS."
license: "MIT (expo/skills)"
reviewed: 2026-11-08
remove-when: "a screen walk-through (failed load, empty list, retry) and a grep for literal colours show no difference against the generic role, or the factory stops generating Expo apps"
proof: "npx expo-doctor and npx tsc --noEmit pass; the app opens in Expo Go and each data screen shows loading, error, empty and content; grep finds no hex colour outside the theme folder"
labels: expo, react-native
---

## Routes

- `app/` (or `src/app/`) holds ONLY routes: every file there becomes a route, so components,
  hooks and helpers live in sibling folders (`components/`, `hooks/`, `utils/`, and
  `screens/` for a screen body a route file just renders). Import through the `@/` alias.
- File names are kebab-case, with no special characters. The app always has a route for `/`
  (it may sit in a group). `_layout.tsx` defines each stack. Moving a file out of `app/` means writing it anew,
  repointing every import and deleting the old file: a leftover there stays a live route.
- A server route is a `+api.ts` file; group them in `app/api/` and keep server-only helpers in
  `server/`. Only `EXPO_PUBLIC_*` variables reach the client bundle; a secret is read in a `+api` file.

## Data screens

- Four states: loading, error, empty, content. Loading is not empty: empty means resolved with
  zero items, shown by `ListEmptyComponent` with a next action; never decide while the first fetch runs.
- Decide the screen from the data first: items present means the list, with a small inline
  retry if the last refresh failed; the full error page is only for a failure with nothing to show.
- When the first screen or a redirect depends on a stored token, render nothing (or the splash)
  until it is read, or every cold start flashes the wrong screen.
- A save disables the submit while pending and keeps the draft when it fails. Check
  `response.ok` after `fetch`: it does not throw on a 404 or 500. Keep tokens in `expo-secure-store`.

## Native UI

- Modules removed from React Native core: `Picker`, `WebView`, `SafeAreaView`, `AsyncStorage`.
  Use `react-native-safe-area-context`, or `contentInsetAdjustmentBehavior="automatic"` on the
  `ScrollView`/`FlatList`.
- `expo-audio` and `expo-video`, not `expo-av`; `expo-image`, not `<img>`; never `div` or `img`
  outside a DOM component. `process.env.EXPO_OS` over `Platform.OS`;
  `useWindowDimensions` over `Dimensions.get`.
- The screen title belongs to the stack header, not a `Text` at the top of the page.
- SDK 56+: import navigation types from `expo-router/react-navigation`, never `@react-navigation/*`.

## Theme

- One theme entry point (`theme.ts` or `theme/`). Every visual value repeated twice is a token;
  a hex colour, font size or spacing outside it is drift. Semantic colours (`Color` from
  `expo-router`) adapt to dark mode on their own.

## Tests

- The jest config declares `testTimeout: 30000`, never a per-test `timeout`: the first test of
  each file pays the cold `jest-expo` transform and the 5 s default fails it.
- A test needing the exported app exports ONCE (jest `globalSetup`, `--output-dir` to its own
  temp folder), never to `dist/` nor with `--clear`: parallel workers erase each other's export.
- A test that starts the app takes a free port of its own.
