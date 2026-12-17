/** 以合成公开配置验证单进程 Web、API、静态资源和语音升级，不连接数据库。 */
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { createServer } from "node:net";
import { setTimeout as wait } from "node:timers/promises";

const probe = createServer();
probe.listen(0, "127.0.0.1");
await once(probe, "listening");
const { port } = probe.address();
probe.close();
await once(probe, "close");
const base = "http://127.0.0.1:" + port;
const child = spawn(process.execPath, ["api-server/dist/serve.js", "--web"], {
  windowsHide: true,
  env: {
    NODE_ENV: "production",
    PORT: String(port),
    SUPABASE_URL: "https://example.invalid",
    SUPABASE_PUBLISHABLE_KEY: "sb_publishable_smoke_test",
    DATABASE_URL: "",
    CORS_ALLOWED_ORIGINS: base,
  },
  stdio: "inherit",
});
try {
  for (let retry = 0; retry < 60; retry++) {
    if (child.exitCode !== null) throw new Error("启动失败");
    if (await fetch(base + "/api/health").then((r) => r.ok).catch(() => false)) break;
    await wait(250);
  }
  const home = await fetch(base);
  assert.equal(home.status, 200);
  const asset = (await home.text()).match(/\/assets\/[\w.-]+\.js/)?.[0];
  assert.ok(asset);
  for (const [route, status] of [
    [asset, 200], ["/auth", 200], ["/api/health", 200],
    ["/api/agent/readiness", 401], ["/api/missing", 404], ["/assets/missing.js", 404],
  ]) {
    const response = await fetch(base + route, { signal: AbortSignal.timeout(5000) });
    assert.equal(response.status, status, route);
    await response.body?.cancel();
  }
  const preflight = await fetch(base + "/api/agent/readiness", {
    method: "OPTIONS", headers: { Origin: base, "Access-Control-Request-Method": "GET" },
  });
  assert.equal(preflight.headers.get("Access-Control-Allow-Origin"), base);
  const socket = new WebSocket(base.replace("http:", "ws:") + "/api/voice/ws");
  const [close] = await once(socket, "close", { signal: AbortSignal.timeout(5000) });
  assert.equal(close.code, 1008);
} finally {
  child.kill();
}
