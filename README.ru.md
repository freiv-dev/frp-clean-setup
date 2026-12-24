# frp-clean-setup

[English](README.md) | Русский

**Развёртывание связки Gateway (`Nginx stream` + `frps`) и Worker (автопроверка сервисов + `frpc`) с нуля на двух чистых серверах Debian / Ubuntu.**

В отличие от `frp-easy` (который рассчитан на уже настроенную инфраструктуру), этот набор скриптов сам:
1. На входном сервере (**Gateway**) ставит `nginx` + `libnginx-mod-stream`, настраивает базовый L4 SNI-роутинг (`stream` + `ssl_preread`) и поднимает `frps`.
2. На зарубежном сервере (**Worker**) проверяет наличие `3x-ui`, контейнеров `amnezia-*` / `signal*`, при их отсутствии предлагает установить **3x-ui**, а затем настраивает `frpc` и выдаёт готовый фрагмент для вставки в `nginx.conf` на Gateway.

## Что понадобится

* Два чистых VPS на **Debian / Ubuntu** с root-доступом:
  * **Gateway** — входной сервер (например, в РФ), куда будут подключаться клиенты.
  * **Worker** — выходной сервер с вашими сервисами (или чистый — скрипт предложит поставить `3x-ui`).
* Открытые входящие порты на **Gateway**: `443/tcp` (Nginx SNI), `443/udp` (QUIC от Worker), `2083/tcp` (запасной TCP от Worker).

## Шаг 1. Настройка Gateway (входного сервера)

Зайдите по SSH на **Gateway** и выполните:

    curl -fsSL https://raw.githubusercontent.com/freiv-dev/frp-clean-setup/main/setup-gateway.sh -o setup-gateway.sh
    chmod +x setup-gateway.sh
    sudo ./setup-gateway.sh

Что сделает скрипт:
* Установит `nginx`, `libnginx-mod-stream`, `curl`, `tar`, `openssl`, `ufw`.
* Добавит в `/etc/nginx/nginx.conf` базовый блок `stream` с `ssl_preread on` на `0.0.0.0:443` (предварительно создаст `.bak`-копию и откатит её при ошибке `nginx -t`).
* Скачает и установит **`frps v0.72.0`** с конфигом `/etc/frp/frps.toml` (`bindPort = 2083`, `quicBindPort = 443`, `proxyBindAddr = "127.0.0.1"`).
* Запустит службу `frps.service` и откроет нужные порты в `ufw` (если фаервол активен).

В конце скрипт выведет **`auth.token`** — сохраните его, он понадобится на следующем шаге.

## Шаг 2. Настройка Worker (выходного сервера)

Зайдите по SSH на **Worker** и выполните:

    curl -fsSL https://raw.githubusercontent.com/freiv-dev/frp-clean-setup/main/setup-worker.sh -o setup-worker.sh
    chmod +x setup-worker.sh
    sudo ./setup-worker.sh

Что сделает скрипт:
1. Проверит установленные сервисы (`x-ui.service`, Docker-контейнеры `amnezia-*` и `signal*`).
2. Если ничего не найдено — предложит установить **3x-ui** (`MHSanaei/3x-ui`) либо пропустить и пробросить порт вручную.
3. Установит **`frpc v0.72.0`**, запросит IP/домен Gateway, `auth.token` и транспорт (`QUIC 443/udp` или `TCP 2083/tcp`).
4. Добавит нужный блок `[[proxies]]` в `/etc/frp/frpc.toml`, проверит конфиг командой `frpc verify` и запустит `frpc.service`.
5. Выведет готовую шпаргалку для вставки в `/etc/nginx/nginx.conf` на **Gateway**.

Чтобы добавить ещё один прокси на том же Worker, просто запустите `sudo ./setup-worker.sh` повторно.

## Шаг 3. Подключение маршрута в Nginx на Gateway

Вставьте блок, который вывел `setup-worker.sh`, в секцию `stream { ... }` файла `/etc/nginx/nginx.conf` на **Gateway**, затем выполните:

    sudo nginx -t && sudo systemctl reload nginx

## Полезные команды

    # Статус и логи на Gateway
    systemctl status frps nginx
    journalctl -u frps -n 30 --no-pager

    # Статус и логи на Worker
    systemctl status frpc
    journalctl -u frpc -n 30 --no-pager

## Переменные окружения (опционально)

* `FRP_VERSION` — версия frp (по умолчанию `0.72.0`).
* `BIND_PORT` — TCP-порт `frps` (по умолчанию `2083`).
* `QUIC_BIND_PORT` — UDP-порт QUIC для `frps` (по умолчанию `443`).
* `AUTH_TOKEN` — задать свой токен вместо автогенерации на Gateway.

## Поддержка

Если эти скрипты сэкономили вам вечер на настройке, проект можно поддержать:

* **TON / USDT (сеть TON):** `UQCSeJuuv2aB3n6MWZhC9USzPZbLnbyqAfcpXCulJegTFqCB`
* **USDT (TRC20):** `TDdCBzxCBJFmnPZuTbLb5CJ3TVop6edtco`