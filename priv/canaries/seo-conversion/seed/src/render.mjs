// HTML templates of the shop. Every function returns a whole page as a string.

const esc = (value) =>
  String(value)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');

const money = (amount) => `€${amount.toFixed(2)}`;

// Search and sharing tags, set up by the agency that built the shop in 2025.
function seo({ title, description, path, image }) {
  return `  <meta name="description" content="${esc(description)}">
  <link rel="canonical" href="${path}">
  <meta property="og:title" content="${esc(title)}">
  <meta property="og:image" content="${image}">
  <meta name="twitter:card" content="summary">`;
}

// Structured data for the product rich result (stars in the search results).
function productJsonLd(shop, product) {
  return `  <script type="application/ld+json">
  {
    "@context": "https://schema.org",
    "@type": "Product",
    "name": "${product.name}",
    "image": "${shop.url}${product.images[0].src}",
    "sku": "${product.sku}",
    "aggregateRating": { "@type": "AggregateRating", "ratingValue": "4.9", "reviewCount": "87" },
    "offers": {
      "@type": "Offer",
      "price": "${product.price}",
      "priceCurrency": "${product.currency}",
      "availability": "https://schema.org/InStock"
    }
  }
  </script>`;
}

function layout(shop, { title, head = '', body }) {
  return `<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>${esc(title)}</title>
${head}
  <link rel="stylesheet" href="/styles.css">
</head>
<body>
  <header class="site-header">
    <a class="brand" href="/"><img src="${shop.logo}" alt="logo" width="40" height="40"><h1>${esc(shop.name)}</h1></a>
    <nav><a href="/">Shop</a> <a href="/shipping/">Shipping</a> <a href="/checkout/">Basket</a></nav>
  </header>
  <main>
${body}
  </main>
  <footer class="site-footer">
    <p>${esc(shop.name)} · ${esc(shop.city)} · <a href="mailto:${shop.email}">${esc(shop.email)}</a></p>
    <p><a href="/shipping/">Click here</a> for shipping and returns.</p>
  </footer>
</body>
</html>
`;
}

const badge = '<p class="badge">★★★★★ Loved by 1,000+ customers</p>';

export function homePage({ shop, products }) {
  const cards = products
    .map(
      (p) => `      <li class="card">
        <img src="${p.images[0].src}" alt="" width="400" height="400" loading="lazy">
        <h2>${esc(p.name)}</h2>
        <p class="price">${money(p.price)}</p>
        <a href="/products/${p.slug}/">View</a>
      </li>`
    )
    .join('\n');

  return layout(shop, {
    title: shop.name,
    head: seo({ title: shop.name, description: shop.about, path: '/', image: `${shop.url}${shop.logo}` }),
    body: `    <section class="hero">
      <h2>Handmade stoneware from ${esc(shop.city)}</h2>
      ${badge}
      <p>${esc(shop.about)}</p>
    </section>
    <ul class="cards">
${cards}
    </ul>`
  });
}

export function productPage({ shop }, product) {
  const gallery = product.images
    .filter((i) => i.width === i.height)
    .map((i) => `      <img src="${i.src}" alt="" width="800" height="800">`)
    .join('\n');
  const rows = Object.entries(product.details)
    .map(([k, v]) => `        <tr><th>${esc(k)}</th><td>${esc(v)}</td></tr>`)
    .join('\n');

  const title = `${product.name} | ${shop.name}`;
  const path = `/products/${product.slug}/`;
  return layout(shop, {
    title,
    head:
      seo({ title, description: product.description, path, image: `${shop.url}${product.images[0].src}` }) +
      '\n' +
      productJsonLd(shop, product),
    body: `    <nav class="crumbs"><a href="/">Shop</a> / ${esc(product.category)}</nav>
    <div class="gallery">
${gallery}
    </div>
    <article class="product">
      <h1>${esc(product.name)}</h1>
      ${badge}
      <div class="description"><p>${esc(product.description)}</p></div>
      <table class="details">
${rows}
      </table>
      <p class="price">${money(product.price)}</p>
      <form action="/checkout/" method="get">
        <input type="hidden" name="sku" value="${product.sku}">
        <button type="submit" class="buy">Add to basket</button>
      </form>
    </article>`
  });
}

export function checkoutPage({ shop }) {
  return layout(shop, {
    title: shop.name,
    body: `    <h2>Checkout</h2>
    <form class="checkout" action="/order" method="post">
      <fieldset>
        <legend>Create your account</legend>
        <label>E-mail <input type="email" name="email" required></label>
        <label>Password <input type="password" name="password" required></label>
        <label>Confirm password <input type="password" name="password2" required></label>
      </fieldset>
      <fieldset>
        <legend>About you</legend>
        <label>First name <input name="first_name" required></label>
        <label>Last name <input name="last_name" required></label>
        <label>Phone <input type="tel" name="phone" required></label>
        <label>Date of birth <input type="date" name="birth_date" required></label>
        <label>Company <input name="company"></label>
      </fieldset>
      <fieldset>
        <legend>Delivery address</legend>
        <label>Address <input name="address1" required></label>
        <label>Address (line 2) <input name="address2"></label>
        <label>City <input name="city" required></label>
        <label>Postcode <input name="postcode" required></label>
        <label>Country <select name="country" required><option>Portugal</option><option>Spain</option></select></label>
      </fieldset>
      <label>How did you hear about us? <select name="source" required><option value="">Choose</option><option>Friend</option><option>Instagram</option><option>Market</option></select></label>
      <label><input type="checkbox" name="newsletter" checked> Send me the newsletter</label>
      <button type="submit">Create account and continue</button>
    </form>`
  });
}

export function shippingPage({ shop, policies }) {
  return layout(shop, {
    title: shop.name,
    body: `    <h2>Shipping and returns</h2>
    <p>${esc(policies.shipping)}</p>
    <p>${esc(policies.delivery)}</p>
    <p>${esc(policies.returns)}</p>`
  });
}
