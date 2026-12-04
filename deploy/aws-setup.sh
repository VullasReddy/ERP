#!/usr/bin/env bash
# One-command setup for the SIMATS ERP on an AWS EC2 Ubuntu server.
#
# Usage (run inside the cloned repo folder on the server):
#   bash deploy/aws-setup.sh                      # site on http://<server-ip>
#   bash deploy/aws-setup.sh erp.example.com      # site on https://erp.example.com (domain must already point to this server)
#
# Safe to run again: it keeps an existing .env and just rebuilds and restarts.
set -euo pipefail

DOMAIN="${1:-}"
APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$APP_DIR"

echo "==> 0/6 Checking the project is ready for a server"
# Makes copies of this project (other GitHub repos) work on AWS too:
# login over plain http before HTTPS, uploaded files served in production,
# and the app port kept private behind Nginx.
python3 - <<'PYEOF'
import re, pathlib
s = pathlib.Path("config/settings.py"); t = s.read_text()
t2 = t.replace("SESSION_COOKIE_SECURE = True", 'SESSION_COOKIE_SECURE = env_bool("DJANGO_SECURE_COOKIES", True)')
t2 = t2.replace("CSRF_COOKIE_SECURE = True", 'CSRF_COOKIE_SECURE = env_bool("DJANGO_SECURE_COOKIES", True)')
if t2 != t: s.write_text(t2); print("    patched config/settings.py")
u = pathlib.Path("config/urls.py"); t = u.read_text()
if "django.views.static import serve" not in t:
    t = t.replace("from django.urls import include, path", "from django.urls import include, path, re_path\nfrom django.views.static import serve", 1)
    t = t.replace("    urlpatterns += static(settings.MEDIA_URL, document_root=settings.MEDIA_ROOT)",
        "    urlpatterns += static(settings.MEDIA_URL, document_root=settings.MEDIA_ROOT)\nelse:\n"
        "    urlpatterns += [re_path(r\"^media/(?P<path>.*)$\", serve, {\"document_root\": settings.MEDIA_ROOT})]", 1)
    u.write_text(t); print("    patched config/urls.py")
c = pathlib.Path("docker-compose.yml"); t = c.read_text()
t2 = t.replace('ports: ["8000:8000"]', 'ports: ["127.0.0.1:8000:8000"]')
if t2 != t: c.write_text(t2); print("    patched docker-compose.yml")
PYEOF

echo "==> 1/6 Installing Docker, Nginx and Certbot"
if command -v apt-get >/dev/null 2>&1; then
  # Ubuntu / Debian
  NGINX_CONF=/etc/nginx/sites-available/simats
  sudo apt-get update -y
  sudo apt-get install -y docker.io docker-compose-v2 nginx certbot python3-certbot-nginx openssl curl git
else
  # Amazon Linux 2023 (dnf)
  NGINX_CONF=/etc/nginx/conf.d/simats.conf
  sudo dnf install -y docker nginx openssl git python3-pip augeas-libs
  if ! sudo docker compose version >/dev/null 2>&1; then
    sudo mkdir -p /usr/local/lib/docker/cli-plugins
    sudo curl -sSL "https://github.com/docker/compose/releases/latest/download/docker-compose-linux-$(uname -m)" \
      -o /usr/local/lib/docker/cli-plugins/docker-compose
    sudo chmod +x /usr/local/lib/docker/cli-plugins/docker-compose
  fi
  # docker compose build needs a recent buildx plugin
  if ! sudo docker buildx version 2>/dev/null | grep -qE 'v0\.(1[7-9]|[2-9][0-9])|v[1-9]'; then
    BX="$(curl -s https://api.github.com/repos/docker/buildx/releases/latest | grep -m1 '"tag_name"' | cut -d'"' -f4)"
    ARCH="$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/')"
    sudo mkdir -p /usr/local/lib/docker/cli-plugins
    sudo curl -sSL "https://github.com/docker/buildx/releases/download/${BX}/buildx-${BX}.linux-${ARCH}" \
      -o /usr/local/lib/docker/cli-plugins/docker-buildx
    sudo chmod +x /usr/local/lib/docker/cli-plugins/docker-buildx
  fi
  if ! command -v certbot >/dev/null 2>&1; then
    sudo python3 -m venv /opt/certbot
    sudo /opt/certbot/bin/pip install -q --upgrade pip certbot certbot-nginx
    sudo ln -sf /opt/certbot/bin/certbot /usr/bin/certbot
  fi
  sudo systemctl enable --now nginx
fi
sudo systemctl enable --now docker

echo "==> 2/6 Adding 2 GB swap (helps small servers build the app)"
if ! swapon --show | grep -q /swapfile; then
  sudo fallocate -l 2G /swapfile && sudo chmod 600 /swapfile
  sudo mkswap /swapfile && sudo swapon /swapfile
  echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
