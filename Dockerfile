# 同源部署 Web SSR、API 与语音升级入口，构建阶段仅接收客户端公开配置。
FROM node:22-bookworm-slim AS build
WORKDIR /app
COPY package*.json ./
COPY api-server/package*.json ./api-server/
RUN npm ci --no-audit --no-fund && npm --prefix api-server ci --no-audit --no-fund
COPY . .
ARG VITE_SUPABASE_URL
ARG VITE_SUPABASE_PUBLISHABLE_KEY
ENV VITE_API_URL=""
RUN test -n "$VITE_SUPABASE_URL" && test -n "$VITE_SUPABASE_PUBLISHABLE_KEY"
RUN npm run build:release
RUN npm prune --omit=dev --no-audit --no-fund && npm --prefix api-server prune --omit=dev --no-audit --no-fund

FROM node:22-bookworm-slim
WORKDIR /app
ENV NODE_ENV=production
COPY --from=build /app/package.json ./
COPY --from=build /app/node_modules ./node_modules
COPY --from=build /app/dist ./dist
COPY --from=build /app/api-server/package.json /app/api-server/supabase-root-2021.crt ./api-server/
COPY --from=build /app/api-server/node_modules ./api-server/node_modules
COPY --from=build /app/api-server/dist ./api-server/dist
USER node
CMD ["node", "api-server/dist/serve.js", "--web"]
