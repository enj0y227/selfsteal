# Selfsteal Templates

Каталог decoy-шаблонов, которые `selfsteal.sh` может установить как
"маскировочный" сайт поверх Reality/Caddy. Эта папка (`installer/templates/`)
и есть то, на что по умолчанию указывает загрузчик шаблонов
(`installer/lib/template_loader.sh`) — репозиторий `enj0y227/selfsteal` сам
является и установщиком, и репозиторием своих шаблонов.

## Структура

```
installer/templates/
├── manifest.json          ← единственный файл, который читает установщик
├── README.md               ← этот файл (для людей)
└── templates/
    ├── space-frontier/     ← production-сборка браузерной игры Space Frontier
    │   ├── index.html
    │   └── assets/
    │       ├── index-*.js
    │       └── index-*.css
    └── blockworld/          ← браузерная voxel-песочница Blockworld (single-file)
        ├── index.html
        └── THIRD_PARTY.md   ← атрибуция движка (MIT, derived from Voxelcraft)
```

Правило для содержимого внутри `templates/<any>/`: `index.html` — точка
входа, которую отдаёт веб-сервер; остальная структура (`assets/`, иконки,
манифесты) — произвольная, загрузчик копирует поддерево `path` целиком,
рекурсивно.

## Формат `manifest.json`

```json
{
  "manifest_version": 1,
  "updated_at": "2026-12-09T00:00:00Z",
  "templates": [
    {
      "id": "space-frontier",
      "name": "🚀 Space Frontier - Браузерная игра",
      "description": "Производственная сборка браузерной мини-игры Space Frontier (Vite + TypeScript)",
      "path": "installer/templates/templates/space-frontier",
      "version": "1.0.0",
      "enabled": true
    },
    {
      "id": "blockworld",
      "name": "🧱 Blockworld - Браузерная игра",
      "description": "Браузерная voxel-песочница: генерация мира, строительство, крафт и выживание (single-file, Three.js + JSZip, собственный брендинг)",
      "path": "installer/templates/templates/blockworld",
      "version": "1.0.0",
      "enabled": true
    }
  ]
}
```

| Поле | Обязательно | Правило |
|---|---|---|
| `id` | да | `A-Za-z0-9 _ . -`, не начинается со спец-символа, **не может состоять только из цифр** (зарезервировано под легаси `--template 1-11`, см. `installer/docs/COMPATIBILITY.md`) |
| `name` | да | Человекочитаемое имя для меню |
| `description` | да | Одна строка описания |
| `path` | да | Путь **от корня репозитория** (не от `installer/templates/`!) до папки шаблона. Без `..`, без ведущего `/` |
| `version` | да | Любая стабильная строка. Смена версии инвалидирует локальный кэш шаблона на серверах пользователей — используйте при правке содержимого существующего `id` |
| `enabled` | да | `true`/`false`. `false` — шаблон скрыт из меню, но файлы остаются в репозитории |
| `preview` | нет | Путь или URL до картинки-превью (пока не используется загрузчиком) |

## Как добавить новый шаблон

1. Создайте `installer/templates/templates/<ваш-id>/` и положите туда
   `index.html` + всё, что он подключает.
2. Добавьте объект в массив `templates` в `manifest.json` со всеми
   обязательными полями из таблицы выше.
3. Закоммитьте и запушьте в ветку `main`.
4. Готово — `selfsteal template` увидит новый шаблон при следующем
   обновлении кэша манифеста (или сразу — `--refresh-templates`).
   **Никаких изменений в `selfsteal.sh` не требуется.**

## Проверка перед пушем

```bash
jq empty installer/templates/manifest.json
jq '.templates[] | select(.enabled == true) | .id' installer/templates/manifest.json
```

## Происхождение шаблона `space-frontier`

Production-сборка (`npm run build`, т.е. `tsc --noEmit && vite build`) из
собственного проекта Space Frontier (`package.json` → `space-frontier`,
Vite + TypeScript) — браузерной мини-игры, разработанной в этом же
рабочем каталоге. Используется как decoy-контент вместо текстового
шаблона: та же статическая HTML/JS/CSS выдача, но интерактивная. Vite
собирает её с `base: './'`, поэтому все пути к `assets/` в `index.html`
относительные и не зависят от того, под каким путём сервер её раздаёт.

Все 11 шаблонов исходного legacy-реестра (`10gag`, `convertit`,
`converter`, `downloader`, `filecloud`, `games-site`, `modmanager`,
`speedtest`, `YouTube`, `503-1`, `503-2`) в этот репозиторий **не**
перенесены — `--template 1`..`11` маршрутизируются через старый
легаси-путь (`download_template`/`TEMPLATE_FOLDERS`), не через манифест,
**но их фактическая загрузка сейчас не работает**: легаси-функции
(`download_via_git`/`_api`/`_curl_fallback`) были перенаправлены на
`installer/templates/templates/<folder>` в этом же репозитории, а там
размещён только `space-frontier` — для остальных 10 folder-ов файлов по
этому пути нет. Запрос такого id сейчас честно завершается ошибкой (см.
`download_template()`'s комментарий в `selfsteal.sh`), а не тихим
фоллбэком — это известный, пока не устранённый разрыв, см.
`installer/docs/COMPATIBILITY.md` §"Случайный выбор шаблонов".

## Происхождение шаблона `blockworld`

Самостоятельный single-file браузерный voxel-sandbox (генерация мира,
перемещение, строительство/разрушение блоков, инвентарь, крафт, выживание).
Движок — доработанная версия open-source проекта
[Voxelcraft](https://github.com/bridge-mind/voxelcraft) (MIT, автор
BridgeMind); полный текст лицензии и атрибуция — в
`templates/blockworld/THIRD_PARTY.md`, его нельзя удалять при копировании
шаблона. Оформление (название, логотип, палитра, тексты, разделы News/
Servers/Statistics) — собственное, без брендинга Minecraft. Зависимости
(Three.js r128, JSZip 3.10.1) грузятся с `cdnjs.cloudflare.com`; своего
backend нет. Протестировано вручную в реальном Chromium (генерация мира,
управление, добыча/постройка блоков, инвентарь, сохранение/загрузка через
`localStorage`) — см. отчёт в PR/коммите, добавляющем этот шаблон.
