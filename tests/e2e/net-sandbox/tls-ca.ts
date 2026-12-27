// Generates a short-lived private CA and leaf certificate for offline
// `fake-tls` runs (`SSL_CERT_FILE` + `HTTPS_PROXY` CONNECT), matching the
// repository's existing openssl helper pattern in configured-providers.test.ts.
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

export interface PrivatePki {
  caPath: string;
  cert: string;
  key: string;
}

export function makeSandboxCa(
  dir: string,
  dnsNames: string[] = ["ai-gateway.vercel.sh", "*.vercel.sh", "model.test"],
): PrivatePki {
  const run = (args: string[]) => {
    const result = Bun.spawnSync(["openssl", ...args], {
      cwd: dir,
      stdout: "pipe",
      stderr: "pipe",
      timeout: 10_000,
    });
    if (result.exitCode !== 0) {
      throw new Error(`openssl ${args[0]} failed: ${result.stderr.toString("utf8")}`);
    }
  };
  const san = [...dnsNames.map((d) => `DNS:${d}`), "IP:127.0.0.1"].join(",");
  writeFileSync(
    join(dir, "san.cnf"),
    `subjectAltName=${san}\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature\nextendedKeyUsage=serverAuth\n`,
  );
  run([
    "req",
    "-x509",
    "-newkey",
    "ec",
    "-pkeyopt",
    "ec_paramgen_curve:P-256",
    "-nodes",
    "-keyout",
    "ca.key",
    "-days",
    "2",
    "-subj",
    "/CN=fx net-sandbox private CA",
    "-addext",
    "basicConstraints=critical,CA:TRUE",
    "-addext",
    "keyUsage=critical,keyCertSign,cRLSign",
    "-out",
    "ca.pem",
  ]);
  run([
    "req",
    "-newkey",
    "ec",
    "-pkeyopt",
    "ec_paramgen_curve:P-256",
    "-nodes",
    "-keyout",
    "server.key",
    "-subj",
    `/CN=${dnsNames[0] ?? "ai-gateway.vercel.sh"}`,
    "-out",
    "server.csr",
  ]);
  run([
    "x509",
    "-req",
    "-in",
    "server.csr",
    "-CA",
    "ca.pem",
    "-CAkey",
    "ca.key",
    "-CAcreateserial",
    "-days",
    "2",
    "-extfile",
    "san.cnf",
    "-out",
    "server.pem",
  ]);
  return {
    caPath: join(dir, "ca.pem"),
    cert: readFileSync(join(dir, "server.pem"), "utf8"),
    key: readFileSync(join(dir, "server.key"), "utf8"),
  };
}
