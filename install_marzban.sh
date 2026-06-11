#!/usr/bin/env bash
# =============================================================================
#  Marzban v0.6.0 — installer + configurator
#  Ubuntu 24.04 | Xray VLESS+Reality ready
# =============================================================================
set -euo pipefail

# ── Цвета ─────────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
ok()      { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
die()     { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }
section() { echo -e "\n${BOLD}${CYAN}══════════════════════════════════════════${NC}"; \
            echo -e "${BOLD}${CYAN}  $*${NC}"; \
            echo -e "${BOLD}${CYAN}══════════════════════════════════════════${NC}"; }

# ── Параметры — поменяй под себя ──────────────────────────────────────────────
MARZBAN_VERSION="v0.6.0"
INSTALL_DIR="/opt/marzban"
ENV_FILE="${INSTALL_DIR}/.env"
COMPOSE_FILE="${INSTALL_DIR}/docker-compose.yml"
XRAY_CONFIG="${INSTALL_DIR}/xray_config.json"

# Доступ к панели (IP:PORT, без HTTPS)
UVICORN_HOST="0.0.0.0"   # слушаем на всех интерфейсах
UVICORN_PORT="7777"       # порт панели — измени при необходимости

# Данные администратора
SUDO_USERNAME="admin"
SUDO_PASSWORD="ChangeMe123!"  # ← ОБЯЗАТЕЛЬНО измени!

# ── Проверки ──────────────────────────────────────────────────────────────────
section "Проверка среды"

[[ $EUID -eq 0 ]] || die "Запускай от root (sudo bash $0)"

if [[ "$SUDO_PASSWORD" == "ChangeMe123!" ]]; then
    warn "Используется пароль по умолчанию!"
    warn "Измени переменную SUDO_PASSWORD в начале скрипта перед запуском."
    read -rp "Продолжить с небезопасным паролем? (y/N): " _confirm
    [[ "$_confirm" =~ ^[Yy]$ ]] || die "Отменено."
fi

info "ОС: $(lsb_release -ds 2>/dev/null || cat /etc/os-release | grep PRETTY | cut -d= -f2 | tr -d '\"')"
info "Версия Marzban: ${MARZBAN_VERSION}"
info "Каталог установки: ${INSTALL_DIR}"

# ── Зависимости ───────────────────────────────────────────────────────────────
section "Установка зависимостей"

apt-get update -qq
apt-get install -y -qq \
    ca-certificates curl gnupg lsb-release jq \
    > /dev/null

# Docker (если не установлен)
if ! command -v docker &>/dev/null; then
    info "Устанавливаю Docker..."
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
        | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
    chmod a+r /etc/apt/keyrings/docker.gpg
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" \
        > /etc/apt/sources.list.d/docker.list
    apt-get update -qq
    apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-compose-plugin > /dev/null
    systemctl enable --now docker
    ok "Docker установлен"
else
    ok "Docker уже установлен: $(docker --version)"
fi

# ── Каталог и файлы ───────────────────────────────────────────────────────────
section "Создание структуры каталогов"

mkdir -p "${INSTALL_DIR}"
cd "${INSTALL_DIR}"

# ── Xray-конфиг (VLESS + Reality) ─────────────────────────────────────────────
section "Создание Xray-конфига"

# Генерация ключей Reality (если xray доступен локально — используем его,
# иначе создаём временный контейнер для генерации)
info "Генерирую ключи Reality через xray keygen..."
REALITY_KEYS=$(docker run --rm --entrypoint xray \
    "teddysun/xray:latest" x25519 2>/dev/null) || {
    warn "Не удалось сгенерировать ключи автоматически — вставь вручную ниже."
    REALITY_PRIVATE_KEY="<ВСТАВЬ_ПРИВАТНЫЙ_КЛЮЧ>"
    REALITY_PUBLIC_KEY="<ВСТАВЬ_ПУБЛИЧНЫЙ_КЛЮЧ>"
}

if [[ -n "${REALITY_KEYS:-}" ]]; then
    REALITY_PRIVATE_KEY=$(echo "$REALITY_KEYS" | grep "Private key:" | awk '{print $NF}')
    REALITY_PUBLIC_KEY=$(echo "$REALITY_KEYS"  | grep "Public key:"  | awk '{print $NF}')
    ok "Private key: ${REALITY_PRIVATE_KEY}"
    ok "Public key:  ${REALITY_PUBLIC_KEY}"
fi

# Случайный Short ID (8 байт hex)
REALITY_SHORT_ID=$(openssl rand -hex 8)
info "Short ID: ${REALITY_SHORT_ID}"

cat > "${XRAY_CONFIG}" <<XRAY_EOF
{
  "log": {
    "loglevel": "warning"
  },
  "api": {
    "services": ["HandlerService", "StatsService", "LoggerService"],
    "tag": "api"
  },
  "stats": {},
  "policy": {
    "levels": {
      "0": {
        "statsUserUplink": true,
        "statsUserDownlink": true
      }
    },
    "system": {
      "statsInboundDownlink": true,
      "statsInboundUplink": true
    }
  },
  "routing": {
    "rules": [
      {
        "type": "field",
        "inboundTag": ["api"],
        "outboundTag": "api"
      },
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
      {
        "ip": ["geoip:private"],
        "outboundTag": "BLOCK",
        "type": "field"
      },
      {
        "protocol": ["bittorrent"],
        "outboundTag": "BLOCK",
        "type": "field"
      }
    ]
  },
  "inbounds": [
    {
      "tag": "api",
      "listen": "127.0.0.1",
      "port": 62789,
      "protocol": "dokodemo-door",
      "settings": {
        "address": "127.0.0.1"
      }
    },
    {
      "tag": "VLESS TCP REALITY",
      "listen": "0.0.0.0",
      "port": 443,
      "protocol": "vless",
      "settings": {
        "clients": [],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "tcpSettings": {},
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "www.microsoft.com:443",
          "xver": 0,
          "serverNames": [
            "www.microsoft.com"
          ],
          "privateKey": "${REALITY_PRIVATE_KEY}",
          "shortIds": [
            "${REALITY_SHORT_ID}"
          ]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls",
          "quic"
        ]
      }
    },
    {
      "tag": "Shadowsocks TCP",
      "listen": "0.0.0.0",
      "port": 1080,
      "protocol": "shadowsocks",
      "settings": {
        "clients": [],
        "network": "tcp,udp"
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "tag": "DIRECT"
    },
    {
      "protocol": "blackhole",
      "tag": "BLOCK"
    }
  ]
}
XRAY_EOF

ok "Xray-конфиг записан: ${XRAY_CONFIG}"

# ── .env файл ─────────────────────────────────────────────────────────────────
section "Создание .env"

cat > "${ENV_FILE}" <<ENV_EOF
# ── Marzban v0.6.0 — Environment ──────────────────────────────
UVICORN_HOST=${UVICORN_HOST}
UVICORN_PORT=${UVICORN_PORT}

# HTTP-доступ по IP (без HTTPS)
# Если нужен HTTPS — раскомментируй и укажи пути к сертификатам:
# UVICORN_SSL_CERTFILE=/var/lib/marzban/certs/fullchain.pem
# UVICORN_SSL_KEYFILE=/var/lib/marzban/certs/privkey.pem

# Секретный ключ для JWT (меняй при каждой новой установке!)
SECRET_KEY=$(openssl rand -hex 32)

# Путь к базе данных
SQLALCHEMY_DATABASE_URL=sqlite:////var/lib/marzban/db.sqlite3

# Xray
XRAY_JSON=/var/lib/marzban/xray_config.json
XRAY_EXECUTABLE_PATH=/usr/local/bin/xray
XRAY_ASSETS_PATH=/usr/local/share/xray

# Логи Xray (0 = выключено, 1 = включено для дебага)
XRAY_SUBSCRIPTION_URL_PREFIX=

# Администратор (создаётся автоматически при первом старте через CLI)
SUDO_USERNAME=${SUDO_USERNAME}
SUDO_PASSWORD=${SUDO_PASSWORD}

# Отладка (поставь true для разработки)
DEBUG=false

# Telegram-бот (опционально)
# TELEGRAM_API_TOKEN=
# TELEGRAM_ADMIN_ID=
ENV_EOF

ok ".env записан: ${ENV_FILE}"

# ── docker-compose.yml ────────────────────────────────────────────────────────
section "Создание docker-compose.yml"

cat > "${COMPOSE_FILE}" <<COMPOSE_EOF
services:
  marzban:
    image: gozargah/marzban:${MARZBAN_VERSION}
    restart: always
    env_file: .env
    network_mode: host          # host-сеть: порт 443 + 7777 напрямую
    volumes:
      - /var/lib/marzban:/var/lib/marzban
      - ${XRAY_CONFIG}:/var/lib/marzban/xray_config.json:ro
COMPOSE_EOF

ok "docker-compose.yml записан"

# ── Директория данных ─────────────────────────────────────────────────────────
section "Подготовка /var/lib/marzban"

mkdir -p /var/lib/marzban
chmod 750 /var/lib/marzban

# ── Запуск ────────────────────────────────────────────────────────────────────
section "Запуск Marzban"

info "Скачиваю образ gozargah/marzban:${MARZBAN_VERSION}..."
docker compose pull

info "Запускаю контейнер..."
docker compose up -d

# Ждём старта
info "Жду запуска сервиса (до 30 сек)..."
for i in $(seq 1 30); do
    if curl -sf "http://127.0.0.1:${UVICORN_PORT}/api/core" &>/dev/null; then
        ok "Сервис отвечает на порту ${UVICORN_PORT}"
        break
    fi
    sleep 1
done

# ── Создание admin-пользователя ───────────────────────────────────────────────
section "Создание администратора"

info "Создаю sudo-пользователя ${SUDO_USERNAME}..."
docker compose exec marzban marzban-cli admin create \
    --username "${SUDO_USERNAME}" \
    --password "${SUDO_PASSWORD}" \
    --sudo 2>/dev/null && ok "Администратор создан" \
    || warn "Пользователь уже существует или произошла ошибка — проверь логи."

# ── Итоговая информация ───────────────────────────────────────────────────────
SERVER_IP=$(curl -s4 ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')

section "Установка завершена"

echo -e "
${BOLD}Панель Marzban:${NC}
  URL:       ${GREEN}http://${SERVER_IP}:${UVICORN_PORT}/dashboard${NC}
  Логин:     ${BOLD}${SUDO_USERNAME}${NC}
  Пароль:    ${BOLD}${SUDO_PASSWORD}${NC}

${BOLD}Xray — Reality публичный ключ (для клиентов):${NC}
  ${CYAN}${REALITY_PUBLIC_KEY}${NC}

${BOLD}Short ID:${NC}
  ${CYAN}${REALITY_SHORT_ID}${NC}

${BOLD}SNI / serverName:${NC}
  ${CYAN}www.microsoft.com${NC}

${BOLD}Полезные команды:${NC}
  Логи:     cd ${INSTALL_DIR} && docker compose logs -f
  Рестарт:  cd ${INSTALL_DIR} && docker compose restart
  Стоп:     cd ${INSTALL_DIR} && docker compose down
  CLI:      cd ${INSTALL_DIR} && docker compose exec marzban marzban-cli

${YELLOW}⚠  Смени пароль после первого входа!${NC}
${YELLOW}⚠  Порт 443 должен быть открыт в фаерволе.${NC}
${YELLOW}⚠  Порт ${UVICORN_PORT} открой только для доверенных IP (панель без HTTPS!).${NC}
"
