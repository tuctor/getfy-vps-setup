#!/usr/bin/env bash
# Instalação do Getfy (checkout próprio) em pay.evuel.com — VPS Hostinger, Ubuntu 24.04.
# Pode rodar de novo sem problema: cada etapa pula o que já foi feito.
set -euo pipefail

DOMAIN="pay.evuel.com"
REPO="git@github.com:tuctor/getfy-checkout.git"
DIR="/opt/getfy"
PATCH="getfy-upsell-1clique-e-mcp.patch"
COMPOSE="docker compose -f docker-compose.caddy.yml --env-file .docker/stack.env"
export DEBIAN_FRONTEND=noninteractive

step() { echo; echo "=================== $* ==================="; }

if [ "$(id -u)" -ne 0 ]; then echo "Rode como root."; exit 1; fi

step "1/7 Atualizando o sistema e ligando o firewall"
apt-get update -y -q
apt-get upgrade -y -q
apt-get install -y -q git curl ufw fail2ban unattended-upgrades
echo 'unattended-upgrades unattended-upgrades/enable_auto_updates boolean true' | debconf-set-selections
dpkg-reconfigure -f noninteractive unattended-upgrades
systemctl enable --now fail2ban >/dev/null 2>&1 || true
ufw allow OpenSSH >/dev/null
ufw allow 80/tcp >/dev/null
ufw allow 443/tcp >/dev/null
ufw --force enable

step "2/7 Chave de acesso ao repositório privado no GitHub"
mkdir -p /root/.ssh && chmod 700 /root/.ssh
[ -f /root/.ssh/getfy_deploy ] || ssh-keygen -q -t ed25519 -N "" -C "getfy-vps-pay.evuel.com" -f /root/.ssh/getfy_deploy
if ! grep -q getfy_deploy /root/.ssh/config 2>/dev/null; then
  printf 'Host github.com\n  IdentityFile /root/.ssh/getfy_deploy\n  IdentitiesOnly yes\n' >> /root/.ssh/config
fi
chmod 600 /root/.ssh/config
ssh-keyscan -t ed25519 github.com >> /root/.ssh/known_hosts 2>/dev/null
sort -u -o /root/.ssh/known_hosts /root/.ssh/known_hosts
until git ls-remote "$REPO" >/dev/null 2>&1; do
  echo
  echo ">>> COPIE A LINHA ABAIXO (começa com ssh-ed25519) E COLE NO CHAT DO CLAUDE:"
  echo
  cat /root/.ssh/getfy_deploy.pub
  echo
  read -rp ">>> Quando o Claude disser que adicionou a chave no GitHub, aperte Enter... " _
done
echo "Acesso ao GitHub OK."

step "3/7 Aplicando as personalizações no seu repositório"
rm -rf /root/getfy-src
git clone -q "$REPO" /root/getfy-src
cd /root/getfy-src
git config user.name "VPS pay.evuel.com"
git config user.email "vps@pay.evuel.com"
if [ -f "$PATCH" ]; then
  git apply "$PATCH"
  git rm -q "$PATCH"
  git rm -q --ignore-unmatch .docker/pwa_vapid.env cajupay-integracao-llm-full.md
  # IP real dos compradores atrás do Caddy (sem isso o antifraude vê todo mundo com o mesmo IP)
  sed -i 's#^\([[:space:]]*\)GETFY_DOCKER: "true"#\1TRUSTED_PROXIES: ${GETFY_TRUSTED_PROXIES:-}\n\1GETFY_DOCKER: "true"#' docker-compose.caddy.yml
  git add -A
  git commit -q -m "Personalizações: upsell 1 clique (Stripe), conexão MCP, IP real atrás do Caddy, sem chaves VAPID padrão"
  git push -q origin HEAD:main
  echo "Personalizações enviadas para o GitHub."
else
  echo "Personalizações já estavam aplicadas."
fi

step "4/7 Instalando Docker e o Getfy com HTTPS (Caddy) — leva alguns minutos"
GETFY_DIR="$DIR" GETFY_REPO_URL="$REPO" GETFY_CADDY_HOST="$DOMAIN" GETFY_APP_URL="https://$DOMAIN" \
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/getfy-opensource/getfy/main/install-caddy.sh)"

step "5/7 Modo produção, debug desligado e IP real"
cd "$DIR"
grep -q '^GETFY_APP_ENV=' .docker/stack.env || echo 'GETFY_APP_ENV=production' >> .docker/stack.env
grep -q '^GETFY_APP_DEBUG=' .docker/stack.env || echo 'GETFY_APP_DEBUG=false' >> .docker/stack.env
grep -q '^GETFY_TRUSTED_PROXIES=' .docker/stack.env || echo 'GETFY_TRUSTED_PROXIES=172.16.0.0/12,192.168.0.0/16,10.0.0.0/8' >> .docker/stack.env
chmod 600 .docker/stack.env
$COMPOSE up -d
echo "Aguardando o app subir..."
for i in $(seq 1 60); do
  $COMPOSE exec -T app curl -fsS http://127.0.0.1/up >/dev/null 2>&1 && break
  sleep 5
done

step "6/7 Backup diário do banco (03:30, guarda 14 dias em /root/backups)"
mkdir -p /root/backups
cat > /usr/local/bin/getfy-backup <<'EOF'
#!/bin/sh
set -e
cd /opt/getfy
. ./.docker/stack.env
docker compose -f docker-compose.caddy.yml --env-file .docker/stack.env exec -T mysql \
  mysqldump -uroot -p"$GETFY_MYSQL_ROOT_PASSWORD" --single-transaction --quick getfy \
  | gzip > /root/backups/getfy-$(date +%F).sql.gz
cp .docker/stack.env /root/backups/stack.env.bak
find /root/backups -name 'getfy-*.sql.gz' -mtime +14 -delete
EOF
chmod 700 /usr/local/bin/getfy-backup
echo '30 3 * * * root /usr/local/bin/getfy-backup >/var/log/getfy-backup.log 2>&1' > /etc/cron.d/getfy-backup

step "7/7 Conferência"
$COMPOSE exec -T app php artisan about --only=environment 2>/dev/null | grep -Ei "environment|debug|url" || true
$COMPOSE exec -T app sh -c 'grep -c BMFA7gkx .docker/pwa_vapid.env 2>/dev/null || echo 0' | sed 's/^/Chaves VAPID padrão encontradas (precisa ser 0): /'
$COMPOSE ps --format 'table {{.Service}}\t{{.Status}}'
echo
echo ">>> PRONTO. Avise o Claude no chat: \"terminou\"."
