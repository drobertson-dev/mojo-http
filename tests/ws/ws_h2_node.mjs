// WebSockets over HTTP/2 (RFC 8441) with Node's own HTTP/2 client, which
// is nghttp2 underneath: a production stack's extended CONNECT, settings
// and flow control against tests/ws/ws_server.mojo (the WebSocket frames
// are made here, masked). Run by scripts/ws-check.sh when node is on PATH.
//
//   node ws_h2_node.mjs PORT [--tls]

import crypto from "node:crypto";
import http2 from "node:http2";

const port = Number(process.argv[2]);
const tls = process.argv.includes("--tls");
const origin = `${tls ? "https" : "http"}://127.0.0.1:${port}`;
let failed = 0;

function check(cond, what) {
  console.log(`${cond ? "ok  " : "FAIL"} ${what}`);
  if (!cond) failed += 1;
}

function frame(op, payload, fin = true) {
  const data = Buffer.from(payload);
  const n = data.length;
  let head;
  if (n < 126) head = Buffer.from([(fin ? 0x80 : 0) | op, 0x80 | n]);
  else if (n < 65536) {
    head = Buffer.alloc(4);
    head[0] = (fin ? 0x80 : 0) | op;
    head[1] = 0x80 | 126;
    head.writeUInt16BE(n, 2);
  } else {
    head = Buffer.alloc(10);
    head[0] = (fin ? 0x80 : 0) | op;
    head[1] = 0x80 | 127;
    head.writeBigUInt64BE(BigInt(n), 2);
  }
  const mask = crypto.randomBytes(4);
  const out = Buffer.alloc(n);
  for (let i = 0; i < n; i++) out[i] = data[i] ^ mask[i & 3];
  return Buffer.concat([head, mask, out]);
}

// One WebSocket on an extended CONNECT stream: frames parsed as they come.
class Ws {
  constructor(client, path, headers = {}) {
    this.buf = Buffer.alloc(0);
    this.waiting = null;
    this.ended = false;
    this.stream = client.request({
      ":method": "CONNECT",
      ":protocol": "websocket",
      ":scheme": tls ? "https" : "http",
      ":path": path,
      ":authority": `example.test:${port}`,
      "sec-websocket-version": "13",
      ...headers,
    });
    this.response = new Promise((resolve, reject) => {
      this.stream.on("response", resolve);
      this.stream.on("error", reject);
    });
    this.stream.on("data", (d) => {
      this.buf = Buffer.concat([this.buf, d]);
      this.wake();
    });
    this.stream.on("end", () => {
      this.ended = true;
      this.wake();
    });
    this.stream.on("close", () => {
      this.ended = true;
      this.wake();
    });
  }

  wake() {
    if (this.waiting) {
      const w = this.waiting;
      this.waiting = null;
      w();
    }
  }

  take() {
    const b = this.buf;
    if (b.length < 2) return null;
    let n = b[1] & 0x7f;
    let h = 2;
    if (n === 126) {
      if (b.length < 4) return null;
      n = b.readUInt16BE(2);
      h = 4;
    } else if (n === 127) {
      if (b.length < 10) return null;
      n = Number(b.readBigUInt64BE(2));
      h = 10;
    }
    if (b.length < h + n) return null;
    const f = { fin: (b[0] & 0x80) !== 0, op: b[0] & 0x0f, masked: (b[1] & 0x80) !== 0, payload: b.subarray(h, h + n) };
    this.buf = b.subarray(h + n);
    return f;
  }

  async read(ms = 5000) {
    const deadline = Date.now() + ms;
    for (;;) {
      const f = this.take();
      if (f) return f;
      if (this.ended || Date.now() > deadline) return null;
      await new Promise((resolve) => {
        this.waiting = resolve;
        setTimeout(resolve, 100);
      });
    }
  }

  send(op, payload, fin = true) {
    this.stream.write(frame(op, payload, fin));
  }
}

async function main() {
  const client = http2.connect(origin, { rejectUnauthorized: false, servername: "example.test" });
  client.on("error", (e) => check(false, `connection error: ${e}`));
  const settings = await new Promise((resolve) => client.once("remoteSettings", resolve));
  check(settings.enableConnectProtocol === true, "the server's SETTINGS offer the extended CONNECT");

  const a = new Ws(client, "/echo");
  const b = new Ws(client, "/echo");
  const [ha, hb] = await Promise.all([a.response, b.response]);
  check(ha[":status"] === 200 && hb[":status"] === 200 && ha["content-length"] === undefined, "two WebSockets accepted: 200, no length");

  a.send(1, "hello from nghttp2");
  b.send(2, crypto.randomBytes(16));
  const big = crypto.randomBytes(60000);
  a.send(2, big);
  let f = await a.read();
  check(f && f.op === 1 && !f.masked && f.payload.toString() === "hello from nghttp2", "text echoed (unmasked)");
  f = await a.read();
  check(f && f.op === 2 && Buffer.compare(f.payload, big) === 0, "60 KB binary echoed, within the windows");
  f = await b.read();
  check(f && f.op === 2 && f.payload.length === 16, "the other WebSocket's message, on its own stream");

  a.send(1, "frag", false);
  a.send(9, "ping");
  a.send(0, "ment");
  f = await a.read();
  check(f && f.op === 10 && f.payload.toString() === "ping", "a ping between fragments answered");
  f = await a.read();
  check(f && f.op === 1 && f.payload.toString() === "fragment", "fragments joined");

  const get = client.request({ ":path": "/plain" });
  let body = "";
  get.setEncoding("utf8");
  get.on("data", (d) => (body += d));
  await new Promise((resolve) => get.on("end", resolve));
  check(body === "plain http", "an ordinary request between them");

  const bad = new Ws(client, "/echo", { "sec-websocket-version": "8" });
  const hbad = await bad.response;
  check(hbad[":status"] === 426 && hbad["sec-websocket-version"] === "13", "version 8 refused: 426 naming 13");

  const code = Buffer.alloc(2);
  code.writeUInt16BE(1000);
  a.send(8, code);
  f = await a.read();
  check(f && f.op === 8 && f.payload.readUInt16BE(0) === 1000, "the client's close echoed");
  a.stream.end();
  await a.read(3000);
  check(a.ended, "then the stream ends");
  b.send(8, code);
  await b.read();
  b.stream.end();
  client.close();
  process.exit(failed ? 1 : 0);
}

main().catch((e) => {
  console.log(`FAIL ${e && e.stack ? e.stack : e}`);
  process.exit(1);
});
