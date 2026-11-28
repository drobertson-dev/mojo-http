// Swagger UI's OAuth2 redirect page, as an Api serves it
// (/docs/oauth2-redirect; mojo_http/api/schema.mojo, oauth2_redirect_page),
// run in Node with a fake window through each of its paths: an
// authorization code by query, with the state matching or not; the
// provider's error; a token by hash (the implicit flow); and no opener.
//
//   node tests/api/redirect_check.mjs http://127.0.0.1:8000
import vm from "node:vm";

const base = process.argv[2];
const res = await fetch(base + "/docs/oauth2-redirect");
const html = await res.text();
let failed = 0;
function check(name, ok, detail = "") {
  console.log(`${ok ? "ok  " : "FAIL"} ${name}${ok ? "" : " " + detail}`);
  if (!ok) failed += 1;
}
check("served as HTML", res.status === 200 && (res.headers.get("content-type") || "").startsWith("text/html"),
  `${res.status} ${res.headers.get("content-type")}`);
const m = html.match(/<script>([\s\S]*?)<\/script>/);
check("has its script", m !== null);
const script = m ? m[1] : "";

function run({ search = "", hash = "", flow = "authorizationCode", state = "s1", opener = true }) {
  const calls = { callback: [], errCb: [], closed: false, text: null };
  const auth = { name: "Code", schema: { get: (k) => (k === "flow" ? flow : undefined) } };
  const oauth2 = {
    auth, state, redirectUrl: "http://h/docs/oauth2-redirect",
    callback: (x) => calls.callback.push(x), errCb: (x) => calls.errCb.push(x),
  };
  const window = {
    location: { search, hash },
    opener: opener ? { swaggerUIRedirectOauth2: oauth2 } : null,
    close: () => { calls.closed = true; },
  };
  const document = { body: { set textContent(v) { calls.text = v; } } };
  vm.runInNewContext(script, { window, document, URLSearchParams });
  return { calls, oauth2 };
}

{
  const { calls, oauth2 } = run({ search: "?code=abc&state=s1" });
  check("a code, the state matching", calls.callback.length === 1 && oauth2.auth.code === "abc" &&
    calls.errCb.length === 0 && calls.closed && !("state" in oauth2), JSON.stringify(calls));
}
{
  const { calls, oauth2 } = run({ search: "?code=abc&state=other" });
  check("a code, the state not matching: warned, still passed on",
    calls.errCb.length === 1 && calls.errCb[0].level === "warning" && calls.callback.length === 1 &&
    oauth2.auth.code === "abc", JSON.stringify(calls));
}
{
  const { calls } = run({ search: "?error=access_denied&error_description=No%20thanks&state=s1" });
  check("the provider's error",
    calls.callback.length === 0 && calls.errCb.length === 1 && calls.errCb[0].level === "error" &&
    calls.errCb[0].message.includes("[access_denied]: No thanks") && calls.closed, JSON.stringify(calls));
}
{
  const { calls } = run({ search: "?state=s1" });
  check("no code and no error", calls.callback.length === 0 && calls.errCb.length === 1 &&
    calls.errCb[0].level === "error", JSON.stringify(calls));
}
{
  const { calls } = run({ hash: "#access_token=t1&token_type=bearer&state=s1", flow: "implicit" });
  check("a token by hash (implicit)", calls.callback.length === 1 && calls.callback[0].token.access_token === "t1" &&
    calls.callback[0].isValid === true && calls.closed, JSON.stringify(calls));
}
{
  const { calls } = run({ hash: "#access_token=t1&state=nope", flow: "implicit" });
  check("a token by hash, the state not matching", calls.callback.length === 1 && calls.callback[0].isValid === false,
    JSON.stringify(calls));
}
{
  const { calls } = run({ opener: false });
  check("no opener", calls.text === "No OAuth2 authorization is in progress." && !calls.closed &&
    calls.callback.length === 0, JSON.stringify(calls));
}
console.log(`${7 + 2 - failed}/${7 + 2} checks passed`);
process.exit(failed ? 1 : 0);
