# Barro Azul shop

The online shop of a small pottery studio: `node build.mjs` writes the static site into `dist/`
(the home page, one page per product, the checkout and the shipping page) from `data/shop.json`,
the studio's own export. The templates are in `src/render.mjs`, the styles in `src/styles.css`.
Plain Node, no dependencies.
