import { existsSync, readFileSync } from "node:fs";
import http from "node:http";
import https from "node:https";

const [certPath, keyPath, target, port] = process.argv.slice(2);
if (!certPath || !keyPath || !target || !port) {
  process.stderr.write("usage: tls-proxy.mjs <cert.pem> <key.pem> <http-target-url> <port>\n");
  process.exit(2);
}

const upstream = new URL(target);
if (upstream.protocol !== "http:" || upstream.hostname !== "127.0.0.1") {
  process.stderr.write("tls-proxy.mjs: the target must be http://127.0.0.1:<port>\n");
  process.exit(2);
}

const server = https.createServer(
  { cert: readFileSync(certPath), key: readFileSync(keyPath) },
  (request, response) => {
    const forwarded = http.request(
      {
        hostname: upstream.hostname,
        port: upstream.port,
        method: request.method,
        path: request.url,
        headers: { ...request.headers, host: upstream.host },
      },
      (reply) => {
        response.writeHead(reply.statusCode ?? 502, reply.headers);
        reply.pipe(response);
      },
    );
    forwarded.on("error", () => {
      if (!response.headersSent) {
        response.writeHead(502);
      }
      response.end();
    });
    request.pipe(forwarded);
  },
);

const stop = () => server.close(() => process.exit(0));
process.on("SIGTERM", stop);
process.on("SIGINT", stop);

if (process.env.RC_VW_BACKEND === "docker") {
  const parent = process.ppid;
  setInterval(() => {
    if (process.ppid !== parent || !existsSync(certPath)) {
      server.closeAllConnections();
      stop();
    }
  }, 500).unref();
}

server.listen(Number(port), "127.0.0.1");
