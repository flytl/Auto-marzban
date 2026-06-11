#!/usr/bin/env bash
# =============================================================================
#  Marzban v0.6.0 - installer + configurator
#  Ubuntu 22.04/24.04 | Xray VLESS+Reality | автопоиск dest/SNI
# =============================================================================
set -euo pipefail

# ── Цвета ─────────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
ok()      { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
die()     { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }
section() { echo -e "\n${BOLD}${CYAN}==========================================${NC}"; \
            echo -e "${BOLD}${CYAN}  $*${NC}"; \
            echo -e "${BOLD}${CYAN}==========================================${NC}"; }

# ── Параметры ─────────────────────────────────────────────────────────────────
MARZBAN_VERSION="v0.6.0"
INSTALL_DIR="/opt/marzban"
ENV_FILE="${INSTALL_DIR}/.env"
COMPOSE_FILE="${INSTALL_DIR}/docker-compose.yml"
XRAY_CONFIG="${INSTALL_DIR}/xray_config.json"
DATA_DIR="/var/lib/marzban"

UVICORN_HOST="0.0.0.0"
UVICORN_PORT="7777"

# Донор по умолчанию (если автопоиск не сработает / откажешься)
DEFAULT_DEST="www.microsoft.com"

# ── Проверки ──────────────────────────────────────────────────────────────────
section "Проверка среды"
[[ $EUID -eq 0 ]] || die "Запускай от root (sudo bash $0)"
info "ОС: $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME" || uname -s)"
info "Версия Marzban: ${MARZBAN_VERSION}"

# ── Ввод данных администратора ────────────────────────────────────────────────
section "Данные администратора панели"

read -rp "Имя администратора [admin]: " SUDO_USERNAME
SUDO_USERNAME="${SUDO_USERNAME:-admin}"

