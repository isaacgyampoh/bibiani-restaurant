import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import {
  createTestApp,
  createTestDatabase,
  type RestaurantFixture,
  seedRestaurant,
  type TestApp,
  type TestDatabase,
} from '../src';
import { line, uuid } from './helpers';

/**
 * A print agent that was off for days must not print days of old tickets when it comes back
 * (production 2026-11-30: 397 jobs queued since 5 October). Jobs older than the expiry age are
 * expired (cancelled, kept with the reason) instead of printed; fresh jobs and deliberate reprints print;
 * orders are untouched.
 */
describe('print jobs expire instead of printing late', () => {
  let db: TestDatabase;
  let f: RestaurantFixture;
  let t: TestApp;
  beforeAll(async () => {
    db = await createTestDatabase();
    f = await seedRestaurant(db, { slug: 'print-expiry' });
    t = createTestApp(db);
  });
  afterAll(() => db.close());

  const orderFor = async (productId: string) =>
    t.app.submitOrder.execute(await t.as(f.authUsers.cashier), {
      orderId: uuid(),
      branchId: f.branchId,
      areaId: f.areas.takeaway,
      items: [line(productId, 1)],
      send: { submissionId: uuid() },
    });
  const jobRow = async (id: string) =>
    (
      await db.query<{ status: string; last_error: string | null }>(
        'select status, last_error from print_jobs where id = $1',
        [id],
      )
    )[0]!;

  it('an old job is expired (kept, with the reason); a fresh one prints; the order is untouched', async () => {
    const old = await orderFor(f.products.chicken);
    const fresh = await orderFor(f.products.coke);
    const oldJob = old.tickets[0]!.printJobs[0]!.id;
    const freshJob = fresh.tickets[0]!.printJobs[0]!.id;
    const daysAgo = new Date(t.clock.now().getTime() - 3 * 86_400_000).toISOString();
    await db.query('update print_jobs set created_at = $2, next_attempt_at = $2 where id = $1', [
      oldJob,
      daysAgo,
    ]);
    await db.query('update print_jobs set created_at = $2, next_attempt_at = $2 where id = $1', [
      freshJob,
      t.clock.now().toISOString(),
    ]);

    const claimed = await t.app.claimPrintJobs.execute(await t.as(f.authUsers.agent), { limit: 50 });
    expect(claimed.some((j) => j.id === oldJob)).toBe(false);
    expect(claimed.some((j) => j.id === freshJob)).toBe(true);
    expect(await jobRow(oldJob)).toMatchObject({ status: 'cancelled' });
    expect((await jobRow(oldJob)).last_error).toMatch(/^Expired: not printed within 360 minutes/);
    expect((await t.app.getOrder.execute(await t.as(f.authUsers.manager), old.id)).status).toBe('submitted');

    // Expired is final: a later claim does not resurrect it.
    const again = await t.app.claimPrintJobs.execute(await t.as(f.authUsers.agent), { limit: 50 });
    expect(again.some((j) => j.id === oldJob)).toBe(false);
  });

  it('authorised staff can still print an expired job deliberately (retry); it then prints', async () => {
    const old = await orderFor(f.products.chicken);
    const jobId = old.tickets[0]!.printJobs[0]!.id;
    const daysAgo = new Date(t.clock.now().getTime() - 3 * 86_400_000).toISOString();
    await db.query('update print_jobs set created_at = $2, next_attempt_at = $2 where id = $1', [
      jobId,
      daysAgo,
    ]);
    await t.app.claimPrintJobs.execute(await t.as(f.authUsers.agent), { limit: 50 });
    expect(await jobRow(jobId)).toMatchObject({ status: 'cancelled' });

    await expect(t.app.retryPrintJob.execute(await t.as(f.authUsers.cashier), jobId)).rejects.toThrow(); // not allowed
    expect(await t.app.retryPrintJob.execute(await t.as(f.authUsers.manager), jobId)).toEqual({
      status: 'pending',
    });
    const claimed = await t.app.claimPrintJobs.execute(await t.as(f.authUsers.agent), { limit: 50 });
    expect(claimed.some((j) => j.id === jobId)).toBe(true); // not expired again: it was queued just now
    const audit = await db.query(
      `select 1 from audit_logs where entity_id = $1 and action = 'print_job.retry'`,
      [jobId],
    );
    expect(audit.length).toBe(1);
  });
});
