const http = require('http');
const { targets } = require('./targets');

function createServer({ list = targets } = {}) {
  return http.createServer((req, res) => {
    if (req.method === 'GET' && req.url === '/targets') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify(list));
      return;
    }
    res.writeHead(404, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ error: 'not found' }));
  });
}

module.exports = { createServer };
