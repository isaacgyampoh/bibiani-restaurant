// REHEARSALS ONLY (deploy.sh --staging --restore; never the final cutover, where refreshing a device's
// session here would rotate the token the device still holds):
// every login with a live session refreshes its real session token through the server's Auth, then
// MY FOOD's API says who it is; that must match the restored records (staff, role, branch / device).
// No token or e-mail is printed.  Env: DB (superuser URL of the rehearsal db), WEB (http://host), ANON
import postgres from 'postgres';

const sql = postgres(process.env.DB, { max: 1 });
const rows = await sql`
  select distinct on (u.id) u.id user_id, rt.token, s.id session_id
  from auth.users u
  join auth.sessions s on s.user_id = u.id
  join auth.refresh_tokens rt on rt.session_id = s.id and not rt.revoked
  order by u.id, rt.updated_at desc`;
let ok = 0;
let failed = 0;
const out = [];
for (const r of rows) {
  const res = await fetch(`${process.env.WEB}/auth/v1/token?grant_type=refresh_token`, {
    method: 'POST',
    headers: { apikey: process.env.ANON, 'content-type': 'application/json' },
    body: JSON.stringify({ refresh_token: r.token }),
  });
  const body = await res.json();
  if (res.status !== 200 || !body.access_token) {
    out.push(`  refresh FAILED for one login (HTTP ${res.status} ${body.error_code ?? body.error ?? ''})`);
    failed++;
    continue;
  }
  const me = await fetch(`${process.env.WEB}/v1/me`, {
    headers: { authorization: `Bearer ${body.access_token}` },
  });
  const m = await me.json();
  // What the records say this login is: the staff member (roles and branches) or the paired device.
  const [staff] = await sql`select s.id from public.staff s where s.user_id = ${r.user_id} and s.is_active`;
  const [device] =
    await sql`select d.id, d.kind, d.branch_id from public.devices d where d.auth_user_id = ${r.user_id} and d.is_active`;
  let expectBranches = [];
  if (staff) {
    const roles = await sql`select sr.branch_id from public.staff_roles sr where sr.staff_id = ${staff.id}`;
    expectBranches = roles.some((x) => x.branch_id === null)
      ? (
          await sql`select b.id from public.branches b join public.staff s on s.restaurant_id = b.restaurant_id where s.id = ${staff.id} and b.is_active`
        ).map((b) => b.id)
      : [...new Set(roles.map((x) => x.branch_id))];
  } else if (device) expectBranches = [device.branch_id];
  const gotBranches = (m.branches ?? []).map((b) => b.id);
  const who = staff
    ? m.kind === 'staff' && m.staffId === staff.id
    : device
      ? m.kind === 'device' && m.device?.id === device.id
      : false;
  const sameBranches = JSON.stringify([...expectBranches].sort()) === JSON.stringify([...gotBranches].sort());
  const pass = me.status === 200 && who && sameBranches;
  if (pass) ok++;
  else failed++;
  out.push(
    `  ${pass ? 'PASS' : 'FAIL'} ${staff ? 'staff' : device ? `device (${device.kind})` : 'login without staff/device'}: ` +
      `session refreshed; /v1/me ${me.status}; identity ${who ? 'matches' : 'DIFFERS'}; branches ${gotBranches.length} ${sameBranches ? 'match' : `DIFFER (expected ${expectBranches.length})`}`,
  );
}
await sql.end();
console.log(out.join('\n'));
console.log(`${ok} of ${rows.length} live logins carried over and identified correctly; ${failed} failed`);
process.exit(failed ? 1 : 0);
