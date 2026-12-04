#!/usr/bin/env bash
# Sets up the Legion of Minds server on an InstaBox machine (Debian).
# deploy-instabox.ps1 runs it for you. By hand, on the box:
#   bash instabox.sh <bag-server binary | source .tar.gz> [sign-in keys env file]
# A source tarball (as packed by deploy-instabox.ps1) is built on the box.
# Idempotent: run again to upgrade; keeps the database, ADMIN_KEY and keys.
# InstaBox free machines pause after 30 idle minutes; a request to the
# published URL wakes them, and systemd brings the server back.
set -euo pipefail
BIN_SRC="$1"; OAUTH="${2:-}"
APP=/opt/legion; PORT=8080; SERVICE=legion-server
SUDO=""; [ "$(id -u)" -eq 0 ] || SUDO="sudo"
say() { echo "  $*"; }

if [[ "$BIN_SRC" == *.tar.gz ]]; then
  say "Building the server on the box (first time takes a few minutes)"
  command -v cc >/dev/null || { $SUDO env DEBIAN_FRONTEND=noninteractive apt-get update -qq; $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq build-essential pkg-config curl >/dev/null; }
  [ -x "$HOME/.cargo/bin/cargo" ] || curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal >/dev/null
  SRC="$HOME/legion-src"; rm -rf "$SRC"; mkdir -p "$SRC"; tar -xzf "$BIN_SRC" -C "$SRC"
  (cd "$SRC/backend" && "$HOME/.cargo/bin/cargo" build --release --locked -p bag-server)
  BIN_SRC="$SRC/backend/target/release/bag-server"
else
  file "$BIN_SRC" 2>/dev/null | grep -q "$(uname -m | sed 's/_/-/')" || say "Note: check that $BIN_SRC is built for $(uname -m)"
fi

if ! command -v psql >/dev/null; then
  say "Installing Postgres"
  $SUDO env DEBIAN_FRONTEND=noninteractive apt-get update -qq
  $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq postgresql openssl curl >/dev/null
fi
$SUDO systemctl enable --now postgresql >/dev/null 2>&1 || $SUDO service postgresql start

$SUDO mkdir -p "$APP"
$SUDO install -m 755 "$BIN_SRC" "$APP/bag-server.new"
[ -f "$APP/bag-server" ] && $SUDO cp "$APP/bag-server" "$APP/bag-server.prev"
$SUDO mv "$APP/bag-server.new" "$APP/bag-server"

ENV="$APP/server.env"
if [ ! -f "$ENV" ]; then
  DBPW=$(openssl rand -hex 16); ADMIN=$(openssl rand -hex 24)
  $SUDO -u postgres psql -qc "CREATE ROLE legion LOGIN PASSWORD '$DBPW'" 2>/dev/null || $SUDO -u postgres psql -qc "ALTER ROLE legion PASSWORD '$DBPW'"
  $SUDO -u postgres createdb -O legion legion 2>/dev/null || true
  $SUDO tee "$ENV" >/dev/null <<EOT
DATABASE_URL=postgres://legion:$DBPW@127.0.0.1/legion
BIND_ADDR=0.0.0.0:$PORT
ADMIN_KEY=$ADMIN
TRUST_PROXY=1
# Small test box: keep raids 7 days
KEEP_RAIDS_DAYS=7
EOT
  $SUDO chmod 600 "$ENV"
  say "New ADMIN_KEY: $ADMIN"
fi

# Public HTTPS URL for the port (InstaBox proxy; wakes the box when paused).
if command -v instabox-port >/dev/null; then
  URL=$(instabox-port publish $PORT --name 'Legion server' 2>&1 | grep -oE 'https://[^ ]+' | head -1 || true)
  [ -z "$URL" ] && URL=$(instabox-port ls 2>/dev/null | grep -oE "https://$PORT-[^ /]+" | head -1 || true)
else
  say "instabox-port not on this machine: publish port $PORT in the dashboard (machine > Ports)."
  URL="${PUBLIC_URL_OVERRIDE:-}"
fi
URL="${URL%/}"
if [ -n "$URL" ]; then
  $SUDO sed -i '/^PUBLIC_URL=/d' "$ENV"; echo "PUBLIC_URL=$URL" | $SUDO tee -a "$ENV" >/dev/null
