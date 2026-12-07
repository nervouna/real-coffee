import assert from "node:assert/strict";
import test from "node:test";
import { VaultwardenHttpClient } from "../src/vault/httpClient.ts";

test("VaultwardenHttpClient calls the default fetch without the client as receiver", async () => {
  const original = Object.getOwnPropertyDescriptor(globalThis, "fetch");
  const urls: string[] = [];
  const strictFetch = function (this: unknown, input: RequestInfo | URL): Promise<Response> {
    if (this !== globalThis && this !== undefined) {
      throw new TypeError("Illegal invocation");
    }
    urls.push(String(input));
    return Promise.resolve(
      new Response(JSON.stringify({ kdf: 0, kdfIterations: 600000 }), { status: 200 }),
    );
  };
  Object.defineProperty(globalThis, "fetch", {
    value: strictFetch,
    configurable: true,
    writable: true,
  });
  try {
    const client = new VaultwardenHttpClient("https://vault.example.com");
    const kdf = await client.prelogin("alice@example.com");
    assert.equal(urls.length, 1);
    assert.match(urls[0] ?? "", /\/identity\/accounts\/prelogin$/);
    assert.equal(kdf.type, "pbkdf2");
  } finally {
    if (original) {
      Object.defineProperty(globalThis, "fetch", original);
    }
  }
});
