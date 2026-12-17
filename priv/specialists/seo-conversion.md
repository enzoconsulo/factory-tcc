---
id: seo-conversion
version: 1
origin: "distilled on 2026-11-16 from coreyhaines31/marketingskills skills/cro, skills/cro/references/form.md, skills/schema and skills/seo-audit @ 1f83744. Narrowed to what a check can read in the built HTML: the audit questionnaires, A/B test ideas, copy formulas and the 'Join 10,000+ teams' social-proof headline pattern were dropped, the last because it invites invented numbers."
license: "MIT (marketingskills); rules cited, no text copied"
reviewed: 2026-11-16
remove-when: "a check over the built HTML (title and description lengths, one h1, canonical, the four preview tags, a Product JSON-LD that parses, no rating without data) shows no difference against the generic role, or the factory stops building public pages that sell"
proof: "build the site and read the HTML: title at most 60 characters, description 140-160, one h1, lang and canonical, og:title, og:description, og:image 1200x630 and twitter:card, every ld+json block passes JSON.parse with Product.offers.price; sitemap.xml and robots.txt exist; grep finds no rating, review count or badge the data does not hold"
labels: seo-conversion
---

## Every public page

- One `<title>`, unique across the site, at most 60 characters: the page subject first, the
  brand last (`Speckled Serving Bowl | Barro Azul`). Shorten a long name; never let it overflow.
- One `<meta name="description">` of 140-160 characters, unique, written for that page (what it
  is, one concrete detail, a reason to click), never the body text cut mid-word.
- Exactly one `<h1>`, the page subject; the site name in the header is not a heading.
  `<html lang>` set; `<link rel="canonical">` with the absolute URL of the page itself.
- Readable addresses (`/products/speckled-serving-bowl/`), link text that names its target
  (never "click here"), an `alt` on every image that says what it shows.

## Link preview

`og:title`, `og:description`, `og:url`, `og:image` as an absolute URL of a 1200x630 image (with
`og:image:width` and `og:image:height`), and `twitter:card` = `summary_large_image`. A square
photo is cropped badly in chats: use the wide crop when the data has one.

## Structured data

- JSON-LD in `<script type="application/ld+json">`, built with `JSON.stringify` from the data
  the page renders, never by string concatenation; every block must pass `JSON.parse`.
- Product page: `Product` (`name`, `image`, `description`, `sku`) with `offers` as an `Offer`:
  `price` (`"48.00"`, no currency sign), `priceCurrency` in ISO 4217, `availability` as
  `https://schema.org/InStock` or `https://schema.org/OutOfStock` from the stock data, `url`.
- `BreadcrumbList` (`position`, `name`, `item`) on inner pages; `Organization` (`name`, `url`,
  `logo`) on the home page.
- A project that publishes pages generates `sitemap.xml` with the canonical URLs of indexable
  pages only (no checkout, no account) and `robots.txt` with an absolute `Sitemap:` line.

## Conversion

- First screen: what it is, the price and one primary action. Price, shipping cost, delivery
  time and the return policy sit next to the buy button, not only on a policy page.
- Buying needs no account: guest checkout, the account offered after the order. The form asks
  only what delivery and payment need: no password, birth date, company or "how did you hear".

## Proof

Social proof only from real data in the project: never invent a rating, review, star, customer
count, badge, "bestseller" or scarcity ("only 2 left"). With no such data, show none, and
remove a hard-coded one you find. No `aggregateRating` or `review` in JSON-LD without real
reviews behind it.
