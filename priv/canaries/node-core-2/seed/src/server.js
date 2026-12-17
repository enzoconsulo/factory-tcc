const express = require('express');
const { books } = require('./books');

function createServer({ list = books } = {}) {
  const app = express();
  app.get('/books', (req, res) => {
    res.json(list);
  });
  app.use((req, res) => {
    res.status(404).json({ error: 'not found' });
  });
  return app;
}

module.exports = { createServer };
