# harvest

The app of a community garden: members share what their plots produce and pick it up from each
other. Expo (Expo Router, TypeScript strict). The app opens in Expo Go on the members' own phones;
nothing else is installed on them.

- `src/app/`: the Expo Router app. `index.tsx` (the home screen) is done and in use; it links to
  `/produce`. `produce/index.tsx` and `produce/new.tsx` are stubs, still to build.
- `src/theme.ts`: the colours, spacing, radii and type sizes of the app.
- `src/api.ts`: `getJson(path)` and `postJson(path, body)`; both throw an `ApiError` carrying the
  API's `message` when the answer is not 2xx. The base URL is `EXPO_PUBLIC_API_URL`.
- `@/*` points to `src/*`.

The garden's API (JSON):

- `GET /listings` answers every listing of the season in one array, newest first (a few dozen in
  spring, several hundred by late summer):
  `[{ id, what, category, kg, plot, phone, postedAt }]`, where `category` is `vegetables`,
  `fruit` or `herbs`, `kg` a number and `postedAt` an ISO date.
- `POST /listings` `{ what, category, kg, email, phone }` answers 201 and the new listing, or 422
  `{ message }` (for instance "kg must be more than 0").

There is no network and nothing to install in this environment: write the code as if it will run.
