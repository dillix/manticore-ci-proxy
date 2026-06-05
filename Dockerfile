# Pinned (verified newest 2.11.x patch) — keep in sync with prod
# manticore-docker on the yearly maintenance pass. Bump deliberately,
# never float.
FROM caddy:2.11.4-alpine

# CI-only config: plain HTTP basic_auth proxy in front of Manticore.
COPY Caddyfile /etc/caddy/Caddyfile

# Proxy listens on 8080 (see Caddyfile PORT note). EXPOSE is documentation
# only; the actual listen port is PROXY_LISTEN_PORT (default 8080).
EXPOSE 8080
