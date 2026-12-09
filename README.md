# Selfsteal

Скрипт установки и управления self-steal (Reality masking) окружением на
базе Caddy или Nginx — для прикрытия Xray Reality доменом с настоящим,
валидным TLS-сертификатом и правдоподобным HTML-контентом вместо него.

Автор: **enj0y227**

## Возможности

- Установка Caddy или Nginx в роли "фронта" для Reality (`--caddy` / `--nginx`)
- Автоматический SSL (ACME) или подключение собственного (в т.ч. wildcard) сертификата
- HTTP/3 (QUIC) опционально (`--h3`, `--quic`)
- Socket- или TCP-режим для Nginx (`--socket` / `--tcp`)
- Встроенный реестр из 11 готовых HTML-шаблонов (decoy-сайтов) + расширяемый
  манифест-каталог шаблонов, подгружаемый из этого же репозитория
- Мутация (рандомизация) шаблона при установке — против фингерпринтинга (`--no-randomize` чтобы отключить)
- Самообновление скрипта и каталога шаблонов (`update`)
- Резервное копирование и транзакционный rollback конфигурации Caddy/Nginx при неудачной валидации
- Управление сервисом: `up` / `down` / `restart` / `status` / `logs` / `clean-logs`
- Продление и принудительный перевыпуск SSL-сертификата (`renew-ssl`, `reissue-cert`)
- Интерактивное меню (`menu`) и управление конфигурацией (`edit`)
- Для Caddy: помимо главной страницы (SPACE FRONTIER), несколько
  cover-маршрутов `/health` и `/api/*` с фиксированными JSON-ответами —
  целиком средствами Caddy (`handle`/`respond`), без отдельного backend —
  см. таблицу ниже

## Требования к системе

- Linux-сервер (x86_64/arm64) с root-доступом
- `bash`, `curl`, `git`
- `docker` + `docker compose` (для `install`/`up`/`down`/`restart`)
- `jq` — требуется только для подсистемы манифест-каталога шаблонов
  (`--templates-repo`); при наличии root и известного пакетного менеджера
  устанавливается автоматически, иначе — поставьте вручную
- Домен, указывающий на сервер, для автоматического ACME-сертификата
  (либо собственный сертификат через `--ssl-cert`/`--ssl-key`)

## Установка

```bash
# Caddy, автоматический SSL (интерактивно):
curl -fsSL https://raw.githubusercontent.com/enj0y227/selfsteal/main/selfsteal.sh \
  | bash -s -- --caddy install

# Без prompt'ов, с доменом и портом:
curl -fsSL https://raw.githubusercontent.com/enj0y227/selfsteal/main/selfsteal.sh \
  | bash -s -- --caddy --force --domain reality.example.com --port 9443 install

# Со своим (в т.ч. wildcard) сертификатом:
curl -fsSL https://raw.githubusercontent.com/enj0y227/selfsteal/main/selfsteal.sh \
  | bash -s -- --caddy --force --domain reality.example.com \
      --ssl-cert /path/to/fullchain.crt --ssl-key /path/to/private.key install
```

После установки скрипт обычно устанавливается в систему и далее вызывается
как `selfsteal <command> [options]` — см. вывод `install` для точного пути.

## Обновление

```bash
selfsteal update
```

Проверяет версию по `SCRIPT_URL` (raw.githubusercontent.com), при наличии
новой версии скачивает сам скрипт и каталог `installer/`, проверяет их
целостность и только затем атомарно подменяет текущую установку (с
резервной копией и откатом при сбое любого из шагов).

## Команды

| Команда         | Назначение                                              |
|-----------------|----------------------------------------------------------|
| `install`       | Установить Caddy/Nginx для Reality-маскировки            |
| `up`            | Запустить сервисы                                        |
| `down`          | Остановить сервисы                                       |
| `restart`       | Перезапустить сервисы                                    |
| `status`        | Показать статус сервисов                                 |
| `logs`          | Показать логи сервисов                                   |
| `logs-size`     | Показать размер логов                                    |
| `clean-logs`    | Очистить все логи                                        |
| `edit`          | Редактировать конфигурационные файлы                     |
| `uninstall`     | Удалить установку                                        |
| `template`      | Управление HTML-шаблонами сайта                          |
| `renew-ssl`     | Продлить/перевыпустить SSL-сертификат                    |
| `reissue-cert`  | Принудительно получить новый сертификат сейчас (Caddy)   |
| `menu`          | Показать интерактивное меню                              |
| `update`        | Проверить и установить обновление скрипта                |

Полный список флагов — `selfsteal --help`.

## Настройка шаблонов

