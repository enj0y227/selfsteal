# Совместимость нового загрузчика со старым интерфейсом выбора шаблонов

> **Обновлено после реального VPS-инцидента (manifest "не настроен",
> 10gag/Convertit выбирались заново).** Интерактивный выбор шаблона —
> меню `template_command`/`show_template_options`, случайный выбор (`r)`
> в меню и дефолтный путь `install_command`) — теперь **manifest-ONLY**.
> Легаси-реестр `TEMPLATE_FOLDERS`/`TEMPLATE_NAMES` (1-11) остаётся в
> коде не удалённым, но больше нигде не предлагается пользователю
> интерактивно — он доступен только явным `--template <1-11>` на
> командной строке (сознательная лазейка для обратной совместимости
> скриптов/автоматизации, не часть пользовательского интерфейса).

- `--template <значение>` — всё ещё принимает и число `1`..`11`
  (легаси-реестр, явный выбор на командной строке), и строковый id из
  манифеста;
- интерактивное меню `template_command`/`show_template_options` —
  легаси `1`..`11` **больше не отображаются и не принимаются**; меню
  показывает только строки манифеста; `v`/`k`/`r`/`0` остаются, но `r`
  теперь выбирает случайный id **из манифеста**, не из легаси-реестра;
- если манифест недоступен/невалиден/пуст, `template_command` и
  `install_command`'s дефолтный выбор **останавливаются с понятной
  диагностикой** (`_templates_report_unavailable`) — никакого тихого
  переключения на легаси-реестр.

Этот документ фиксирует конкретный механизм, которым это гарантировано
(не "пока работает", а доказано тестами), и дополнен ниже контрактом
совместимости версий самих библиотек.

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

`template_command` (`selfsteal.sh`): больше не имеет ветки
`[1-9]|10|11)` в `case` в смысле легаси-реестра — но плоское число
("1", "2", ...) всё равно принимается, просто означает теперь совсем
другое: **порядковый номер показа** в текущем меню, а не легаси-id и не
сам id манифеста. `show_template_options()` строит на каждой отрисовке
массив `_TEMPLATES_DISPLAY_IDS` (индекс 0 → "1)", индекс 1 → "2)", ...,
в порядке `tpl_list`) и печатает `N)` вместо `id)`; `case` разворачивает
число обратно в реальный id через этот массив **до** `tpl_resolve`.
`r)` зовёт `pick_random_template()` (манифест-only) вместо
`$((RANDOM % 11 + 1))`:

```bash
case "$choice" in
    v|V|k|K|0) ... ;;                 # не изменилось
    r|R)
        if random_pick="$(pick_random_template)" && [ -n "$random_pick" ]; then
            apply_template_and_restart "$random_pick"
        else
            _templates_report_unavailable
        fi
        ;;
    [1-9]|[1-9][0-9])
        # "1", "2", ... — порядковый номер из _TEMPLATES_DISPLAY_IDS,
        # НЕ легаси-id и не id манифеста напрямую.
        display_choice_id="${_TEMPLATES_DISPLAY_IDS[$((choice - 1))]:-}"
        if [ -n "$display_choice_id" ] && tpl_resolve "$TEMPLATES_MANIFEST_FILE" "$display_choice_id" 2>/dev/null; then
            apply_template_and_restart "$display_choice_id"
        else
            log_error "Invalid option!"
        fi
        ;;
    *)
        # Резерв: ввод реального id манифеста текстом напрямую (меню его
        # больше не показывает, но tpl_resolve всё равно его примет).
        if tpl_resolve "$TEMPLATES_MANIFEST_FILE" "$choice" 2>/dev/null; then
            apply_template_and_restart "$choice"
        else
            log_error "Invalid option!"
        fi
        ;;
esac
```

