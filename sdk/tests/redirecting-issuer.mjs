// Two loopback origins for the redirect tests of requests that carry a
// credential or a sign-in secret. The issuer answers every request with a 307
// to the second origin, which keeps the method and body, and the second origin
// records each request that reaches it. A redirect followed would send the
// secret there, so `reached` must stay empty.
import { createServer } from "node:http";

/**
 * A browser's answer to a redirect under `redirect: "manual"`: an opaque
 * redirect, status 0, with no headers or body. No Response can be built so.
 */
export const opaqueRedirect = async () => ({
  type: "opaqueredirect",
  status: 0,
  ok: false,
  redirected: false,
  headers: new Headers(),
  body: null,
  arrayBuffer: async () => new ArrayBuffer(0),
});

const listen = (server) => new Promise((resolve) => server.listen(0, "127.0.0.1", () => resolve(server.address().port)));

/**
 * `answer` is the JSON the second origin returns, as a real token endpoint
 * would, or with another `contentType`, the text it returns, with `status`.
 * `redirectBody`, when set, is JSON the 307 itself carries, such as an OAuth
 * error that must not be read as the issuer's answer.
 */
export async function redirectingIssuer(answer, contentType = "application/json", status = 200, { redirectBody } = {}) {
  const reached = [];
  const redirected = [];
  const target = createServer((request, response) => {
    let body = "";
    request.setEncoding("utf8");
    request.on("data", (chunk) => { body += chunk; });
    request.on("end", () => {
      reached.push({ method: request.method, path: request.url, body });
      response.writeHead(status, { "content-type": contentType });
      response.end(contentType === "application/json" ? JSON.stringify(answer) : answer);
    });
  });
  const targetOrigin = `http://127.0.0.1:${await listen(target)}`;
  const issuer = createServer((request, response) => {
    request.resume();
    redirected.push({ method: request.method, path: request.url });
    if (redirectBody === undefined) {
      response.writeHead(307, { location: `${targetOrigin}${request.url}` });
      response.end();
      return;
    }
    response.writeHead(307, { location: `${targetOrigin}${request.url}`, "content-type": "application/json" });
    response.end(JSON.stringify(redirectBody));
  });
  const issuerOrigin = `http://127.0.0.1:${await listen(issuer)}`;
  return {
    reached,
    /** Each request the issuer answered with its 307. */
    redirected,
    /** Sends a request meant for `url` to the issuer, on the same path, with the request's own options. */
    send: (url, init) => globalThis.fetch(`${issuerOrigin}${new URL(String(url)).pathname}`, init),
    /**
     * As `send`, but like a host `fetch` that drops `redirect: "manual"`: it
     * follows the 307, so the target hears the request and answers 200.
     */
    follow: (url, init) => globalThis.fetch(`${issuerOrigin}${new URL(String(url)).pathname}`, { ...init, redirect: "follow" }),
    close: () => Promise.all([issuer, target].map((server) => new Promise((resolve) => {
      server.closeAllConnections();
      server.close(resolve);
    }))),
  };
}