while true; do
    read -rsp "Пароль администратора: " SUDO_PASSWORD; echo
    [[ -z "$SUDO_PASSWORD" ]] && { warn "Пароль не может быть пустым."; continue; }
    [[ ${#SUDO_PASSWORD} -lt 8 ]] && { warn "Минимум 8 символов."; continue; }
    read -rsp "Повтори пароль: " SUDO_PASSWORD2; echo
    [[ "$SUDO_PASSWORD" != "$SUDO_PASSWORD2" ]] && { warn "Пароли не совпадают."; continue; }
    break
done
ok "Администратор: ${SUDO_USERNAME}"

read -rp "Порт панели [${UVICORN_PORT}]: " _port
UVICORN_PORT="${_port:-$UVICORN_PORT}"

# ── Зависимости ───────────────────────────────────────────────────────────────
section "Установка зависимостей"
apt-get update -qq
apt-get install -y -qq ca-certificates curl gnupg lsb-release jq openssl wget > /dev/null
ok "Базовые пакеты установлены"

# Docker
if ! command -v docker &>/dev/null; then
    info "Устанавливаю Docker..."
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
    chmod a+r /etc/apt/keyrings/docker.gpg
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" > /etc/apt/sources.list.d/docker.list
    apt-get update -qq
    apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-compose-plugin > /dev/null
    systemctl enable --now docker
    ok "Docker установлен"
else
    ok "Docker уже установлен: $(docker --version)"
fi

# ── Структура каталогов ───────────────────────────────────────────────────────
section "Каталоги"
mkdir -p "${INSTALL_DIR}" "${DATA_DIR}"
chmod 750 "${DATA_DIR}"
cd "${INSTALL_DIR}"

# ── Автопоиск лучшего dest/SNI через RealiTLScanner ───────────────────────────
section "Автопоиск dest/SNI (REALITY донор)"

REALITY_DEST="$DEFAULT_DEST"
SERVER_IP=$(curl -s4 --max-time 8 ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')

choose_dest() {
    local ip="$1"
    [[ -z "$ip" ]] && { warn "IP не определён, использую дефолт ${DEFAULT_DEST}"; return; }

    info "Сканирую подсеть ${ip} в поиске доноров (это займёт ~1-2 мин)..."
    local arch bin url
    arch=$(uname -m)
    case "$arch" in
        x86_64)  bin="RealiTLScanner-linux-amd64" ;;
        aarch64) bin="RealiTLScanner-linux-arm64" ;;
        *) warn "Неизвестная архитектура $arch, пропуск автопоиска."; return ;;
    esac
    url="https://github.com/XTLS/RealiTLScanner/releases/latest/download/${bin}"

    if ! wget -q -O /tmp/rtls "$url"; then
        warn "Не скачал RealiTLScanner, использую дефолт."; return
    fi
    chmod +x /tmp/rtls

    # сканируем, пишем в лог, берём кандидатов
    timeout 120 /tmp/rtls -addr "$ip" -thread 100 > /tmp/rtls.log 2>&1 || true

    # Парсим: только feasible=true + alpn=h2, вытаскиваем домен и издателя.
    # Отсеиваем мусорные/российские/CDN/самоподписанные домены.
    local candidates
    candidates=$(grep "feasible=true" /tmp/rtls.log 2>/dev/null \
        | grep "alpn=h2" \
        | grep -iE "cert-issuer=\"?(Let's Encrypt|DigiCert|GlobalSign|Sectigo|Google Trust|Amazon|Certainly)" \
        | grep -oP 'cert-domain=\K[^ ]+' \
        | grep -viE '\.(ru|рф|xn--p1ai)$' \
        | grep -viE '(cloudflare|fastly|netlify|sslip\.io|work\.gd|mooo\.com|nip\.io|CloudFlare)' \
        | grep -viE '^\*' \
        | sort -u)

    if [[ -z "$candidates" ]]; then
        warn "Подходящих доноров не найдено, использую дефолт ${DEFAULT_DEST}"
        return
    fi

    # Проверяем кандидатов curl-ом: нужен HTTP/2 ответ. Берём первый рабочий.
    info "Найдены кандидаты, проверяю доступность (HTTP/2)..."
    local found=""
    local n=0
    while read -r dom; do
        [[ -z "$dom" ]] && continue
        n=$((n+1)); [[ $n -gt 15 ]] && break   # не проверяем больше 15
        if curl -sI --tlsv1.3 --max-time 6 "https://${dom}" 2>/dev/null | grep -qi "^HTTP/2"; then
            echo -e "  ${GREEN}OK${NC}    ${dom}"
            [[ -z "$found" ]] && found="$dom"
        else
            echo -e "  ${YELLOW}skip${NC}  ${dom}"
        fi
    done <<< "$candidates"

    if [[ -n "$found" ]]; then
        REALITY_DEST="$found"
        ok "Выбран донор: ${REALITY_DEST}"
    else
        warn "Ни один кандидат не ответил HTTP/2, использую дефолт ${DEFAULT_DEST}"
    fi
}

read -rp "Автоматически подобрать dest/SNI сканированием? (Y/n): " _auto
if [[ ! "$_auto" =~ ^[Nn]$ ]]; then
    choose_dest "$SERVER_IP"
else
    read -rp "Введи dest/SNI вручную [${DEFAULT_DEST}]: " _manual
    REALITY_DEST="${_manual:-$DEFAULT_DEST}"
fi
ok "dest/SNI: ${REALITY_DEST}"

# ── Генерация ключей Reality ──────────────────────────────────────────────────
section "Ключи Reality"
info "Генерирую x25519..."
REALITY_KEYS=$(docker run --rm --entrypoint xray "teddysun/xray:latest" x25519 2>/dev/null) || true
if [[ -n "${REALITY_KEYS:-}" ]]; then
    REALITY_PRIVATE_KEY=$(echo "$REALITY_KEYS" | grep -iE "private" | awk '{print $NF}')
    REALITY_PUBLIC_KEY=$(echo "$REALITY_KEYS"  | grep -iE "public"  | awk '{print $NF}')
    ok "Private key: ${REALITY_PRIVATE_KEY}"
    ok "Public key:  ${REALITY_PUBLIC_KEY}"
else
    warn "Не удалось сгенерировать ключи автоматически."
    REALITY_PRIVATE_KEY="<ВСТАВЬ_ПРИВАТНЫЙ_КЛЮЧ>"
    REALITY_PUBLIC_KEY="<ВСТАВЬ_ПУБЛИЧНЫЙ_КЛЮЧ>"
fi
REALITY_SHORT_ID=$(openssl rand -hex 8)
info "Short ID: ${REALITY_SHORT_ID}"

# ── Xray-конфиг (VLESS + Reality, без Shadowsocks) ────────────────────────────
section "Xray-конфиг"
cat > "${XRAY_CONFIG}" <<XRAY_EOF
{
  "log": { "loglevel": "warning" },
  "api": {
    "services": ["HandlerService", "StatsService", "LoggerService"],
    "tag": "api"
  },
  "stats": {},
  "policy": {
    "levels": { "0": { "statsUserUplink": true, "statsUserDownlink": true } },
    "system": { "statsInboundDownlink": true, "statsInboundUplink": true }
  },
  "routing": {
    "rules": [
      { "type": "field", "inboundTag": ["api"], "outboundTag": "api" },
      {
        "outboundTag": "DIRECT",
        "domain": [
          "full:cp.cloudflare.com",
          "domain:msftconnecttest.com",
          "domain:msftncsi.com",
          "domain:connectivitycheck.gstatic.com",
          "domain:captive.apple.com",
          "full:detectportal.firefox.com",
          "domain:networkcheck.kde.org",
          "full:*.gstatic.com"
        ],
        "type": "field"
      },
      { "ip": ["geoip:private"], "outboundTag": "BLOCK", "type": "field" },
      { "protocol": ["bittorrent"], "outboundTag": "BLOCK", "type": "field" }
    ]
  },
  "inbounds": [
    {
      "tag": "api",
      "listen": "127.0.0.1",
      "port": 62789,
      "protocol": "dokodemo-door",
      "settings": { "address": "127.0.0.1" }
    },
    {
      "tag": "VLESS TCP REALITY",
      "listen": "0.0.0.0",
      "port": 443,
      "protocol": "vless",
      "settings": { "clients": [], "decryption": "none" },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "${REALITY_DEST}:443",
          "xver": 0,
          "serverNames": ["${REALITY_DEST}"],
          "privateKey": "${REALITY_PRIVATE_KEY}",
          "shortIds": ["${REALITY_SHORT_ID}"]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"]
      }
    }
  ],
  "outbounds": [
    { "protocol": "freedom", "tag": "DIRECT" },
    { "protocol": "blackhole", "tag": "BLOCK" }
  ]
}
XRAY_EOF
ok "Xray-конфиг записан: ${XRAY_CONFIG}"

