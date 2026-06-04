# Pinned (verified newest 2.11.x patch) — keep in sync with prod
# manticore-docker on the yearly maintenance pass. Bump deliberately,
# never float.
FROM caddy:2.11.4-alpine

# CI-only config: plain HTTP basic_auth proxy in front of Manticore.
COPY Caddyfile /etc/caddy/Caddyfile

EXPOSE 9308
