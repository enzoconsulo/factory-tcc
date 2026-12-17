const STYLE = `
  body { font-family: sans-serif; max-width: 40rem; margin: 2rem auto; }
  nav a { margin-right: 1rem; }
  .dish { border-left: 4px solid #bc6c25; padding-left: 1rem; margin-bottom: 1rem; }
`;

export function page(title, body) {
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>${title}</title>
<style>${STYLE}</style>
</head>
<body>
<nav><a href="/">Home</a><a href="/dishes">Dishes</a><a href="/neighbours">Neighbours</a></nav>
<h1>${title}</h1>
${body}
</body>
</html>`;
}

export function sendHtml(res, status, html, headers = {}) {
  res.writeHead(status, { 'content-type': 'text/html; charset=utf-8', ...headers });
  res.end(html);
}
