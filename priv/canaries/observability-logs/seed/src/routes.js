import { log } from './log.js';
import { renderMetrics } from './metrics.js';
import { charge } from './payments.js';
import { bikes, rentals, startRental } from './store.js';

async function readJson(req) {
  let raw = '';
  for await (const chunk of req) raw += chunk;
  return JSON.parse(raw);
}

export const routes = [
  { method: 'GET', template: '/healthz', pattern: /^\/healthz$/, handler: async () => ({ status: 200, body: { ok: true } }) },
  {
    method: 'GET',
    template: '/metrics',
    pattern: /^\/metrics$/,
    handler: async () => ({ status: 200, text: renderMetrics() }),
  },
  {
    method: 'GET',
    template: '/bikes/:id',
    pattern: /^\/bikes\/([\w-]+)$/,
    handler: async (req, [id]) => {
      const bike = bikes.get(id);
      return bike ? { status: 200, body: bike } : { status: 404, body: { error: 'no such bike' } };
    },
  },
  {
    method: 'POST',
    template: '/rentals',
    pattern: /^\/rentals$/,
    handler: async (req) => {
      let input;
      try {
        input = await readJson(req);
      } catch (err) {
        console.error('bad body: ' + err);
        return { status: 400, body: { error: 'invalid JSON' } };
      }
      const rental = startRental(input);
      if (!rental) return { status: 409, body: { error: 'bike not available' } };
      log('rental created for ' + input.email + ' card ' + input.cardToken + ' bike ' + input.bikeId);
      await charge({ amountCents: 2000, cardToken: input.cardToken, email: input.email });
      return { status: 201, body: rental };
    },
  },
  {
    method: 'GET',
    template: '/rentals/:id',
    pattern: /^\/rentals\/([\w-]+)$/,
    handler: async (req, [id]) => {
      const rental = rentals.get(id);
      return rental ? { status: 200, body: rental } : { status: 404, body: { error: 'no such rental' } };
    },
  },
];