Важно: эта нумерация **только отображение** внутри `template_command`'s
цикла меню — id в самом манифесте (`space-frontier`) остаётся
нечисловым, как и требует `tpl_validate_manifest`/`_tpl_id_is_legacy_numeric`
(см. выше); `tpl_resolve`/`tpl_download` никогда не видят число "1", оно
разворачивается в реальный id раньше. `--template <1-11>` на командной
строке (`install_command`'s `FORCE_TEMPLATE`) — **отдельная, не
связанная система**: это явный легаси-id для `download_template()`, не
проходит через `_TEMPLATES_DISPLAY_IDS` вообще.

Перед входом в цикл меню `template_command` вызывает
`fetch_templates_manifest`; при неудаче — `_templates_report_unavailable`
и `return 1` сразу, меню даже не показывается (нет легаси-реестра,
которым можно было бы "подстраховаться").

`apply_template_and_restart`/`download_selected_template` маршрутизируют
на `download_template` (легаси) или `tpl_download` (манифест) через
`tpl_is_legacy_choice` — реализация в `installer/docs/AUDIT.md` §2.2 и
`selfsteal.sh` (`download_selected_template`). Эта маршрутизация
сохранена ради `--template <1-11>` на командной строке; `--template
<значение>` принимает оба вида значений той же регуляркой
(`^[A-Za-z0-9][A-Za-z0-9_.-]*$`), числовая и строковая ветка различаются
на этапе резолва, не парсинга аргумента.

`show_template_options()` теперь показывает **только** строки `tpl_list`
из манифеста, пронумерованные `1)`, `2)`, ... в порядке появления в
манифесте — ни id манифеста, ни цикл по легаси `1`..`11` в выводе больше
не фигурируют.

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
- Caddy generator falls back to the existing inline generation inside
  `create_caddy_config` (byte-for-byte as in v2.11.2); the template
  loader, however, no longer has an interactive-menu/default-install
  fallback to fall back TO — a version mismatch there now surfaces as
  the same hard stop + `_templates_report_unavailable` diagnosis as any
  other "library unavailable" case (an explicit `--template <1-11>` on
  the command line is still unaffected either way, since it never
  touches the manifest subsystem).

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

## Случайный выбор шаблонов — MANIFEST-ONLY, никакого легаси fallback

`pick_random_template()` (`selfsteal.sh`) is now the SOLE random-pick
implementation, called from BOTH `install_command`'s default/invalid-
`--template` path (via `resolve_random_template_choice()`) AND
`template_command`'s `r)` menu case. It no longer has a legacy-registry
branch at all: no manifest / unreachable manifest / zero enabled entries
→ prints nothing, returns 1. Callers MUST treat that as a hard stop
(`_templates_report_unavailable` + abort the template step/command), not
retry with a legacy id — this is the direct fix for the real VPS
incident where a fresh install kept landing on 10gag/Convertit because
the default pick never actually required the manifest to be reachable.

It deliberately does NOT download/verify the pick itself — that stays
the caller's job via `download_selected_template()`/`tpl_download`,
which already refuse to install anything invalid, and (separately) never
mask a failed download with a fallback/placeholder page — see
`download_template()`'s own comment in `selfsteal.sh` for the incident
(a stale `cwd` in `download_via_git`) that made that masking especially
dangerous: it hid three different download methods all failing at once.

## Почему "manifest не настроен" было неправильным диагнозом

`templates_manifest_configured()` раньше возвращало `false` одинаково
для двух *разных* причин: (a) `TEMPLATES_REPO`/`TEMPLATES_GIT_URL` оба
пустые (на практике почти невозможно — `TEMPLATES_REPO` по умолчанию
`enj0y227/selfsteal`), и (b) `TEMPLATE_LOADER_AVAILABLE != true`
(библиотека `installer/lib/template_loader.sh` не загрузилась). На
реальном VPS срабатывала именно причина (b), но сообщение звучало как
(a) — создавая впечатление, что репозиторий шаблонов "не настроен",
хотя на самом деле просто не загрузилась библиотека.

Два исправления:

1. **`_templates_self_heal_libs_once()`** — единая точка, которую
   проходят `templates_manifest_configured()` (а значит и
   `fetch_templates_manifest`/`templates_manifest_ready`/
   `pick_random_template`, все через неё): если библиотека не
   загрузилась при старте скрипта (`BASH_SOURCE`-относительный путь —
   верно для только что установленного `/usr/local/bin/selfsteal`, но
   не для разового запуска `bash selfsteal.sh` без `installer/` рядом),
   делается ОДНА попытка скачать её для этого запуска
   (`_ensure_installer_libs_available`), memoized через
   `_TEMPLATES_SELF_HEAL_TRIED`. Раньше этот bootstrap был вызван только
   внутри `install_command` — `template_command`/"Website Template
   Options" никогда не получал этого шанса, поэтому баг проявлялся
   именно там, даже после обновления `install_command`.
2. **`_templates_report_unavailable()`** — печатает конкретный диагноз
   (загрузилась ли библиотека и откуда её искали, значения
   `TEMPLATES_REPO`/`TEMPLATES_GIT_URL`/`TEMPLATES_REPO_REF`/
   `UPDATE_URL`, эффективный URL манифеста) и готовую команду `curl` для
   проверки с самого сервера — вместо одной общей фразы "не настроен".

`SELFSTEAL_DISABLE_LIBS_SELF_HEAL=true` — тестовый override (как
`SELFSTEAL_INSTALL_TARGET`), чтобы тесты могли симулировать "библиотека
недоступна" без реального сетевого запроса, который бы тихо всё исправил
и свёл симуляцию на нет. В продакшене не используется.

**Known gap (отдельный от этой задачи, не устранён здесь):** легаси-
функции `download_via_git`/`download_via_api`/`download_via_curl_fallback`
указывают на `installer/templates/templates/<folder>` в
`enj0y227/selfsteal`, но там лежит только `space-frontier` — остальные
10 legacy-папок (`convertit`, `downloader`, ...) туда не перенесены.
Явный `--template 2`..`11` с командной строки (единственный путь, где
легаси-id ещё достижим) сейчас честно завершается ошибкой загрузки, а не
тихо — это ожидаемо после фикса "не маскировать ошибку", но сама
нехватка хостинга остаётся нерешённой до отдельного решения.
