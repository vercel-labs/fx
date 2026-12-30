// The fx login store as fx keeps it with FX_DISABLE_KEYCHAIN=1
// (src/core/auth/oauth_session.zig `LoginStore`): the index
// ~/.fx/logins.json, an entry per login key in ~/.fx/logins/<key>.json, which
// holds no secret, and the tokens in ~/.fx/credentials/<id>.json. An older fx
// saved one login in ~/.fx/auth.json, which stays the old fx's: a new fx
// reads and renews it in place and never moves it, and an entry whose
// credential is OLD_RECORD_CREDENTIAL takes its tokens from it. These helpers
// read the store, and change it the way another fx process does, each file
// replaced in one rename.
import { createHash } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";

/** One stored fx login: its entry's team and account with its credential's tokens. */
export type StoredFxLogin = {
  issuer: string;
  client_id: string;
  access_token: string;
  refresh_token: string;
  expires_at_ms: number;
  scope: string;
  token_type: string;
  team_id?: string;
  team_slug?: string;
  account_id?: string;
};

type Index = { version: 2; last: string | null; keys: string[] };

function fxDir(home: string): string {
  return join(home, ".fx");
}

function privateDir(path: string): void {
  mkdirSync(path, { recursive: true, mode: 0o700 });
  chmodSync(path, 0o700);
}

function writeFileAtomically(path: string, value: unknown): void {
  const staged = `${path}.staged`;
  writeFileSync(staged, JSON.stringify(value) + "\n", { mode: 0o600 });
  chmodSync(staged, 0o600);
  renameSync(staged, path);
}

function readJson(path: string): any | null {
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch {
    return null;
  }
}

function readIndex(home: string): Index | null {
  return readJson(join(fxDir(home), "logins.json"));
}

/** The key fx files `login` under: its team, after its account when it has one. */
export function fxLoginKey(login: Pick<StoredFxLogin, "team_id" | "team_slug" | "account_id">): string {
  const team = login.team_id ?? login.team_slug ?? "_";
  return login.account_id ? `${login.account_id}.${team}` : team;
}

function credentialIdFor(login: StoredFxLogin, key: string): string {
  if (login.account_id) return login.account_id;
  return `c${createHash("sha256").update(`${key}\0${login.refresh_token}`).digest("hex").slice(0, 16)}`;
}

function entryPath(home: string, key: string): string {
  return join(fxDir(home), "logins", `${key}.json`);
}

/** The credential id an entry names for the old one-login record, ~/.fx/auth.json. */
export const OLD_RECORD_CREDENTIAL = "_auth";

function credentialPath(home: string, id: string): string {
  if (id === OLD_RECORD_CREDENTIAL) return join(fxDir(home), "auth.json");
  return join(fxDir(home), "credentials", `${id}.json`);
}

/**
 * Saves `login` as a sign-in in another fx does: its credential, its entry,
 * and the index, which lists it and makes it the last key. Every other key's
 * login stays. Returns the key.
 */
export function signInKeyedFxLogin(home: string, login: StoredFxLogin): string {
  privateDir(fxDir(home));
  privateDir(join(fxDir(home), "logins"));
  privateDir(join(fxDir(home), "credentials"));
  const key = fxLoginKey(login);
  const credential = credentialIdFor(login, key);
  const { team_id: _teamId, team_slug: _teamSlug, ...tokens } = login;
  writeFileAtomically(credentialPath(home, credential), { version: 2, ...tokens });
  writeFileAtomically(entryPath(home, key), {
    version: 2,
    ...(login.team_id ? { team_id: login.team_id } : {}),
    ...(login.team_slug ? { team_slug: login.team_slug } : {}),
    ...(login.account_id ? { account_id: login.account_id } : {}),
    credential,
  });
  const index = readIndex(home) ?? { version: 2, last: null, keys: [] };
  if (!index.keys.includes(key)) index.keys.push(key);
  index.last = key;
  writeFileAtomically(join(fxDir(home), "logins.json"), index);
  return key;
}

/** The key the store chose last, or null when it lists none. */
export function lastFxLoginKey(home: string): string | null {
  return readIndex(home)?.last ?? null;
}

/** The credential file of `key`'s login, or of the last key's; null when there is none. */
export function fxLoginCredentialPath(home: string, key = lastFxLoginKey(home)): string | null {
  if (!key || !readIndex(home)?.keys.includes(key)) return null;
  const entry = readJson(entryPath(home, key));
  if (!entry || typeof entry.credential !== "string") return null;
  return credentialPath(home, entry.credential);
}

