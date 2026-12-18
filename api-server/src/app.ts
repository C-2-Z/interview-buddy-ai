/** Hono 服务入口：路由注册、中间件、CORS */
import { Hono } from "hono";
import { corsMiddleware } from "./config/cors.js";
import { bank } from "./modules/bank/bank.routes.js";
import { settings } from "./modules/settings/settings.routes.js";
import { skills } from "./modules/skills/skills.routes.js";
import { resumes } from "./modules/resumes/resumes.routes.js";
import { performanceRoutes } from "./modules/performance/performance.routes.js";
import { interviewAgentRoutes } from "./modules/interview-agent/interview-agent.routes.js";
import { agentReadinessRoutes } from "./modules/agent-readiness/agent-readiness.routes.js";
import { interviewLifecycleRoutes } from "./modules/interview-lifecycle/interview-lifecycle.routes.js";
import { agentMemoryRoutes } from "./modules/agent-memory/agent-memory.routes.js";
import { agentOrchestrationRoutes } from "./modules/agent-orchestration/agent-orchestration.routes.js";
import { sessions } from "./modules/sessions/sessions.routes.js";
import { createModuleLogger } from "./shared/logger/voice-logger.js";
import { knowledge } from "./modules/knowledge/knowledge.routes.js";
import { swaggerUI } from "@hono/swagger-ui";
import { profile } from "./modules/profile/profile.routes.js";
import { CURRENT_OPENAPI_DOC } from "./config/openapi-current.js";

const app = new Hono();
const appLogger = createModuleLogger("api-server");

/** 全局错误处理：记录错误详情并返回统一格式 */
app.onError((_error, c) => {
  appLogger.error(new Error("Unhandled request failure"), { method: c.req.method, route: c.req.routePath });
  return c.json({ error: "服务器内部错误" }, 500);
});

app.use("*", corsMiddleware);
// 请求 URL 可能携带登录回调参数，访问日志仅保留路由模板和状态。
app.use("/api/*", async (context, next) => {
  const start = Date.now();
  await next();
  appLogger.info("api_request", {
    method: context.req.method,
    route: context.req.routePath,
    status: context.res.status,
    elapsedMs: Date.now() - start,
  });
});

app.route("/api/bank", bank);
app.route("/api/settings", settings);
app.route("/api/profile", profile);
app.route("/api/skills", skills);
app.route("/api/resumes", resumes);
app.route("/api/performance", performanceRoutes);
app.route("/api/sessions", sessions);
app.route("/api/agent/readiness", agentReadinessRoutes);
app.route("/api/agent", interviewLifecycleRoutes);
app.route("/api/agent/memory", agentMemoryRoutes);
app.route("/api/agent", agentOrchestrationRoutes);
app.route("/api/agent", interviewAgentRoutes);
app.route("/api/knowledge", knowledge);

app.get("/api/health", (c) => c.json({ status: "ok" }));

/** OpenAPI 文档端点 */
app.get("/api/openapi.json", (c) => c.json(CURRENT_OPENAPI_DOC));
app.get("/api/docs", swaggerUI({ url: "/api/openapi.json" }));

export const port = Number(process.env.PORT) || 3001;
export default app;
