const { test } = require("node:test");
const assert = require("node:assert/strict");
const { serverOrigin } = require("./connection.cjs");
test("accept HTTPS and loopback tunnel origins", () => {
  assert.equal(
    serverOrigin("https://botdone.example.com/"),
    "https://botdone.example.com",
  );
  assert.equal(serverOrigin("http://127.0.0.1:3088"), "http://127.0.0.1:3088");
  assert.equal(serverOrigin("http://[::1]:3088"), "http://[::1]:3088");
});
test("reject cleartext remote hosts, credentials, paths and tokens", () => {
  for (const value of [
    "http://example.com",
    "https://user:secret@example.com",
    "https://example.com/api",
    "https://example.com/?token=x",
    "https://example.com/#token=x",
    "file:///tmp/page",
    "javascript:alert(1)",
  ])
    assert.throws(() => serverOrigin(value));
});
