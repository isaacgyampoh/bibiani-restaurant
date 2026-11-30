import { createApplication } from '@rp/application';
import {
  createJsonLogger,
  createPostgresDatabase,
  cryptoSecrets,
  HmacPinHasher,
  JwksTokenVerifier,
  PgIdentityRegistry,
  PgPrincipalResolver,
  PgUnitOfWork,
  randomIds,
  SupabaseAuthDirectory,
  SupabaseImageStore,
  sha256Fingerprinter,
  systemClock,
  TransitionTokenVerifier,
} from '@rp/infrastructure';
import { createHttpApp } from './http/app';
import { createReadiness } from './http/health';

/** The single place concrete infrastructure is chosen. Used by the Node server and the serverless entry. */
export function compose(env: Record<string, string | undefined> = process.env) {
  const required = (name: string): string => {
    const value = env[name];
    if (!value) throw new Error(`Missing required environment variable ${name}. See .env.example.`);
    return value;
  };
  const supabaseUrl = required('SUPABASE_URL');
  // Moving off hosted Supabase: also accept sessions the hosted project issued, verified with its
  // published keys given here (AUTH_TRANSITION_JWKS), until every screen has reloaded. Off when unset.
  const transition = (primary: JwksTokenVerifier) =>
    env.AUTH_TRANSITION_SUPABASE_URL && env.AUTH_TRANSITION_JWKS
      ? new TransitionTokenVerifier(
          primary,
          env.AUTH_TRANSITION_SUPABASE_URL,
          JSON.parse(env.AUTH_TRANSITION_JWKS),
          // Who still signs in with a hosted session: tells when the transition can end.
          (authUserId) => logger.info('auth.hosted_session', { authUserId }),
          env.AUTH_TRANSITION_UNTIL ? new Date(env.AUTH_TRANSITION_UNTIL) : undefined,
        )
      : primary;
  const logger = createJsonLogger({
    service: 'api',
    env: env.APP_ENV ?? 'development',
    release: env.RELEASE ?? 'local',
  });
  const db = createPostgresDatabase(required('DATABASE_URL'), { max: Number(env.DB_POOL_MAX ?? 5) });
  const app = createApplication({
    printJobMaxAgeMinutes: env.PRINT_JOB_MAX_AGE_MINUTES ? Number(env.PRINT_JOB_MAX_AGE_MINUTES) : undefined,
    // Secret key used ONLY here, server-side, for creating staff/device logins.
    auth: new SupabaseAuthDirectory(
      supabaseUrl,
      required('SUPABASE_SECRET_KEY'),
      required('SUPABASE_ANON_KEY'),
    ),
    identity: new PgIdentityRegistry(db),
    secrets: cryptoSecrets,
    deviceAccountDomain: env.DEVICE_ACCOUNT_DOMAIN ?? 'devices.example.com',
    // Staff PINs are digested with a server-only secret; without it PIN sign-in is simply off.
    pinHasher: env.PIN_PEPPER ? new HmacPinHasher(env.PIN_PEPPER) : undefined,
    publicUrl: env.APP_URL?.replace(/\/$/, ''),
    // Product photos in Supabase Storage (same project), written only by this server.
    images: new SupabaseImageStore(supabaseUrl, required('SUPABASE_SECRET_KEY')),
    uow: new PgUnitOfWork(db, {
      statementTimeoutMs: Number(env.DB_STATEMENT_TIMEOUT_MS ?? 8000),
      lockTimeoutMs: Number(env.DB_LOCK_TIMEOUT_MS ?? 4000),
    }),
    clock: systemClock,
    ids: randomIds,
    fingerprint: sha256Fingerprinter,
    logger,
  });
  const http = createHttpApp({
    app,
    // Self-hosted Auth (VPS) signs with a per-application secret; hosted Supabase publishes keys.
    verifier: transition(
      new JwksTokenVerifier(supabaseUrl, undefined, {
        jwtSecret: env.AUTH_JWT_SECRET || undefined,
        issuer: env.AUTH_JWT_ISSUER || undefined,
      }),
    ),
    resolver: new PgPrincipalResolver(db),
    logger,
    allowedOrigins: (env.ALLOWED_ORIGINS ?? '')
      .split(',')
      .map((o) => o.trim())
      .filter(Boolean),
    release: env.RELEASE ?? 'local',
    ops: {
      record: async (kind) => {
        await db.query('select app.ops_record($1)', [kind]);
      },
      health: async () => (await db.query<{ h: unknown }>('select app.ops_health() as h'))[0]?.h,
    },
    monitorToken: env.MONITOR_TOKEN,
    readiness: createReadiness({
      db,
      supabaseUrl,
      sharedSecretAuth: Boolean(env.AUTH_JWT_SECRET),
      release: env.RELEASE ?? 'local',
      environment: env.APP_ENV ?? 'development',
    }),
  });
  return { http, db, logger };
}
