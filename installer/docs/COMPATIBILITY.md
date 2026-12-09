# Совместимость нового загрузчика со старым интерфейсом выбора шаблонов

> **Обновлено на этапе 3/4.** Интеграция уже выполнена — `selfsteal.sh`
> реально подключает `installer/lib/*.sh` (см. `installer/docs/AUDIT.md`
> §7-9). Старый интерфейс выбора шаблона продолжает работать полностью без
> изменений:

- `--template <значение>` — принимает и число `1`..`11` (легаси-реестр), и
  строковый id из манифеста, если репозиторий шаблонов настроен;
- интерактивное меню `template_command`/`show_template_options` —
  пункты `1`..`11`, `v`, `k`, `r` не изменились; строки манифеста (если он
  настроен и доступен) дорисовываются отдельным блоком ниже;
- реестр `TEMPLATE_FOLDERS`/`TEMPLATE_NAMES` — не удалён, остаётся
  единственным источником, пока `TEMPLATES_REPO`/`TEMPLATES_GIT_URL` не
  заданы.

Этот документ фиксирует конкретный механизм, которым это гарантировано
(не "пока работает", а доказано тестами), и дополнен ниже контрактом
совместимости версий самих библиотек (этап 4).

## Проблема

Старый интерфейс принимает **только цифры** `1`..`11` — ни интерактивное
меню, ни `--template` никогда не порождали ничего другого. Если манифест
нового репозитория сможет публиковать id вида `"7"` или `"11"`, то при
совместной работе обоих источников шаблонов будет невозможно понять,
какой выбор имел в виду пользователь: старый пункт меню №7 или новый
шаблон с id `"7"`.

## Решение: непересекающиеся пространства идентификаторов — по построению

`tpl_validate_manifest` **отвергает любой манифест, где у шаблона id
состоит только из цифр** (`installer/lib/template_loader.sh`, проверка
через `_tpl_id_is_legacy_numeric`). Это не соглашение "пожалуйста, не
делайте так" — это жёсткая проверка: такой манифест не пройдёт валидацию
и не будет принят загрузчиком вообще, независимо от того, кто его
опубликовал.

Следствие: **любой id, который когда-либо легально попадёт в манифест,
гарантированно отличим** от старого числового выбора `1`..`11` простой
проверкой `tpl_is_legacy_choice()`:

```bash
tpl_is_legacy_choice() {
    [[ "$1" =~ ^[0-9]+$ ]]   # true  -> это старый числовой выбор
}                             # false -> это (потенциальный) id манифеста
```

Проверено тестом: `installer/tests/test_template_loader.sh`, секция
`tpl_is_legacy_choice`, и отдельным фикстурным манифестом
`manifest_numeric_id.json`, который `tpl_validate_manifest` обязан
отвергнуть (проверяется в том же файле и в интеграционном тесте).

## Точка интеграции — как это реализовано сейчас

`template_command` (`selfsteal.sh`): ветка `[1-9]|10|11)` в `case`
осталась буквально как была; добавлена только ветка `*)`, которая при
непопадании в легаси-числа пробует `tpl_resolve` против настроенного
манифеста:

```bash
case "$choice" in
    [1-9]|10|11) ... apply_template_and_restart "$choice" ... ;;  # не изменилось
    v|V|k|K|r|R|0) ... ;;                                          # не изменилось
    *)
        if [ "$TEMPLATE_LOADER_AVAILABLE" = true ] && fetch_templates_manifest \
            && tpl_resolve "$TEMPLATES_MANIFEST_FILE" "$choice" 2>/dev/null; then
            apply_template_and_restart "$choice"
        else
            log_error "Invalid option!"
        fi
        ;;
esac
```

`apply_template_and_restart`/`download_selected_template` маршрутизируют
на `download_template` (легаси) или `tpl_download` (манифест) через
`tpl_is_legacy_choice` — реализация в `installer/docs/AUDIT.md` §2.2 и
`selfsteal.sh` (`download_selected_template`). `--template <значение>`
принимает оба вида значений той же регуляркой
(`^[A-Za-z0-9][A-Za-z0-9_.-]*$`), числовая и строковая ветка различаются
на этапе резолва, не парсинга аргумента.

Меню (`show_template_options`) дорисовывает строки `tpl_list` **после**
существующих `1`..`11`, без пересечения номеров/id. Старые числовые
пункты не перенумерованы и не удалены.

## Что это даёт

- Авторы репозитория шаблонов не могут *случайно* создать коллизию —
  `tpl_validate_manifest` отклоняет чисто цифровой `id` на этапе
  валидации, с понятной причиной, задолго до того, как это стало бы
  проблемой пользователя установщика (тест:
  `manifest_numeric_id.json` в обоих тестовых наборах).
- Объём правки в `selfsteal.sh` для подключения реального репозитория —
  заполнить 3 переменные конфигурации (`TEMPLATES_REPO`/`_REF`/
  `_MANIFEST_PATH`), ничего в диспетчеризации менять не нужно — она уже
  рассчитана на оба источника одновременно.

---

## Совместимость версий библиотек (`installer/lib/*.sh`) — этап 4

Отдельная, более узкая проблема: не "легаси vs манифест id", а "что если
`selfsteal.sh` и файлы в `installer/lib/` разошлись по версии" (например,
после неполного ручного обновления, или если кто-то скопировал новый
`selfsteal.sh` поверх старой установки без `installer/`).

### Контракт

