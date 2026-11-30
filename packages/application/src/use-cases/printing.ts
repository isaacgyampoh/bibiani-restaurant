import type {
  AgentConfigView,
  ClaimedPrintJobView,
  ClaimPrintJobsCommand,
  PrintJobResultCommand,
  PrintQueueView,
  TestPrintCommand,
} from '@rp/contracts';
import { applyPrintOutcome, DomainError, PRINT_RETRY_POLICY, testPageDocument } from '@rp/domain';
import { authorize, type Principal, type RequestContext } from '../principal';
import { CommitLog, type Dependencies } from './shared';

function agentOf(principal: Principal): { deviceId: string; branchId: string } {
  const branchId = principal.grants[0]?.branchId;
  if (
    principal.kind !== 'device' ||
    principal.deviceKind !== 'print_agent' ||
    !principal.deviceId ||
    !branchId
  ) {
    throw new DomainError('FORBIDDEN', 'Only a paired print agent can do this');
  }
  authorize(principal, 'print.agent', branchId);
  return { deviceId: principal.deviceId, branchId };
}

export class GetAgentConfig {
  constructor(private readonly deps: Dependencies) {}

  async execute(ctx: RequestContext): Promise<AgentConfigView> {
    const agent = agentOf(ctx.principal);
    return this.deps.uow.run(ctx.principal.restaurantId, async (tx) => ({
      agentDeviceId: agent.deviceId,
      branchId: agent.branchId,
      printers: await tx.printJobs.agentPrinters(agent.deviceId),
    }));
  }
}

/**
 * Leases ready jobs to the calling agent. Expired leases (agent crashed or lost
 * network mid-print) are first turned into failed attempts marked as possible
 * duplicates, so they are retried rather than lost.
 */
export class ClaimPrintJobs {
  constructor(private readonly deps: Dependencies) {}

  async execute(ctx: RequestContext, cmd: ClaimPrintJobsCommand): Promise<ClaimedPrintJobView[]> {
    const agent = agentOf(ctx.principal);
    const now = this.deps.clock.now();
    const log = new CommitLog(ctx);
    const jobs = await this.deps.uow.run(ctx.principal.restaurantId, async (tx) => {
      for (const job of await tx.printJobs.expiredLeases(agent.deviceId, now)) {
        const backup = await tx.printJobs.backupPrinterFor(job.printerId);
        const next = applyPrintOutcome(job, 'lease_expired', now, backup);
        await tx.printJobs.appendAttempt({
          jobId: job.id,
          claimId: job.claimId!,
          agentDeviceId: job.claimedByDeviceId,
          printerId: job.printerId,
          outcome: 'lease_expired',
          error: 'Lease expired before the agent reported a result',
        });
        await tx.printJobs.update(job.id, {
          status: next.status,
          attempts: next.attempts,
          printerId: next.printerId,
          possibleDuplicate: next.possibleDuplicate,
          nextAttemptAt: next.nextAttemptAt ?? undefined,
          deadAt: next.deadAt,
          claimId: null,
          claimedByDeviceId: null,
          leaseExpiresAt: null,
          lastError: 'Lease expired',
        });
        log.add('print_job.lease_expired', { printJobId: job.id, orderId: job.orderId, next: next.status });
      }

      // Old unprinted jobs are expired, not printed (configurable; history kept, reprint stays possible).
      const maxAge = this.deps.printJobMaxAgeMinutes ?? 360;
      const expired = await tx.printJobs.expireStale(
        agent.deviceId,
        new Date(now.getTime() - maxAge * 60_000),
        `Expired: not printed within ${maxAge} minutes (reprint deliberately if still needed)`,
      );
      if (expired.length)
        log.add('print_job.expired', {
          count: expired.length,
          orderIds: [...new Set(expired.map((e) => e.orderId).filter(Boolean))].slice(0, 50),
        });

      const ready = await tx.printJobs.lockReady(agent.deviceId, now, cmd.limit);
      const leaseExpiresAt = new Date(now.getTime() + PRINT_RETRY_POLICY.leaseSeconds * 1000);
      for (const job of ready) {
        await tx.printJobs.update(job.id, {
          status: 'claimed',
          claimId: this.deps.ids.uuid(),
          claimedByDeviceId: agent.deviceId,
          leaseExpiresAt,
          lastAttemptAt: now,
        });
      }
      const claimed = await tx.printJobs.claimed(ready.map((j) => j.id));
      if (claimed.length > 0) {
        log.add('print_job.claimed', {
          agentDeviceId: agent.deviceId,
          printJobIds: claimed.map((j) => j.id),
          orderIds: [...new Set(claimed.map((j) => j.orderId))],
        });
      }
      return claimed;
    });
    log.flush(this.deps.logger);
    return jobs.map((j) => ({ ...j, leaseExpiresAt: j.leaseExpiresAt.toISOString() }));
  }
}