fi
if [ -n "$OAUTH" ] && [ -f "$OAUTH" ]; then
  for k in GOOGLE_CLIENT_ID GOOGLE_CLIENT_SECRET DISCORD_CLIENT_ID DISCORD_CLIENT_SECRET DEV_LOGIN; do
    v=$(grep -E "^$k=" "$OAUTH" | tail -1 | cut -d= -f2- | tr -d '\r"' || true)
    [ -n "$v" ] || continue
    $SUDO sed -i "/^$k=/d" "$ENV"; echo "$k=$v" | $SUDO tee -a "$ENV" >/dev/null
  done
  rm -f "$OAUTH"
fi

# Launch page: with /tmp/legion-site.tar.gz (the repo's site/ folder), nginx
# answers on the published port, serves the page, and passes /v1, /admin and
# /health to the game server, which moves to 127.0.0.1:$APP_PORT.
SITE_TGZ=/tmp/legion-site.tar.gz
APP_PORT=9080
if [ -f "$SITE_TGZ" ] || [ -f /etc/nginx/sites-enabled/legion ]; then
  $SUDO sed -i "s|^BIND_ADDR=.*|BIND_ADDR=127.0.0.1:$APP_PORT|" "$ENV"
  WITH_NGINX=1
fi
if [ -f "$SITE_TGZ" ]; then
  command -v nginx >/dev/null || { $SUDO env DEBIAN_FRONTEND=noninteractive apt-get update -qq; $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nginx >/dev/null; }
  $SUDO rm -rf /var/www/legion.new; $SUDO mkdir -p /var/www/legion.new
  $SUDO tar -xzf "$SITE_TGZ" -C /var/www/legion.new --strip-components=1
  $SUDO rm -rf /var/www/legion.old; [ -d /var/www/legion ] && $SUDO mv /var/www/legion /var/www/legion.old
  $SUDO mv /var/www/legion.new /var/www/legion
  rm -f "$SITE_TGZ"
  $SUDO tee /etc/nginx/sites-available/legion >/dev/null <<EOT
server {
    listen $PORT default_server;
    root /var/www/legion;
    index index.html;
    client_max_body_size 48m;
    gzip on;
    gzip_types text/css application/javascript application/json image/svg+xml;
    location ~ ^/(v1/|admin|health) {
        proxy_pass http://127.0.0.1:$APP_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        # Keep the InstaBox proxy's header as is: the server reads the client
        # address from its last entry (TRUST_PROXY).
        proxy_set_header X-Forwarded-For \$http_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
        proxy_request_buffering off;
    }
    location /media/ { expires 7d; }
    location / { try_files \$uri \$uri/ =404; }
}
EOT
  $SUDO rm -f /etc/nginx/sites-enabled/default
  $SUDO ln -sf /etc/nginx/sites-available/legion /etc/nginx/sites-enabled/legion
  $SUDO nginx -t
fi

if pidof systemd >/dev/null 2>&1 || [ -d /run/systemd/system ]; then
  $SUDO tee /etc/systemd/system/$SERVICE.service >/dev/null <<EOT
[Unit]
Description=Legion of Minds server
After=network.target postgresql.service
[Service]
EnvironmentFile=$ENV
ExecStart=$APP/bag-server
Restart=always
RestartSec=3
Environment=RUST_LOG=info
[Install]
WantedBy=multi-user.target
EOT
  $SUDO systemctl daemon-reload
  $SUDO systemctl enable $SERVICE >/dev/null 2>&1
  $SUDO systemctl restart $SERVICE
else
  say "No systemd: starting with nohup"
  pkill -f "$APP/bag-server" || true
  ( set -a; . "$ENV"; set +a; nohup "$APP/bag-server" >"$APP/server.log" 2>&1 & )
fi
if [ -n "${WITH_NGINX:-}" ]; then
  $SUDO systemctl enable nginx >/dev/null 2>&1 || true
  $SUDO systemctl restart nginx 2>/dev/null || $SUDO nginx -s reload 2>/dev/null || $SUDO nginx
fi
sleep 3
curl -fsS "http://127.0.0.1:$PORT/health" && echo "  <- local health OK"
[ -n "${WITH_NGINX:-}" ] && curl -fsS -o /dev/null "http://127.0.0.1:$PORT/" && echo "  <- launch page OK"
[ -n "$URL" ] && { curl -fsS "$URL/health" && echo "  <- public health OK"; curl -fsS "$URL/v1/auth/providers"; echo; }
echo "PUBLIC_URL=$URL"
