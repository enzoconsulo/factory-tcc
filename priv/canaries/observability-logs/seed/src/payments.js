const PAYMENTS_URL = process.env.PAYMENTS_URL ?? 'http://payments.internal:8080';

// Charges the deposit for a rental. Throws when the payments service refuses or is down.
export async function charge({ amountCents, cardToken, email }) {
  const response = await fetch(`${PAYMENTS_URL}/charges`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ amountCents, cardToken, email }),
  });
  if (!response.ok) throw new Error(`payments answered ${response.status}`);
  return response.json();
}
