// Sends a text message through the studio's SMS gateway. It is a network call to a third party:
// 1 to 3 seconds, and it can fail.
export async function notifyMember(memberId, text) {
  const res = await fetch(`${process.env.SMS_GATEWAY}/send`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ memberId, text }),
  });
  if (!res.ok) throw new Error(`gateway answered ${res.status}`);
}