/**
 * The file that holds the tokens of the login fx reads now: the last key's
 * credential (the old record for an entry that names it), else the old
 * record, ~/.fx/auth.json, when there is one. Null when there is neither.
 */
export function fxLoginTokensPath(home: string): string | null {
  const keyed = fxLoginCredentialPath(home);
  if (keyed && existsSync(keyed)) return keyed;
  const old = join(fxDir(home), "auth.json");
  return existsSync(old) ? old : null;
}

/** `key`'s login, or the last key's, as fx reads it; null when the store holds none. */
export function storedKeyedFxLogin(home: string, key = lastFxLoginKey(home)): StoredFxLogin | null {
  if (!key) return null;
  const path = fxLoginCredentialPath(home, key);
  const entry = readJson(entryPath(home, key));
  const credential = path ? readJson(path) : null;
  if (!entry || !credential) return null;
  // The old record also holds old fx's own team, which the entry's replaces.
  const { version: _version, team_id: _teamId, team_slug: _teamSlug, ...tokens } = credential;
  return {
    ...tokens,
    ...(entry.team_id ? { team_id: entry.team_id } : {}),
    ...(entry.team_slug ? { team_slug: entry.team_slug } : {}),
    ...(entry.account_id ? { account_id: entry.account_id } : {}),
  };
}

/**
 * The login fx reads now: the last key's in the store, else the old record,
 * which a new fx reads in place. Null when there is neither.
 */
export function storedFxLogin(home: string): StoredFxLogin | null {
  return storedKeyedFxLogin(home) ?? oldFxRecord(home);
}

/** The old one-login record, ~/.fx/auth.json, as old fx reads it; null when there is none. */
export function oldFxRecord(home: string): StoredFxLogin | null {
  const old = readJson(join(fxDir(home), "auth.json"));
  if (!old) return null;
  const { version: _version, ...login } = old;
  return login;
}

/** Whether any fx login is stored: a key the index lists, or an old record. */
export function anyFxLoginStored(home: string): boolean {
  return existsSync(join(fxDir(home), "auth.json")) || (readIndex(home)?.keys.length ?? 0) > 0;
}

/**
 * Saves new tokens into `key`'s credential, or the last key's, as another fx
 * process's renewal of that login does. The entry and the index stay.
 */
export function renewKeyedFxLogin(
  home: string,
  change: Partial<Pick<StoredFxLogin, "access_token" | "refresh_token" | "expires_at_ms">>,
  key = lastFxLoginKey(home),
): void {
  const path = fxLoginCredentialPath(home, key);
  const credential = path ? readJson(path) : null;
  if (!path || !credential) throw new Error(`no stored fx login for key ${key}`);
  writeFileAtomically(path, { ...credential, ...change });
}

/** Removes `key`'s login, or the last key's, as a sign-out in another fx does. */
export function signOutKeyedFxLogin(home: string, key = lastFxLoginKey(home)): void {
  const index = readIndex(home);
  if (!key || !index) return;
  const path = fxLoginCredentialPath(home, key);
  index.keys = index.keys.filter((listed) => listed !== key);
  if (index.last === key) index.last = index.keys.at(-1) ?? null;
  writeFileAtomically(join(fxDir(home), "logins.json"), index);
  rmSync(entryPath(home, key), { force: true });
  const stillUsed = index.keys.some((listed) => fxLoginCredentialPath(home, listed) === path);
  if (path && !stillUsed) rmSync(path, { force: true });
}

/**
 * Every file that holds a saved fx login, by path under ~/.fx, with its
 * bytes: the old record, the index, each entry, and each credential. Lock
 * files hold no login and are left out.
 */
export function fxLoginStoreSnapshot(home: string): Record<string, string> {
  const files: Record<string, string> = {};
  const add = (relative: string) => {
    const path = join(fxDir(home), relative);
    if (existsSync(path)) files[relative] = readFileSync(path, "utf8");
  };
  add("auth.json");
  add("logins.json");
  for (const folder of ["logins", "credentials"]) {
    const path = join(fxDir(home), folder);
    if (!existsSync(path)) continue;
    for (const name of readdirSync(path).sort()) if (name.endsWith(".json")) add(join(folder, name));
  }
  return files;
}