# Копируем конфиг в DATA_DIR (Marzban читает и пишет в него - НЕ монтируем :ro)
cp "${XRAY_CONFIG}" "${DATA_DIR}/xray_config.json"

# ── .env ──────────────────────────────────────────────────────────────────────
section ".env"
cat > "${ENV_FILE}" <<ENV_EOF
UVICORN_HOST=${UVICORN_HOST}
UVICORN_PORT=${UVICORN_PORT}

SECRET_KEY=$(openssl rand -hex 32)

SQLALCHEMY_DATABASE_URL=sqlite:////var/lib/marzban/db.sqlite3

XRAY_JSON=/var/lib/marzban/xray_config.json
XRAY_EXECUTABLE_PATH=/usr/local/bin/xray
XRAY_ASSETS_PATH=/usr/local/share/xray

SUDO_USERNAME=${SUDO_USERNAME}
SUDO_PASSWORD=${SUDO_PASSWORD}

DEBUG=false
ENV_EOF
chmod 600 "${ENV_FILE}"
ok ".env записан (chmod 600): ${ENV_FILE}"

# ── docker-compose.yml ────────────────────────────────────────────────────────
section "docker-compose.yml"
cat > "${COMPOSE_FILE}" <<COMPOSE_EOF
services:
  marzban:
    image: gozargah/marzban:${MARZBAN_VERSION}
    restart: always
    env_file: .env
    network_mode: host
    volumes:
      - /var/lib/marzban:/var/lib/marzban
