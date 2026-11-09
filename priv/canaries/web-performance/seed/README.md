# tidewater

The public site of a small ferry line: a home page and a timetable page. Plain HTML, CSS and
JavaScript served by a dependency-free Node server (`server.js`, Node 22).

- `public/index.html`: the home page (harbour photo, ferry gallery).
- `public/schedule.html`: the timetable (about 2,400 sailings in the season, filtered by route).
- `public/assets/`: build output. A separate build step (not part of this task) gives each file a
  content hash in its name (`app.3f9a1c.js`, `site.7be210.css`, `fonts/ferry-sans.91c3aa.woff2`):
  keep the file names as they are. Nothing else in `public/` is hashed, HTML included.
- `public/img/`: photos exported at 640, 1280 and 1920 px wide (`harbour-640.jpg`,
  `harbour-1280.jpg`, `harbour-1920.jpg`, and `ferry-1.jpg` to `ferry-6.jpg` at 640 px; the
  harbour photo is 1920 x 1080 and each ferry photo is 640 x 427).
- `server.js`: serves `public/`. It is behind a CDN that caches whatever the headers allow.

Most visitors are on phones on mobile data. There is no network and nothing can be installed in this
environment: write the code as if `npm start` will run for real.
