FROM node:24-alpine AS build
WORKDIR /app
COPY package.json package-lock.json tsconfig.json ./
RUN npm ci
COPY src ./src
COPY test ./test
RUN npx tsc -p tsconfig.json && npm prune --omit=dev

FROM node:24-alpine
WORKDIR /app
ENV NODE_ENV=production HOST=0.0.0.0 PORT=8111 DATA_DIR=/data EMACS_SOCKET=/run/emacs/server
COPY --from=build /app/node_modules ./node_modules
COPY --from=build /app/dist ./dist
COPY package.json ./
# docker-compose.yml runs this as the emacs-mcp uid so it can open the Emacs socket.
USER node
VOLUME /data
EXPOSE 8111
HEALTHCHECK --interval=60s --timeout=5s CMD wget -qO- http://127.0.0.1:8111/health || exit 1
CMD ["node", "dist/src/index.js"]
