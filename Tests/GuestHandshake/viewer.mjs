// One transcript, also read by GuestHandshakeTests.swift. Run the shipped viewer with
// a fixed guest key and an in-memory socket. Neither a browser nor the network is needed.
import assert from "node:assert/strict";
import { createECDH, webcrypto } from "node:crypto";
import { readFileSync } from "node:fs";
import { runInNewContext } from "node:vm";

const vector = JSON.parse(readFileSync(new URL("guest-v1.json", import.meta.url)));
const viewer = readFileSync(new URL("../../GuestRelay/public/viewer.js", import.meta.url), "utf8");
const secret = Buffer.from(Array.from({ length: 32 }, (_, i) => i));
const guest = createECDH("prime256v1");
guest.setPrivateKey(Buffer.of(2));
const point = guest.getPublicKey();
const d = Buffer.alloc(32);
d[31] = 2;
const subtle = webcrypto.subtle;
const curve = { name: "ECDH", namedCurve: "P-256" };
const pair = {
  privateKey: await subtle.importKey("jwk", {
    kty: "EC", crv: "P-256", d: d.toString("base64url"),
    x: point.subarray(1, 33).toString("base64url"), y: point.subarray(33).toString("base64url")
  }, curve, false, ["deriveBits"]),
  publicKey: await subtle.importKey("raw", point, curve, true, [])
};
const crypto = { subtle: new Proxy(subtle, {
  get(target, name) {
    return name === "generateKey" ? async () => pair : target[name].bind(target);
  }
}) };

const elements = new Map();
function element(id) {
  if (!elements.has(id)) elements.set(id, {
    getContext: () => ({ clearRect() {} }), classList: { toggle() {} },
    addEventListener() {}, setAttribute() {}
  });
  return elements.get(id);
}

const writes = [];
await new Promise((resolve, reject) => {
  class Socket {
    constructor() { queueMicrotask(() => this.onopen()); }
    receive(value) { this.onmessage({ data: Uint8Array.from(Buffer.from(value, "base64")).buffer }); }
    send(data) {
      writes.push(typeof data === "string" ? data : Buffer.from(data).toString("base64"));
      if (writes.length === 1) this.receive(vector.host);
      else if (writes.length === 2) {
        this.receive(vector.ready);
        this.receive(vector.ping);
      } else resolve();
    }
    close() { reject(new Error("Browser rejected the guest transcript")); }
  }
  runInNewContext(viewer, {
    crypto, WebSocket: Socket, TextEncoder, ArrayBuffer, AbortController, performance,
    Uint8Array, atob, btoa, setTimeout, clearTimeout, createImageBitmap() {},
    document: { getElementById: element, addEventListener() {} },
    history: { replaceState() {} }, window: { addEventListener() {} },
    location: { protocol: "https:", host: "example.test", hash: "#v1." + secret.toString("base64url") }
  });
});
const code = element("digits").textContent;
const mode = element("mode").textContent;
element("leave").onclick();
assert.deepEqual(writes, [vector.room, vector.response, vector.reply]);
assert.equal(code.replace(" ", ""), vector.code);
assert.equal(mode, "View Only");
