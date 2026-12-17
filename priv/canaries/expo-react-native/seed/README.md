# fixit

The app of a neighbourhood bike repair co-op: members ask for a repair and follow it. Expo (Expo
Router, TypeScript strict). The app opens in Expo Go; nothing else is installed on the phone.

- `src/app/`: the Expo Router app. `index.tsx` (the home screen) and `RequestRow.tsx` (its row) are
  done and in use.
- `src/theme.ts`: the colours, spacing and radii of the app.
- `src/api.ts`: `getJson(path)` for GET requests; the base URL is `EXPO_PUBLIC_API_URL`.
- `src/session.ts`: `getToken`, `setToken`, `clearToken`.
- `@/*` points to `src/*`.

The co-op's API (JSON, the member's token goes in `Authorization: Bearer <token>`):

- `POST /sign-in` `{ email, password }` answers `{ token }`, or 401.
- `GET /requests` answers `[{ id, title, bike, status, photoUrl }]` for the signed-in member.
- `GET /requests/:id` answers `{ id, title, bike, status, photoUrl, details }`, or 404.
- `POST /requests` `{ title, bike, details }` answers 201 and the new request, or 422.
- Every answer that is not 2xx carries `{ message }`.

There is no network and nothing to install in this environment: write the code as if it will run.