/** Agent reports what happened. Reports for an old lease are rejected so a late answer cannot overwrite a newer attempt. */
export class ReportPrintJobResult {
  constructor(private readonly deps: Dependencies) {}

  async execute(ctx: RequestContext, jobId: string, cmd: PrintJobResultCommand): Promise<{ status: string }> {
    const agent = agentOf(ctx.principal);
    const now = this.deps.clock.now();
    const log = new CommitLog(ctx);
    const status = await this.deps.uow.run(ctx.principal.restaurantId, async (tx) => {
      const job = await tx.printJobs.findForUpdate(jobId);
      if (!job) throw new DomainError('NOT_FOUND', 'Print job not found', { jobId });
      if (
        job.status !== 'claimed' ||
        job.claimId !== cmd.claimId ||
        job.claimedByDeviceId !== agent.deviceId
      ) {
        throw new DomainError('STALE_PRINT_CLAIM', 'This print lease is no longer valid', {
          jobId,
          status: job.status,
        });
      }
      const backup = cmd.outcome === 'printed' ? null : await tx.printJobs.backupPrinterFor(job.printerId);
      const next = applyPrintOutcome(job, cmd.outcome, now, backup);
      await tx.printJobs.appendAttempt({
        jobId,
        claimId: cmd.claimId,
        agentDeviceId: agent.deviceId,
        printerId: job.printerId,
        outcome: cmd.outcome,
        error: cmd.error ?? null,
      });
      await tx.printJobs.update(jobId, {
        status: next.status,
        attempts: next.attempts,
        printerId: next.printerId,
        possibleDuplicate: next.possibleDuplicate,
        nextAttemptAt: next.nextAttemptAt ?? undefined,
        printedAt: next.printedAt,
        deadAt: next.deadAt,
        claimId: null,
        claimedByDeviceId: null,
        leaseExpiresAt: null,
        lastError: cmd.outcome === 'printed' ? null : (cmd.error ?? cmd.outcome),
      });
      await tx.printJobs.recordPrinterStatus(
        job.printerId,
        cmd.outcome === 'printed' ? null : (cmd.error ?? cmd.outcome),
        now,
      );
      const fields = {
        printJobId: jobId,
        orderId: job.orderId,
        productionTicketId: job.productionTicketId,
        printerId: job.printerId,
        outcome: cmd.outcome,
        status: next.status,
        attempts: next.attempts,
        possibleDuplicate: next.possibleDuplicate,
        reroutedTo: next.reroutedToBackup ? next.printerId : undefined,
        error: cmd.error ?? undefined,
      };
      log.add(next.status === 'dead' ? 'print_job.dead' : 'print_job.result', fields);
      if (next.status === 'dead') {
        await tx.devices.appendEvent(job.printerId, 'print_job_dead', {
          printJobId: jobId,
          error: cmd.error ?? null,
        });
      }
      return next.status;
    });
    log.flush(this.deps.logger);
    return { status };
  }
}

/** Manager puts a failed/dead job back in the queue. Audited. */
export class RetryPrintJob {
  constructor(private readonly deps: Dependencies) {}

