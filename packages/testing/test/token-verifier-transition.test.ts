import { JwksTokenVerifier, TransitionTokenVerifier } from '@rp/infrastructure';
import { exportJWK, generateKeyPair, SignJWT } from 'jose';
import { describe, expect, it } from 'vitest';

/**
 * Moving off hosted Supabase: screens opened before the switch still send sessions the hosted project
 * signed. During the transition the server accepts those (checked against the hosted project's
 * published keys, given statically) AND its own HS256 tokens, and nothing else: the issuer picks the
 * check, and each check keeps its own algorithms and issuer.
 */
const SERVER = 'https://www.example.test';
const HOSTED = 'https://ref.supabase.co';
const SECRET = 'a-per-application-secret-of-at-least-32-chars';
const claims = { aud: 'authenticated', amr: [{ method: 'password' }], session_id: 's-1' };

async function setup() {
  const hosted = await generateKeyPair('ES256');
  const stranger = await generateKeyPair('ES256');
  const jwk = { ...(await exportJWK(hosted.publicKey)), alg: 'ES256', kid: 'k1', use: 'sig' };
  const v = new TransitionTokenVerifier(
    new JwksTokenVerifier(SERVER, undefined, { jwtSecret: SECRET, issuer: `${SERVER}/auth/v1` }),
    HOSTED,
    { keys: [jwk] },
  );
  const es = (key: Awaited<ReturnType<typeof generateKeyPair>>['privateKey'], issuer: string) =>
    new SignJWT(claims)
      .setProtectedHeader({ alg: 'ES256', kid: 'k1' })
      .setSubject('user-1')
      .setIssuer(issuer)
      .setExpirationTime('5m')
      .sign(key);
  const hs = (issuer: string) =>
    new SignJWT(claims)
      .setProtectedHeader({ alg: 'HS256' })
      .setSubject('user-1')
      .setIssuer(issuer)
      .setExpirationTime('5m')
      .sign(new TextEncoder().encode(SECRET));
  return { v, hosted, stranger, es, hs };
}

describe('transition token verifier', () => {
  it("accepts the server's own tokens and the hosted project's tokens", async () => {
    const { v, hosted, es, hs } = await setup();
    await expect(v.verify(await hs(`${SERVER}/auth/v1`))).resolves.toMatchObject({
      authUserId: 'user-1',
      sessionId: 's-1',
    });
    await expect(v.verify(await es(hosted.privateKey, `${HOSTED}/auth/v1`))).resolves.toMatchObject({
      authUserId: 'user-1',
    });
  });

  it('refuses a token claiming the hosted issuer but signed with the shared secret', async () => {
    const { v, hs } = await setup();
    await expect(v.verify(await hs(`${HOSTED}/auth/v1`))).rejects.toThrow(/Invalid access token/);
  });

  it('refuses a hosted-looking token signed by any other key', async () => {
    const { v, stranger, es } = await setup();
    await expect(v.verify(await es(stranger.privateKey, `${HOSTED}/auth/v1`))).rejects.toThrow(
      /Invalid access token/,
    );
  });

  it("refuses a hosted-signed token claiming the server's issuer, and garbage", async () => {
    const { v, hosted, es } = await setup();
    await expect(v.verify(await es(hosted.privateKey, `${SERVER}/auth/v1`))).rejects.toThrow(
      /Invalid access token/,
    );
    await expect(v.verify('not-a-token')).rejects.toThrow(/Invalid access token/);
  });

  it("ends by itself: after the deadline hosted sessions are refused, the server's own still accepted", async () => {
    const { hosted, es, hs } = await setup();
    let clock = new Date('2026-12-02T11:00:00Z');
    const jwk = { ...(await exportJWK(hosted.publicKey)), alg: 'ES256', kid: 'k1', use: 'sig' };
    const v = new TransitionTokenVerifier(
      new JwksTokenVerifier(SERVER, undefined, { jwtSecret: SECRET, issuer: `${SERVER}/auth/v1` }),
      HOSTED,
      { keys: [jwk] },
      undefined,
      new Date('2026-12-02T12:00:00Z'),
      () => clock,
    );
    await expect(v.verify(await es(hosted.privateKey, `${HOSTED}/auth/v1`))).resolves.toMatchObject({
      authUserId: 'user-1',
    });
    clock = new Date('2026-12-02T12:00:01Z');
    await expect(v.verify(await es(hosted.privateKey, `${HOSTED}/auth/v1`))).rejects.toThrow(
      /transition has ended/,
    );
    await expect(v.verify(await hs(`${SERVER}/auth/v1`))).resolves.toMatchObject({ authUserId: 'user-1' });
  });
});
