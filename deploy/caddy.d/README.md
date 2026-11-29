# Extra Caddy Site Configurations (`deploy/caddy.d/`)

Place site blocks for other applications hosted on the same VPS (such as your main website or a chatbot) in `*.caddy` files inside this directory.

- Every `*.caddy` file here is **ignored by Git** (`.gitignore`) and **preserved across automated deploys** (`git reset --hard origin/main`).
- [`deploy/Caddyfile`](../Caddyfile) automatically imports all `*.caddy` files via `import /etc/caddy/sites/*.caddy`.
- Do **not** edit [`deploy/Caddyfile`](../Caddyfile) directly on the VPS, because automated deploys reset tracked files to `origin/main`.
- Do **not** redefine `{$SITE_ADDRESS::80}` (DailyMeals) inside files here, or Caddy will reject the duplicate site address.

## Example (`deploy/caddy.d/main-website.caddy`)

```caddyfile
yourdomain.com, www.yourdomain.com {
	encode gzip
	reverse_proxy website:80
}
```

## Validating and Reloading Caddy (Zero Downtime)

After creating or editing a `*.caddy` file on the VPS, validate and reload Caddy:

```bash
cd /opt/daily_meals
docker compose -f compose.production.yml exec caddy caddy validate --config /etc/caddy/Caddyfile
docker compose -f compose.production.yml exec caddy caddy reload --config /etc/caddy/Caddyfile
```
