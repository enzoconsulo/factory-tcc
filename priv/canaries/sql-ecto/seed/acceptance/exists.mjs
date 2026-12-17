import { existsSync } from 'node:fs';

for (const f of [
  'mix.exs',
  'lib/gym/member.ex',
  'lib/gym/members.ex',
  'lib/gym/reports.ex',
  'priv/repo/migrations/20260301000000_create_members.exs',
]) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
for (const f of [
  'priv/repo/migrations/20260401000000_add_tier_to_members.exs',
  'priv/repo/migrations/20260401000100_unique_member_email.exs',
  'priv/repo/migrations/20260401000200_create_memberships.exs',
  'lib/gym/membership.ex',
  'lib/gym/memberships.ex',
]) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found (the task asks for it)`);
    process.exit(1);
  }
}
console.log('ok');
