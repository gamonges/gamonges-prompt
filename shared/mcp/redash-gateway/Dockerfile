# redash-mcp-server（stdio）を supergateway で Streamable HTTP（stateless）にくるむ常駐用イメージ。
# 起動は同じディレクトリの start.sh（手順は README の「Redash の MCP の常駐（手動）」）。
#
# 元イメージの前提: Node.js 20 以上（supergateway 4.x の要件）で、アプリが /app/dist/index.js にある。
# 元イメージは別 repo で `docker build -t redash-mcp-server .` して作る。
ARG BASE_IMAGE=redash-mcp-server
FROM ${BASE_IMAGE}

# 版は固定する。3.x の stateless は POST ごとに子プロセス（node /app/dist/index.js）を立てて後始末せず、
# 稼働 11 分で 81 個残った（2026-12-01 の実測）。4.2.2 は POST 10 回の後に 0 個。
RUN npm install -g supergateway@4.2.2 && npm cache clean --force

EXPOSE 8000

# 元イメージの docker-entrypoint.sh を外し、supergateway を PID 1 にする。
# キー（REDASH_URL・REDASH_API_KEY）はイメージに焼かず、実行時に -e で渡す。
ENTRYPOINT []
CMD ["supergateway", "--stdio", "node /app/dist/index.js", "--outputTransport", "streamableHttp", "--port", "8000", "--streamableHttpPath", "/mcp", "--healthEndpoint", "/healthz"]
