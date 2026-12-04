function serverOrigin(value) {
  const url = new URL(value);
  const loopback = ["127.0.0.1", "localhost", "[::1]"].includes(url.hostname);
  if (
    url.username ||
    url.password ||
    url.search ||
    url.hash ||
    url.pathname !== "/" ||
    (url.protocol !== "https:" && !(url.protocol === "http:" && loopback))
  ) {
    throw new Error(
      "请填写 HTTPS 服务来源地址，或 SSH 隧道的本机 HTTP 地址，不包含路径或凭据。",
    );
  }
  return url.origin;
}
module.exports = { serverOrigin };
