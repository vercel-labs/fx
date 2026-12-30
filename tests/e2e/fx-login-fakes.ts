// A refreshable fx login for tests: writeFxLogin seeds ~/.fx/auth.json the
// way `fx login` saves it when FX_DISABLE_KEYCHAIN=1 is set, rotateFxLogin
// stands in for another fx process that refreshed the same login, and
// startFakeIssuer answers discovery, token refreshes, and team lookups. Pass
// the issuer's URL to fx as FX_TEST_OAUTH_ISSUER_URL.
import { chmodSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { renewKeyedFxLogin, signInKeyedFxLogin, storedFxLogin, storedKeyedFxLogin } from "./fx-login-store";

export const FX_LOGIN_TEAM_ID = "team_fixture";

export function fxLoginPath(home: string): string {
  return join(home, ".fx", "auth.json");
}

export function writeFxLogin(
  home: string,
  issuerUrl: string,
  accessToken: string,
  options: { refreshToken?: string; expiresAtMs?: number; fxAccount?: string | null } = {},
): void {
  const fxDir = join(home, ".fx");
  mkdirSync(fxDir, { recursive: true, mode: 0o700 });
  chmodSync(fxDir, 0o700);
  const fxAccount = options.fxAccount === undefined ? "acct_fixture" : options.fxAccount;
  writeLoginFile(home, {
    version: 1,
    issuer: issuerUrl,
    client_id: "test-client",
    access_token: accessToken,
    refresh_token: options.refreshToken ?? "seeded-refresh-token",
    expires_at_ms: options.expiresAtMs ?? Date.now() + 60 * 60 * 1000,
    scope: "openid offline_access use:ai-gateway",
    token_type: "Bearer",
    team_id: FX_LOGIN_TEAM_ID,
    team_slug: "example-team",
    ...(fxAccount !== null ? { fx_account: fxAccount } : {}),
  });
}

/// Saves a new access token into the login another fx process shares, as its
/// own refresh would: into the login store when the login is there, else into
/// the old record, which fx renews in place. Each file is replaced in one
/// rename.
export function rotateFxLogin(home: string, accessToken: string, refreshToken = `${accessToken}-refresh`): void {
  if (storedKeyedFxLogin(home)) {
    renewKeyedFxLogin(home, { access_token: accessToken, refresh_token: refreshToken, expires_at_ms: Date.now() + 60 * 60 * 1000 });
    return;
  }
  const login = JSON.parse(readFileSync(fxLoginPath(home), "utf8"));
  login.access_token = accessToken;
  login.refresh_token = refreshToken;
  login.expires_at_ms = Date.now() + 60 * 60 * 1000;
  writeLoginFile(home, login);
}

/// Saves a login for another team, as `fx login` in another new fx process
/// would: beside the first team's in the login store. The old record, if the
/// first login is there, stays as it is.
export function signInFxLoginToTeam(home: string, accessToken: string, teamId: string): void {
  const current = storedFxLogin(home);
  if (!current) throw new Error("no fx login to sign in beside");
  signInKeyedFxLogin(home, {
    ...current,
    access_token: accessToken,
    refresh_token: `${accessToken}-refresh`,
    expires_at_ms: Date.now() + 60 * 60 * 1000,
    team_id: teamId,
    team_slug: `${teamId}-slug`,
  });
}

/// The access token of the login fx reads now: the login store's last key,
/// else the old record.
export function storedFxLoginToken(home: string): string {
  const keyed = storedKeyedFxLogin(home);
  if (keyed) return keyed.access_token;
  return JSON.parse(readFileSync(fxLoginPath(home), "utf8")).access_token;
}

function writeLoginFile(home: string, login: Record<string, unknown>): void {
  const path = fxLoginPath(home);
  const staged = `${path}.rotating`;
  writeFileSync(staged, JSON.stringify(login) + "\n", { mode: 0o600 });
  chmodSync(staged, 0o600);
  renameSync(staged, path);
}

export type FakeIssuerOptions = {
  /// The access token each refresh issues, or a Response to send instead,
  /// such as a 500 or an invalid_grant error. Called once per refresh.
  refresh?: (count: number) => string | Response | Promise<string | Response>;
  /// A `/login` sign-in gets a device code that nobody approves, so its
  /// screen stays open with the code until the test ends.
  pendingDeviceSignIn?: boolean;
  /// A sign-in's device code is approved at once, and its token answer
  /// issues this access token.
  deviceSignIn?: { accessToken: string };
  /// Serves userinfo, as Vercel does: the account an access token belongs
  /// to, or null for a 401. Discovery advertises it only when set.
  userinfo?: (accessToken: string) => string | null;
};

export function startFakeIssuer(options: FakeIssuerOptions = {}) {
  const refreshes: Array<{ body: string; at: number }> = [];
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const url = new URL(request.url);
      const issuer = `http://127.0.0.1:${server.port}`;
      if (url.pathname === "/.well-known/openid-configuration") {
        return Response.json({
          issuer,
          device_authorization_endpoint: `${issuer}/oauth/device`,
          token_endpoint: `${issuer}/oauth/token`,
          revocation_endpoint: `${issuer}/oauth/revoke`,
          ...(options.userinfo ? { userinfo_endpoint: `${issuer}/userinfo` } : {}),
        });
      }
      if (options.userinfo && url.pathname === "/userinfo") {
        const account = options.userinfo(bearer(request.headers));
        if (account === null) return Response.json({ error: "invalid_token" }, { status: 401 });
        return Response.json({ sub: account });
      }
      if (options.deviceSignIn && url.pathname === "/oauth/device") {
        return Response.json({
          device_code: "device-code",
          user_code: "TEST-CODE",
          verification_uri: `${issuer}/verify`,
          verification_uri_complete: `${issuer}/verify?code=TEST-CODE`,
          expires_in: 300,
          interval: 1,
        });
      }
      if (options.deviceSignIn && url.pathname === "/oauth/token") {
        const form = await request.clone().formData();
        if (form.get("grant_type") === "urn:ietf:params:oauth:grant-type:device_code") {
          const accessToken = options.deviceSignIn.accessToken;
          return Response.json({
            access_token: accessToken,
            refresh_token: `${accessToken}-refresh`,
            expires_in: 3600,
            scope: "openid offline_access use:ai-gateway",
            token_type: "Bearer",
          });
        }
      }
      if (options.pendingDeviceSignIn && url.pathname === "/oauth/device") {
        return Response.json({
          device_code: "device-code",
          user_code: "TEST-CODE",
          verification_uri: `${issuer}/verify`,
          verification_uri_complete: `${issuer}/verify?code=TEST-CODE`,
          expires_in: 300,
          interval: 1,
        });
      }
      if (options.pendingDeviceSignIn && url.pathname === "/oauth/token") {
        const form = await request.clone().formData();
        if (form.get("grant_type") === "urn:ietf:params:oauth:grant-type:device_code") {
          return Response.json({ error: "authorization_pending" }, { status: 400 });
        }
      }
      if (url.pathname === "/oauth/token") {
        refreshes.push({ body: await request.text(), at: Date.now() });
        const issued = await (options.refresh ?? ((count) => `issued-token-${count}`))(refreshes.length);
        if (issued instanceof Response) return issued;
        return Response.json({
          access_token: issued,
          refresh_token: `${issued}-refresh`,
          expires_in: 3600,
          scope: "openid offline_access use:ai-gateway",
          token_type: "Bearer",
        });
      }
      if (url.pathname === "/v2/teams") {
        return Response.json({ teams: [{ id: FX_LOGIN_TEAM_ID, slug: "example-team", name: "Example Team" }] });
      }
      if (url.pathname === "/oauth/revoke") return Response.json({ revoked: true });
      return new Response("not found", { status: 404 });
    },
  });
  return {
    issuerUrl: `http://127.0.0.1:${server.port}`,
    refreshes,
    stop() {
      server.stop(true);
    },
  };
}

/// A gateway answer for a request whose bearer token it no longer accepts.
export function unauthorized(): Response {
  return Response.json({ error: { message: "Invalid token", type: "authentication_error" } }, { status: 401 });
}

export function bearer(headers: Headers): string {
  return (headers.get("authorization") ?? "").replace(/^Bearer /, "");
}