  async execute(ctx: RequestContext, jobId: string): Promise<{ status: string }> {
    const now = this.deps.clock.now();
    const log = new CommitLog(ctx);
    const status = await this.deps.uow.run(ctx.principal.restaurantId, async (tx) => {
      const job = await tx.printJobs.findForUpdate(jobId);
      if (!job) throw new DomainError('NOT_FOUND', 'Print job not found', { jobId });
      authorize(ctx.principal, 'print.manage', job.branchId);
      // An EXPIRED job (cancelled because it was too old to print automatically) may be printed
      // deliberately by authorised staff; other cancelled jobs stay cancelled.
      const expired = job.status === 'cancelled' && (job.lastError ?? '').startsWith('Expired:');
      if (job.status !== 'dead' && job.status !== 'failed' && !expired) {
        throw new DomainError('INVALID_TRANSITION', `A ${job.status} print job cannot be retried`, { jobId });
      }
      await tx.printJobs.update(jobId, {
        status: 'pending',
        maxAttempts: job.attempts + PRINT_RETRY_POLICY.maxAttempts,
        nextAttemptAt: now,
        deadAt: null,
      });
      await tx.audit.append({
        branchId: job.branchId,
        actorStaffId: ctx.principal.staffId,
        actorDeviceId: ctx.deviceId,
        action: 'print_job.retry',
        entityType: 'print_job',
        entityId: jobId,
        before: { status: job.status, attempts: job.attempts },
        after: { status: 'pending' },
        correlationId: ctx.correlationId,
      });
      log.add('print_job.retry_requested', { printJobId: jobId, orderId: job.orderId });
      return 'pending';
    });
    log.flush(this.deps.logger);
    return { status };
  }
}

export class GetPrintQueue {
  constructor(private readonly deps: Dependencies) {}

  async execute(ctx: RequestContext, branchId: string): Promise<PrintQueueView> {
    authorize(ctx.principal, 'print.manage', branchId);
    return this.deps.uow.run(ctx.principal.restaurantId, (tx) => tx.read.printQueue(branchId));
  }
}

/**
 * Queues a test page on a printer so a manager can prove it is connected. Goes through the
 * same queue and print agent as real tickets. Retrying with the same requestId prints once.
 */
export class SendTestPrint {
  constructor(private readonly deps: Dependencies) {}

  async execute(
    ctx: RequestContext,
    printerId: string,
    cmd: TestPrintCommand,
  ): Promise<{ printJobId: string }> {
    const now = this.deps.clock.now();
    const log = new CommitLog(ctx);
    const result = await this.deps.uow.run(ctx.principal.restaurantId, async (tx) => {
      const printer = await tx.printJobs.printerInfo(printerId);
      if (!printer) throw new DomainError('NOT_FOUND', 'Printer not found', { printerId });
      authorize(ctx.principal, 'print.manage', printer.branchId);
      if (!printer.isActive)
        throw new DomainError(
          'VALIDATION_FAILED',
          'This printer is turned off. Turn it on before testing it.',
        );
      const dedupeKey = `test:${cmd.requestId}`;
      const replay = await tx.printJobs.findByDedupeKey(dedupeKey);
      if (replay) return { printJobId: replay.id };
      const branch = await tx.config.branch(printer.branchId);
      const id = this.deps.ids.uuid();
      await tx.printJobs.insert([
        {
          id,
          branchId: printer.branchId,
          printerId,
          originalPrinterId: printerId,
          kind: 'test',
          orderId: null,
          productionTicketId: null,
          copyNo: 1,
          dedupeKey,
          document: testPageDocument({
            printerName: printer.name,
            paperWidthMm: printer.paperWidthMm,
            requestedAt: now,
            timeZone: branch?.timezone ?? 'UTC',
          }),
          createdAt: now,
        },
      ]);
      await tx.audit.append({
        branchId: printer.branchId,
        actorStaffId: ctx.principal.staffId,
        actorDeviceId: ctx.deviceId,
        action: 'printer.test_print',
        entityType: 'device',
        entityId: printerId,
        after: { printJobId: id },
        correlationId: ctx.correlationId,
      });
      log.add('printer.test_print_queued', { printerId, printJobId: id });
      return { printJobId: id };
    });
    log.flush(this.deps.logger);
    return result;
  }
}
