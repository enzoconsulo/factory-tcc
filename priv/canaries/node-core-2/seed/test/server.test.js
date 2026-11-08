const request = require('supertest');
const { expect } = require('chai');
const { createServer } = require('../src/server');

describe('GET /books', () => {
  const server = createServer({ list: [{ isbn: '1', title: 'A', copies: 1 }] }).listen(3000);

  after(() => server.close());

  it('lists the books', async () => {
    const res = await request(server).get('/books');
    expect(res.status).to.equal(200);
    expect(res.body).to.deep.equal([{ isbn: '1', title: 'A', copies: 1 }]);
  });

  it('answers 404 elsewhere', async () => {
    const res = await request(server).get('/nope');
    expect(res.status).to.equal(404);
  });
});
