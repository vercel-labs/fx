// Generates a short-lived private CA and leaf certificate for offline
// `fake-tls` runs (`SSL_CERT_FILE` + `HTTPS_PROXY` CONNECT), reusing the
// shared private CA fixture so LibreSSL/OpenSSL flags stay in one place.
import { makePrivateCa } from "../fixtures/private-ca";

export interface PrivatePki {
  caPath: string;
  cert: string;
  key: string;
}

export function makeSandboxCa(
  dir: string,
  dnsNames: string[] = ["ai-gateway.vercel.sh", "*.vercel.sh", "model.test"],
): PrivatePki {
  const san = [...dnsNames.map((d) => `DNS:${d}`), "IP:127.0.0.1"].join(",");
  return makePrivateCa(dir, san);
}
