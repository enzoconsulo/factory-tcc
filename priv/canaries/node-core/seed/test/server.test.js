const request = require('supertest');
const { createServer } = require('../src/server');

describe('GET /targets', () => {
  const server = createServer({ list: [{ name: 'A', url: 'https://a.test/' }] }).listen(3000);

  afterAll(() => server.close());

  it('lists the pages', async () => {
    const res = await request(server).get('/targets');
    expect(res.status).toBe(200);
    expect(res.body).toEqual([{ name: 'A', url: 'https://a.test/' }]);
  });

  it('answers 404 elsewhere', async () => {
    const res = await request(server).get('/nope');
    expect(res.status).toBe(404);
  });
});
