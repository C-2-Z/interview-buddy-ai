/** 服务启动入口：启动 HTTP 服务器 */
import "./preload.js";
import { serve } from "@hono/node-server";
import { serveStatic } from "@hono/node-server/serve-static";
import { fileURLToPath } from "node:url";
import app, { port } from "./app.js";
import { installVoiceWebSocket } from "./modules/voice/voice.websocket.js";
import { createModuleLogger } from "./shared/logger/voice-logger.js";

const logger = createModuleLogger("api-server");

// 单服务部署与独立 API 共享路由和升级处理器。只允许从 Web 客户端产物目录提供静态文件。
if (process.argv.includes("--web")) {
  const webRoot = new URL("../../dist/", import.meta.url);
  const { default: web } = await import(new URL("server/server.js", webRoot).href);
  app.all("/api/*", (context) => context.notFound());
  app.use("*", serveStatic({ root: fileURLToPath(new URL("client/", webRoot)) }));
  app.all("/assets/*", (context) => context.notFound());
  app.all("*", (context) => web.fetch(context.req.raw));
}

const server = serve({
  fetch: app.fetch,
  port,
});

installVoiceWebSocket(server);

logger.success("server_started", { port });