Каждая библиотека объявляет целочисленную константу — версию **контракта
вызовов**, а не версию релиза:

| Файл | Константа |
|---|---|
| `installer/lib/template_loader.sh` | `TEMPLATE_LOADER_API_VERSION` |
| `installer/lib/caddy_generator.sh` | `CADDY_GENERATOR_API_VERSION` |

`selfsteal.sh` объявляет, какую версию каждого контракта он написан
против: `SELFSTEAL_REQUIRES_TEMPLATE_LOADER_API`,
`SELFSTEAL_REQUIRES_CADDY_GENERATOR_API`. Сразу после `source` каждой
библиотеки значения сравниваются (точное равенство, не `>=` — контракт
либо совпадает, либо нет).

**При несовпадении:**
- печатается конкретное предупреждение (какой файл, какая версия есть,
  какая нужна, что делать: `$APP_NAME update`);
- соответствующая подсистема помечается недоступной
  (`TEMPLATE_LOADER_AVAILABLE=false` / `CADDY_GENERATOR_AVAILABLE=false`)
  — установщик **не** пытается угадать, какая часть нового контракта
  всё же совместима; он просто не использует библиотеку вообще;
- всё продолжает работать на уже существующих fallback-путях (легаси
  реестр шаблонов 1-11; инлайн-генерация Caddyfile внутри
  `create_caddy_config`, байт-в-байт как в v2.11.2).

Когда бампать: **только** при изменении сигнатуры/семантики функции,
которую `selfsteal.sh` вызывает напрямую (`tpl_init`, `tpl_resolve`,
`tpl_download`, `tpl_list`, `tpl_meta`, `tpl_is_legacy_choice`,
`caddy_render_caddyfile`, `caddy_render_compose`,
`caddy_write_caddyfile_safely`, `caddy_write_compose_safely`,
`docker_compose_validate`, `caddy_backup_file`, `caddy_restore_backup`).
Внутренние изменения (новая проверка внутри `tpl_validate_manifest`,
рефакторинг `_tpl_http_get`) версию не меняют.

Проверено тестом (`test_selfsteal_integration.sh`, "library API version
compatibility gate"): копия `selfsteal.sh` + `installer/` в песочнице, с
искусственно завышенной `TEMPLATE_LOADER_API_VERSION` — подтверждено, что
`TEMPLATE_LOADER_AVAILABLE` становится `false`, на stderr есть "API
version", а `--version` всё равно отрабатывает (деградация, не падение).

---

## Случайный выбор шаблонов — АКТИВИРОВАНО для install_command

`pick_random_template()` (`selfsteal.sh`) is now called — via the
`resolve_random_template_choice()` helper — from `install_command`'s
default (no `--template`) path and its invalid/unresolvable-`--template`
fallback. This was activated as part of fixing a real production bug: the
default path used to pick purely from the legacy 1-11 registry regardless
of the manifest, so a fresh install could land on an old legacy template
(e.g. Convertit) instead of the manifest catalog's actual entry
(space-frontier) even when the manifest was perfectly reachable.

The interactive `r)` case in `template_command` deliberately still uses
ONLY `$((RANDOM % 11 + 1))` — see the comment right on that case. That is
intentionally unrelated to this activation, not an oversight.

**Схема (как работает):** манифест настроен и доступен и содержит хотя бы
один включённый шаблон → случайный id из него; иначе → легаси 1-11,
**с явным предупреждением** (не тихой деградацией) когда причина —
отсутствие/недоступность подсистемы манифеста (`TEMPLATE_LOADER_AVAILABLE
!= true`; `fetch_templates_manifest` само логирует причину для
"настроен, но недоступен"). Функция только **возвращает** id — установка
(и вся защита: валидация манифеста, path traversal, соответствие версии)
остаётся на `download_selected_template`/`tpl_download`, которые уже
отказывают при любой проблеме.

**Активационный чек-лист (как было написано изначально) — статус:**
1. ✅ реальный репозиторий шаблонов подключён и стабильно отработал через
   явный `--template <id>` без инцидентов (подтверждено при публикации
   `enj0y227/selfsteal`);
2. ❌ **намеренно НЕ реализовано** — явная инструкция для этой задачи была
   противоположной: при неудачном `tpl_download` для выбранного id не
   повторять попытку с другим id и не маскировать ошибку (в т.ч. фоллбэк-
   страницей) — показать понятную причину и завершить установку шаблона
   с ошибкой. См. `download_template()`'s комментарий в `selfsteal.sh` для
   инцидента, который к этому привёл (стейл `cwd` в `download_via_git`
   ломал все три легаси-метода подряд, а фоллбэк-страница маскировала
   это как успех);
3. ✅ снято — каталог манифеста сейчас содержит только собственный шаблон
   (`space-frontier`), не открыт для чужих PR.

**Known gap, discovered while fixing the above (not addressed by this
change — flagged for a separate decision):** the legacy
`download_via_git`/`download_via_api`/`download_via_curl_fallback`
functions were repointed, during the single-repo publish, to pull from
`installer/templates/templates/<folder>` in `enj0y227/selfsteal` — but
that path only ever hosts the ONE manifest-driven template
(`space-frontier`), not the other legacy folders (`convertit`,
`downloader`, etc.). An explicit `--template 2`..`11` (or the `r)` menu's
random legacy pick) will therefore currently fail to download — clearly,
per the fix above, not silently — until either those folders are restored
in the repo or the legacy functions are pointed at wherever they're
actually meant to be hosted.
