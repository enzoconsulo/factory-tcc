const STYLE = `
  body { font-family: sans-serif; max-width: 40rem; margin: 2rem auto; }
  nav a { margin-right: 1rem; }
  .bio { border-left: 4px solid #6a994e; padding-left: 1rem; }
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
<nav><a href="/">Home</a><a href="/profile">My profile</a></nav>
<h1>${title}</h1>
${body}
</body>
</html>`;
}

export function sendHtml(res, status, html, headers = {}) {
  res.writeHead(status, { 'content-type': 'text/html; charset=utf-8', ...headers });
  res.end(html);
}
