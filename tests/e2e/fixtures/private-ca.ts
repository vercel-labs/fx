import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

/** A private CA in `dir` and a server certificate for `san` that it signs,
 * made with openssl. fx trusts the CA through `SSL_CERT_FILE`, so a test can
 * answer for a host name it never resolves. */
export function makePrivateCa(dir: string, san = "DNS:model.test") {
  const run = (args: string[]) => {
    const result = Bun.spawnSync(["openssl", ...args], { cwd: dir, stderr: "pipe" });
    if (result.exitCode !== 0) throw new Error(`openssl ${args[0]} failed: ${result.stderr.toString()}`);
  };
  writeFileSync(
    join(dir, "ca.cnf"),
    "[req]\ndistinguished_name=dn\nx509_extensions=v3_ca\n[dn]\n[v3_ca]\nbasicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n",
  );
  writeFileSync(join(dir, "san.cnf"), `subjectAltName=${san}\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature\nextendedKeyUsage=serverAuth\n`);
  run(["req", "-x509", "-sha256", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-pkeyopt", "ec_param_enc:named_curve", "-nodes", "-config", "ca.cnf", "-keyout", "ca.key", "-days", "2", "-subj", "/CN=fx e2e private CA", "-out", "ca.pem"]);
  run(["req", "-sha256", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-pkeyopt", "ec_param_enc:named_curve", "-nodes", "-config", "ca.cnf", "-keyout", "server.key", "-subj", "/CN=fx e2e server", "-out", "server.csr"]);
  run(["x509", "-req", "-sha256", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-CAcreateserial", "-days", "2", "-extfile", "san.cnf", "-out", "server.pem"]);
  return {
    caPath: join(dir, "ca.pem"),
    cert: readFileSync(join(dir, "server.pem"), "utf8"),
    key: readFileSync(join(dir, "server.key"), "utf8"),
  };
}
