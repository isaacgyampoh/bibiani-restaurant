import {
  createLocalJWKSet,
  createRemoteJWKSet,
  decodeJwt,
  type JSONWebKeySet,
  type JWTVerifyGetKey,
  jwtVerify,
} from 'jose';

export interface VerifiedToken {
  authUserId: string;
  /** How the session was established (Supabase `amr`): password, otp (PIN session), recovery (email link). */
  authMethods: string[];
  /** The sign-in session (Supabase `session_id`); binds a PIN session to its device. */
  sessionId?: string | null;
}

export interface AccessTokenVerifier {
  verify(token: string): Promise<VerifiedToken>;
}

export class InvalidTokenError extends Error {
  constructor(reason: string) {
    super(`Invalid access token: ${reason}`);
    this.name = 'InvalidTokenError';
  }
}

/**
 * Verifies Supabase Auth access tokens locally.
 *  - Hosted Supabase: against the project's published asymmetric signing keys (JWKS).
 *  - Self-hosted Auth (the shared VPS platform signs with one secret per application): HS256 with
 *    that secret, when `jwtSecret` is given.
 * Each mode accepts only its own algorithms, so a token cannot choose how it is checked.
 */
export class JwksTokenVerifier implements AccessTokenVerifier {
  private readonly keys: JWTVerifyGetKey | Uint8Array;
  private readonly algorithms: string[];
  private readonly issuer: string;

  constructor(
    supabaseUrl: string,
    keys?: JWTVerifyGetKey,
    options: { jwtSecret?: string; issuer?: string } = {},
  ) {
    const base = supabaseUrl.replace(/\/+$/, '');
    this.issuer = options.issuer ?? `${base}/auth/v1`;
    if (options.jwtSecret) {
      if (options.jwtSecret.length < 32) throw new Error('AUTH_JWT_SECRET must be at least 32 characters');
      this.keys = new TextEncoder().encode(options.jwtSecret);
      this.algorithms = ['HS256'];
    } else {
      this.keys = keys ?? createRemoteJWKSet(new URL(`${base}/auth/v1/.well-known/jwks.json`));
      this.algorithms = ['ES256', 'RS256', 'EdDSA'];
    }
  }

  async verify(token: string): Promise<VerifiedToken> {
    try {
      const { payload } = await jwtVerify(token, this.keys as JWTVerifyGetKey, {
        issuer: this.issuer,
        audience: 'authenticated',
        algorithms: this.algorithms,
      });
      if (typeof payload.sub !== 'string' || payload.sub.length === 0)
        throw new InvalidTokenError('missing subject');
      const amr = Array.isArray(payload.amr) ? (payload.amr as { method?: unknown }[]) : [];
      return {
        authUserId: payload.sub,
        authMethods: amr.map((a) => String(a?.method ?? '')).filter(Boolean),
        sessionId: typeof payload.session_id === 'string' ? payload.session_id : null,
      };
    } catch (error) {
      if (error instanceof InvalidTokenError) throw error;
      throw new InvalidTokenError((error as Error).message);
    }
  }
}

/**
 * Moving from hosted Supabase to the self-hosted Auth: screens and desktop apps that were open
 * before the switch still hold sessions issued by the hosted project, until they reload or update.
 * During that transition both are accepted: the server's own tokens (primary, HS256) and tokens the
 * HOSTED project signed with its published keys (given as a static key set, so no call to Supabase is
 * needed). The token's issuer picks the verifier and each verifier still checks its own issuer and
 * algorithms, so a token cannot choose a weaker check. Removing the transition settings ends it.
 */
export class TransitionTokenVerifier implements AccessTokenVerifier {
  private readonly hosted: JwksTokenVerifier;
  private readonly hostedIssuer: string;
  private readonly seen = new Map<string, number>();

  constructor(
    private readonly primary: AccessTokenVerifier,
    hostedSupabaseUrl: string,
    hostedKeys: JSONWebKeySet,
    /** Told (at most every 10 minutes per login) when a hosted-project session is accepted. */
    private readonly onHosted?: (authUserId: string) => void,
    /** After this moment hosted-project sessions are refused: the transition ends by itself. */
    private readonly until?: Date,
    private readonly now: () => Date = () => new Date(),
  ) {
    const base = hostedSupabaseUrl.replace(/\/+$/, '');
    this.hostedIssuer = `${base}/auth/v1`;
    this.hosted = new JwksTokenVerifier(base, createLocalJWKSet(hostedKeys));
  }

  verify(token: string): Promise<VerifiedToken> {
    let iss: unknown;
    try {
      iss = decodeJwt(token).iss;
    } catch {
      return Promise.reject(new InvalidTokenError('malformed'));
    }
    if (iss !== this.hostedIssuer) return this.primary.verify(token);
    if (this.until && this.now() > this.until)
      return Promise.reject(new InvalidTokenError('the hosted-project transition has ended'));
    return this.hosted.verify(token).then((v) => {
      const now = Date.now();
      if (this.onHosted && (this.seen.get(v.authUserId) ?? 0) < now - 600_000) {
        this.seen.set(v.authUserId, now);
        this.onHosted(v.authUserId);
      }
      return v;
    });
  }
}