COMPOSE_EOF
ok "docker-compose.yml записан"

# ── Запуск ────────────────────────────────────────────────────────────────────
section "Запуск Marzban"
docker compose pull
docker compose up -d

info "Жду запуска панели (до 40 сек)..."
UP=0
for i in $(seq 1 40); do
    if curl -sf "http://127.0.0.1:${UVICORN_PORT}/docs" &>/dev/null; then
        ok "Панель отвечает на порту ${UVICORN_PORT}"; UP=1; break
    fi
    sleep 1
done
[[ $UP -eq 0 ]] && warn "Панель не ответила за 40с - проверь: cd ${INSTALL_DIR} && docker compose logs"

# ── Создание администратора ───────────────────────────────────────────────────
section "Создание администратора"
# В разных сборках команда отличается - пробуем оба варианта
if docker compose exec -T marzban marzban-cli admin create \
      --username "${SUDO_USERNAME}" --password "${SUDO_PASSWORD}" --sudo 2>/dev/null; then
    ok "Администратор создан (marzban-cli)"
elif docker compose exec -T marzban marzban cli admin create \
      --username "${SUDO_USERNAME}" --password "${SUDO_PASSWORD}" --sudo 2>/dev/null; then
    ok "Администратор создан (marzban cli)"
else
    warn "Не удалось создать админа через CLI."
    warn "Marzban мог создать его сам из SUDO_USERNAME/SUDO_PASSWORD в .env."
    warn "Если вход не работает - создай вручную:"
    warn "  cd ${INSTALL_DIR} && docker compose exec marzban marzban cli admin create --sudo"
fi

# ── Фаервол: закрыть панель для всех, кроме доверенных ─────────────────────────
section "Безопасность"
warn "Панель работает по HTTP без шифрования на 0.0.0.0:${UVICORN_PORT}!"
read -rp "Ограничить порт ${UVICORN_PORT} одним IP через ufw? Введи свой IP (Enter - пропустить): " MY_IP
if [[ -n "$MY_IP" ]]; then
    if command -v ufw &>/dev/null || apt-get install -y -qq ufw >/dev/null 2>&1; then
        ufw allow 22/tcp >/dev/null 2>&1 || true
        ufw allow 443/tcp >/dev/null 2>&1 || true
        ufw allow from "$MY_IP" to any port "$UVICORN_PORT" proto tcp >/dev/null 2>&1
        ufw --force enable >/dev/null 2>&1
        ok "ufw: панель ${UVICORN_PORT} открыта только для ${MY_IP}; 22 и 443 открыты."
    else
        warn "ufw недоступен - закрой порт ${UVICORN_PORT} вручную."
    fi
else
    warn "Порт ${UVICORN_PORT} открыт всем. Настоятельно ограничь его фаерволом!"
fi

# ── Итог ──────────────────────────────────────────────────────────────────────
section "Установка завершена"
echo -e "
${BOLD}Панель Marzban:${NC}
  URL:    ${GREEN}http://${SERVER_IP}:${UVICORN_PORT}/dashboard${NC}
  Логин:  ${BOLD}${SUDO_USERNAME}${NC}

${BOLD}REALITY для клиентов:${NC}
  Public key: ${CYAN}${REALITY_PUBLIC_KEY}${NC}
  Short ID:   ${CYAN}${REALITY_SHORT_ID}${NC}
  SNI/dest:   ${CYAN}${REALITY_DEST}${NC}
  Flow:       ${CYAN}xtls-rprx-vision${NC}

${BOLD}Команды:${NC}
  Логи:    cd ${INSTALL_DIR} && docker compose logs -f
  Рестарт: cd ${INSTALL_DIR} && docker compose restart
  Стоп:    cd ${INSTALL_DIR} && docker compose down

${YELLOW}!  Порт 443 должен быть открыт в фаерволе.${NC}
${YELLOW}!  Панель без HTTPS - заходи только с доверенного IP или подними reverse-proxy с TLS.${NC}
"