Основной (и единственный, предлагаемый интерактивно — в меню `selfsteal
template` и при первой установке без явного `--template`) каталог —
манифест этого репозитория (строковые id, например `--template
space-frontier`). 11 старых встроенных шаблонов (числовые id `1`–`11`)
остаются доступны только явным `--template <N>` на командной строке —
они больше не показываются в меню и не выбираются автоматически (оба
вида идентификаторов никогда не пересекаются: строковые id не могут
состоять только из цифр).

```bash
# Выбрать шаблон при установке
selfsteal --force --domain example.com --template space-frontier install

# Переключить шаблон на уже установленном сервере
selfsteal template
```

Переопределить источник каталога шаблонов (например, для собственного
форка или тестового сервера):

```bash
selfsteal --templates-repo owner/repo --templates-ref main \
    --templates-manifest installer/templates/manifest.json install
```

Соответствующие переменные окружения: `TEMPLATES_REPO`, `TEMPLATES_REPO_REF`
(или `TEMPLATES_REF`), `TEMPLATES_MANIFEST_PATH`. Подробности и продвинутые
override (`--templates-git-url`, `--templates-raw-base-url` — для
локального тестирования без реального GitHub) — в
`installer/lib/template_loader.sh` и `installer/docs/COMPATIBILITY.md`.

## Добавление новых шаблонов

Каталог шаблонов — это манифест `installer/templates/manifest.json` плюс
сами файлы шаблона в `installer/templates/templates/<id>/`. Чтобы добавить
новый шаблон, никакие изменения в коде загрузчика не требуются — только:

1. Положить файлы шаблона (`index.html`, ассеты) в
   `installer/templates/templates/<ваш-id>/`.
2. Добавить в `installer/templates/manifest.json` запись с полями `id`,
   `name`, `description`, `path`, `version`, `enabled`.
3. Проверить манифест (`jq empty manifest.json`) и то, что шаблон
   действительно скачивается через `tpl_download`.

Полная инструкция с описанием всех полей манифеста — в
`installer/templates/README.md`.

## HTTP-маршруты (Caddy)

Поверх главной страницы (SPACE FRONTIER — `/`) Caddy отдаёт несколько
дополнительных "cover"-маршрутов — фиксированные, заранее заданные
ответы, без отдельного backend, базы данных или сессий:

| URL | Ответ | Content-Type | Кэш |
|---|---|---|---|
| `/` | SPACE FRONTIER (production-сборка) | `text/html` | `public, max-age=3600` |
| `/health` | `ok`, HTTP 200 | `text/plain` | `no-store` |
| `/api/status` | JSON со статусом сайта | `application/json` | `no-store` |
| `/api/game/status` | JSON со статусом игрового мира | `application/json` | `no-store` |
| `/api/news` | JSON с новостями игры | `application/json` | `no-store` |
| `/api/leaderboard` | JSON с демонстрационным рейтингом | `application/json` | `no-store` |
| `/api/servers` | JSON с описанием симулируемых серверов | `application/json` | `no-store` |
| `/api/heartbeat` | JSON heartbeat-ответ | `application/json` | `no-store` |
| любой другой `/api/*` | `{"error":"not_found"}`, HTTP 404 | `application/json` | `no-store` |

Все статические и API-ответы несут общие security-заголовки (HSTS,
`X-Content-Type-Options`, `X-Frame-Options`, `X-XSS-Protection`) и
уникальный `X-Request-Id` на каждый запрос. Реализовано целиком через
`handle`/`respond` в `installer/lib/caddy_generator.sh` — изменений в
сетевой схеме (PROXY protocol, `default_bind`, `https_port`,
`network_mode: host`, совместимость с Xray) не потребовалось.

## Структура проекта

```
selfsteal/
├── selfsteal.sh                      # основной скрипт установки/управления
├── README.md
├── .gitignore
└── installer/
    ├── lib/
    │   ├── template_loader.sh        # манифест-драйвер каталога шаблонов
    │   └── caddy_generator.sh        # генератор Caddyfile/docker-compose
    ├── templates/
    │   ├── manifest.json             # каталог шаблонов (реальный, продакшн)
    │   ├── README.md                 # как добавить новый шаблон
    │   └── templates/
    │       └── space-frontier/       # production-сборка браузерной игры Space Frontier
    ├── tests/                        # bash-тесты, bash installer/tests/run_tests.sh
    └── docs/                         # аудит и сопроводительная документация по этапам разработки
```

## Лицензия и происхождение контента

Шаблон `space-frontier` — собственная разработка, production-сборка
браузерной мини-игры Space Frontier. Происхождение шаблона и то, как он
собран, описано в `installer/templates/README.md`.
