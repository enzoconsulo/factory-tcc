const express = require("express");

const app = express();
const router = express.Router();

// Lists the products.
app.get("/products", (req, res) => res.json([]));

router.post('/cart/:id', (req, res) => {
  res.sendStatus(201);
});

/** Starts the server on `port`. */
export async function start(port) {
  app.listen(port);
}

module.exports = { app, router };