fi

echo "==> 3/6 Creating .env (passwords are generated automatically)"
PUBLIC_IP="$(curl -s http://checkip.amazonaws.com || true)"
if [ ! -f .env ]; then
  SECRET="$(openssl rand -base64 64 | tr -d '\n/+=' | cut -c1-64)"
  DBPASS="$(openssl rand -hex 16)"
  HOSTS="${PUBLIC_IP},localhost,127.0.0.1"
  ORIGINS="http://${PUBLIC_IP}"
  if [ -n "$DOMAIN" ]; then HOSTS="${DOMAIN},${HOSTS}"; ORIGINS="https://${DOMAIN},${ORIGINS}"; fi
  cat > .env <<EOF
DJANGO_SECRET_KEY=${SECRET}
DJANGO_DEBUG=False
DJANGO_ALLOWED_HOSTS=${HOSTS}
DJANGO_CSRF_TRUSTED_ORIGINS=${ORIGINS}
# Nginx handles the http->https redirect
DJANGO_SECURE_SSL_REDIRECT=False
# Becomes True automatically once HTTPS is set up
DJANGO_SECURE_COOKIES=False

DB_ENGINE=postgres
DB_NAME=college_cms
DB_USER=postgres
DB_PASSWORD=${DBPASS}
DB_HOST=db
DB_PORT=5432

EMAIL_HOST=
EMAIL_PORT=587
EMAIL_HOST_USER=
EMAIL_HOST_PASSWORD=
EMAIL_USE_TLS=True
DEFAULT_FROM_EMAIL=SIMATS <noreply@localhost>

RAZORPAY_KEY_ID=
RAZORPAY_KEY_SECRET=

ATTENDANCE_THRESHOLD=75
QR_ATTENDANCE_MINUTES=10
EOF
  chmod 600 .env
  echo "    .env created."
else
  echo "    .env already exists - keeping it."
fi

echo "==> 4/6 Building and starting the app + PostgreSQL (takes 3-5 minutes the first time)"
sudo docker compose up -d --build
echo "    Waiting for the app to start..."
for i in $(seq 1 60); do
  if curl -s -o /dev/null http://127.0.0.1:8000/; then break; fi
  sleep 3
done

echo "==> 5/6 Configuring Nginx"
SERVER_NAME="${DOMAIN:-_}"
sudo tee "$NGINX_CONF" >/dev/null <<EOF
server {
    listen 80 default_server;
    server_name ${SERVER_NAME};
    client_max_body_size 10M;

    location / {
        proxy_pass http://127.0.0.1:8000;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 120s;
    }
}
EOF
if [ -d /etc/nginx/sites-enabled ]; then
  sudo ln -sf /etc/nginx/sites-available/simats /etc/nginx/sites-enabled/simats
  sudo rm -f /etc/nginx/sites-enabled/default
else
  # Amazon Linux: drop the built-in default server so ours answers on port 80
  sudo sed -i '/^    server {/,/^    }/d' /etc/nginx/nginx.conf
fi
sudo nginx -t && sudo systemctl reload nginx

echo "==> 6/6 HTTPS"
if [ -n "$DOMAIN" ]; then
  if sudo certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos --register-unsafely-without-email --redirect; then
    sed -i 's/^DJANGO_SECURE_COOKIES=.*/DJANGO_SECURE_COOKIES=True/' .env
    grep -q "https://${DOMAIN}" .env || sed -i "s#^DJANGO_CSRF_TRUSTED_ORIGINS=#DJANGO_CSRF_TRUSTED_ORIGINS=https://${DOMAIN},#" .env
    grep -q "^DJANGO_ALLOWED_HOSTS=.*${DOMAIN}" .env || sed -i "s#^DJANGO_ALLOWED_HOSTS=#DJANGO_ALLOWED_HOSTS=${DOMAIN},#" .env
    sudo docker compose up -d
    echo "    HTTPS is on."
  else
    echo "    !! HTTPS failed. Check that ${DOMAIN} points to ${PUBLIC_IP}, then run this script again."
  fi
else
  echo "    Skipped (no domain given). Run again later with your domain to add HTTPS."
fi

echo
echo "============================================================"
if [ -n "$DOMAIN" ]; then echo " Website : https://${DOMAIN}"; else echo " Website : http://${PUBLIC_IP}"; fi
echo " Portal  : /portal/      Admin : /django-admin/      API : /api/"
echo
echo " Next (one time):"
echo "   Create your admin login:  sudo docker compose exec web python manage.py createsuperuser"
echo "   Optional demo data:       sudo docker compose exec web python manage.py seed_demo"
echo
echo " Update after a GitHub push:  git checkout -- . && git pull && bash deploy/aws-setup.sh"
echo "============================================================"
