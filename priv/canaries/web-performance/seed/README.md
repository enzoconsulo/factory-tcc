# tidewater

The public site of a small ferry line: a home page and a timetable page. Plain HTML, CSS and
JavaScript served by a dependency-free Node server (`server.js`, Node 22).

- `public/index.html`: the home page (harbour photo, ferry gallery).
- `public/schedule.html`: the timetable (about 2,400 sailings in the season, filtered by route).
  The sailings are generated in the browser by `public/assets/app.3f9a1c.js` (route, ferry, time and day
  from the sailing number); the server has no copy of them yet.
- `public/assets/`: build output. A separate build step (not part of this task) gives each file a
  content hash in its name (`app.3f9a1c.js`, `site.7be210.css`, `fonts/ferry-sans.91c3aa.woff2`):
  keep the file names as they are. Nothing else in `public/` is hashed, HTML included. The fonts folder
  also holds `ferry-display.5c2e77.woff2` and `.ttf`, the display face of the new brand (not used yet).
- `public/js/`: scripts of new pages that the build step has not hashed yet; a page can also keep its
  script inline. Do not edit the legacy scripts in `public/assets/`.
- `public/img/`: photos exported at 640, 1280 and 1920 px wide (`harbour-640.jpg`,
  `harbour-1280.jpg`, `harbour-1920.jpg`, and `ferry-1.jpg` to `ferry-6.jpg` at 640 px; the
  harbour photo is 1920 x 1080 and each ferry photo is 640 x 427).
- `server.js`: serves `public/`. It is behind a CDN that caches whatever the headers allow.

Every page starts from the head of `public/index.html`: the stylesheet, the stats tag and the font preload.
A sailing's fare is 1,200 cents on `Old Harbour - Island` and `Island - Old Harbour` and 1,800 cents on the
two routes that touch North Point.

Most visitors are on phones on mobile data. There is no network and nothing can be installed in this
environment: write the code as if `npm start` will run for real.
