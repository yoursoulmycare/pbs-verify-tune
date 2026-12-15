# Changelog / История изменений

All notable changes to this project will be documented in this file.
Все значимые изменения в этом проекте будут документироваться в этом файле.

## [2.0.0] - 2026-12-15

Major release: the tuning workflow was rebuilt from a config-file-driven benchmark into a CLI tool with a real preflight and a defensible methodology. Breaking changes to the interface and to how authentication is handled.

### English
**Breaking:**
- **Authentication configuration removed** (`PBS_USER`, `PBS_PASSWORD`, `PBS_TOKEN_NAME`, `PBS_FINGERPRINT` are gone). Running as root on the PBS host, `proxmox-backup-debug` authenticates automatically via a root@pam ticket (`connect_to_localhost()` in the PBS client). Existing configs keep working — the stale keys are simply ignored.
- **New interface precedence:** defaults < optional config file < CLI arguments < interactive prompts (TTY only). `pbs-verify-tune.conf` is now optional; every setting has a GNU-style flag (`--datastore`, `--snapshot`, `--namespace`, `--runs`, `--max-readers`, `--cache-mode`, `--recommend-mode`, `--timeout`, `--probe-oversubscription`, `--check-only`, `--version`, `-h/--help`, both `--opt value` and `--opt=value` forms). Missing required values are requested interactively.

**Added:**
- **Real preflight** (runs for both `--check-only` and normal start): PBS ≥ 4.1 check via the API, datastore existence, snapshot existence (aborts with a list of available snapshot times if missing), and a warning about other running PBS tasks (with their types).
- **Cache modes** `cold|warm|both` (`--cache-mode`): cold runs drop caches before every run; warm runs measure the theoretical maximum with intact caches; `both` runs each step cold+warm and reports both.
- **Recommendation driver** (`--recommend-mode`, only meaningful in `both`): `cold` (default; the disk-bound optimum — the smallest config reaching 98% of the cold peak) or `warm` (the cache-resident optimum — the smallest config reaching 98% of the warm peak; on a disk-bound datastore this never hurts cold throughput and scales thread counts with the CPU up to the logical core count). The reader-scan baseline and the worker fallback now use the logical core count as well.
- **ZFS/S3/virtualized cache diagnostics:** the preflight reports the datastore filesystem and warns when cold runs cannot force physical reads (ZFS ARC survives `drop_caches`; S3 has no local cache to drop; VM/network filesystems — virtiofs/9p/NFS/CIFS/SMB/SSHFS — mean the guest-side `drop_caches` cannot clear the host's cache, e.g. the PVE host's ZFS ARC). ZFS detection accepts versioned names (`zfs-2.x.y`) from both `df -T` and `findmnt`.
- **Oversubscription probe** (`--probe-oversubscription`): informational control points beyond the plateau (2×/4×/MAX_THREADS, deduped, reusing existing result files) showing what oversubscription does to throughput.
- **Merge-safe apply command:** the suggested `datastore update --tuning ...` command now merges the recommended readers/workers into the datastore's existing tuning string instead of replacing it (PBS `--tuning` replaces the whole string).
- **Aggregated metrics:** every `verified X/Y MiB in Z s` line of a task log (one per index/archive of a snapshot) is summed, so multi-archive snapshots are no longer undercounted. Per-run output shows verified MiB, total time, read speed and decode speed.
- **Readable run output:** each cache-mode block starts with a colored header (`── [cold] runs — cache dropped before each run ──`), and the `[cold]`/`[warm]` tag on every run line is color-coded, so cold/warm blocks are easy to tell apart in long logs.
- **Safe interrupt handling:** on Ctrl-C/termination the running verify task is stopped (`proxmox-backup-manager task stop`) and the background `iostat` is killed; task polling has a configurable `TASK_TIMEOUT` safety timeout.

**Changed:**
- **Thread counts clamped to 1–32 everywhere** (hard PBS limit): phase scans, phase-1 baseline, fallbacks and the final recommendation.
- **Failed runs are no longer treated as measurements:** a step with zero successful runs is skipped and counted separately (3 consecutive failures stop the phase with a clear message), eliminating false "plateau detected" reports after API/task errors.
- **Invalid config values** (`RUNS_PER_STEP`, `MAX_READERS`, `CACHE_MODE`, `RECOMMEND_MODE`, `TASK_TIMEOUT`) are validated with clear warnings; unknown CLI options are now rejected instead of ignored.
- **README (EN/RU):** removed the "cold reads on any storage backend" guarantee (not true for ZFS/S3/remote backends); the methodology is now backed by a real citation (the Proxmox developer benchmark methodology that drops caches before verify tests — Christian Ebner, pbs-devel); added PBS 4.1 references and documentation for the new options.

**Fixed:**
- **Interactive console sessions are excluded from the "other running tasks" counter** — the PBS web shell runs as task type `termproxy` (shown as "Console" in the web UI); both `console` and `termproxy` are ignored now, and the types of counted tasks are shown in the warning.
- **Snapshot existence check understands the real PBS 4.x snapshots API response** (numeric epoch `backup-time` fields, flattened group fields), and treats an empty `{"data":[]}` as "group not found" with a list of the real groups.
- **Missing snapshots abort mid-run instead of burning all remaining runs;** a snapshot removed during the run is caught after the first such run. The script exits fatally (no fake recommendation) when no step produced usable data.
- **Snapshot-lock skips get a targeted message:** `SKIPPED: ... could not acquire snapshot lock` now explains that another job (backup/prune/verify) is holding the snapshot.

### Русский
Мажорный релиз: процесс подбора tune-параметров переработан из конфиг-бенчмарка в CLI-инструмент с настоящим preflight и защищаемой методикой. Есть ломающие изменения интерфейса и способа аутентификации.

**Ломающие:**
- **Конфигурация аутентификации удалена** (`PBS_USER`, `PBS_PASSWORD`, `PBS_TOKEN_NAME`, `PBS_FINGERPRINT` больше не используются). При запуске от root на хосте PBS `proxmox-backup-debug` авторизуется автоматически билета root@pam (`connect_to_localhost()` в клиенте PBS). Старые конфиги продолжают работать — устаревшие ключи просто игнорируются.
- **Новый приоритет интерфейса:** значения по умолчанию < необязательный конфиг-файл < аргументы командной строки < интерактивные вопросы (только при TTY). `pbs-verify-tune.conf` теперь необязателен; для каждой настройки есть GNU-ключ (`--datastore`, `--snapshot`, `--namespace`, `--runs`, `--max-readers`, `--cache-mode`, `--recommend-mode`, `--timeout`, `--probe-oversubscription`, `--check-only`, `--version`, `-h/--help`, обе формы `--opt value` и `--opt=value`). Недостающие обязательные значения запрашиваются интерактивно.

**Добавлено:**
- **Настоящий preflight** (и для `--check-only`, и при обычном запуске): проверка PBS ≥ 4.1 через API, существование датастора, существование снапшота (прерывает со списком доступных времён, если его нет) и предупреждение о других запущенных задачах PBS (с их типами).
- **Режимы кэша** `cold|warm|both` (`--cache-mode`): холодные прогоны сбрасывают кэш перед каждым запуском; тёплые измеряют теоретический максимум при неповреждённом кэше; `both` гоняет каждый шаг cold+warm и показывает обе метрики.
- **Драйвер рекомендации** (`--recommend-mode`, осмыслен только в `both`): `cold` (по умолчанию; оптимум по диску — минимальная конфигурация, достигающая 98% холодного пика) или `warm` (оптимум по кэшу — минимальная конфигурация, достигающая 98% тёплого пика; на дисково-ограниченном датасторе это не вредит холодному пропусканию, а число потоков масштабируется с CPU до логических ядер). Якорь скана readers и запасной вариант воркеров теперь тоже берутся из логических ядер.
- **Диагностика кэша ZFS/S3/виртуализации:** preflight сообщает файловую систему датастора и предупреждает, когда «холодные» прогоны не могут заставить читать с физики (ZFS ARC выживает после `drop_caches`; у S3 нет локального кэша; в VM и на сетевых ФС — virtiofs/9p/NFS/CIFS/SMB/SSHFS — гостевой `drop_caches` не может очистить кэш хоста, например ZFS ARC на хосте PVE). ZFS-детекция принимает имена с версией (`zfs-2.x.y`) и из `df -T`, и из `findmnt`.
- **Проба переподписки** (`--probe-oversubscription`): информационные контрольные точки за плато (2×/4×/MAX_THREADS, без дублей, переиспользуют готовые файлы результатов), показывающие, что переподписка делает с пропускной способностью.
- **Merge-safe apply-команда:** предлагаемая команда `datastore update --tuning ...` теперь вливает рекомендованные readers/workers в существующую tuning-строку датастора, а не заменяет её (PBS `--tuning` заменяет строку целиком).
- **Агрегированные метрики:** все строки `verified X/Y MiB in Z s` в логе задачи (по одной на каждый индекс/архив снапшота) суммируются — многоархивные снапшоты больше не недосчитываются. Вывод по прогону показывает МиБ, общее время, скорость чтения и скорость декода.
- **Читаемый вывод прогонов:** каждый блок режима кэша начинается с цветного заголовка («── [cold] runs — cache dropped before each run ──»), а тег `[cold]`/`[warm]` в строках прогонов окрашен — блоки легко различимы в длинных логах.
- **Безопасное прерывание:** при Ctrl-C/завершении текущая задача верификации останавливается (`proxmox-backup-manager task stop`), фоновый `iostat` убивается; у поллинга статуса есть настраиваемый тайм-аут `TASK_TIMEOUT`.

**Изменено:**
- **Число потоков везде ограничено 1–32** (жёсткий лимит PBS): сканы фаз, якорь фазы 1, fallback'и, итоговая рекомендация.
- **Провалившийся прогон больше не считается замером:** шаг без успешных прогонов пропускается и считается отдельно (3 неудачи подряд — остановка фазы с понятным сообщением); исчезли ложные «plateau detected» после ошибок API/задач.
- **Невалидные значения конфига** (`RUNS_PER_STEP`, `MAX_READERS`, `CACHE_MODE`, `RECOMMEND_MODE`, `TASK_TIMEOUT`) проверяются с понятными предупреждениями; неизвестные аргументы CLI теперь отклоняются, а не игнорируются.
- **README (EN/RU):** убрано обещание «холодное чтение на любом бэкенде» (неверно для ZFS/S3/удалённых); методика подкреплена реальной ссылкой (методика разработчиков Proxmox со сбросом кэша перед тестами верификации — Christian Ebner, pbs-devel); добавлены ссылки PBS 4.1 и описание новых параметров.

**Исправлено:**
- **Интерактивные консоли исключены из счётчика «другие запущенные задачи»** — веб-shell PBS работает как тип задачи `termproxy` (в web UI — «Console»); теперь игнорируются и `console`, и `termproxy`, а в предупреждении показываются типы учёных задач.
- **Проверка существования снапшота понимает реальный ответ snapshots API PBS 4.x** (числьные epoch-поля `backup-time`, развёрнутые поля группы) и трактует пустой `{"data":[]}` как «группа не найдена» со списком реальных групп.
- **Несуществующий снапшот прерывает выполнение посреди прогона** вместо сжигания всех оставшихся прогонов; удаление снапшота во время прогона ловится после первого такого прогона. Скрипт завершается с фатальной ошибкой (без фейковой рекомендации), если ни один шаг не дал данных.
- **Пропуск из-за блокировки снапшота получил точечное сообщение:** `SKIPPED: ... could not acquire snapshot lock` теперь объясняет, что снапшот удерживает другая задача (бэкап/prune/верификация).

## [1.1.0] - 2026-12-07

### English
**Added:**
- **Time Metrics:** The script now calculates and outputs **Median Time** and **Max Time** alongside speed metrics. Time is often a more reliable indicator when chunk sizes fluctuate.
- **Developer Methodology:** Drops RAM caches (`sync && echo 3 > /proc/sys/vm/drop_caches`) before every run to ensure accurate "cold" reads from physical disks.

**Changed:**
- **Robust Statistics:** Replaced Average Speed with **Median (P50)** and **Minimum** speed. The script now calculates the Median to determine performance gains, making it immune to random disk spikes or drops.
- **Accurate Plateau Detection:** Compares each new iteration against the **absolute peak speed (`max_bw`)** found so far, rather than just the previous run. This prevents false resets if performance dips and slightly recovers without reaching a new high.
- **Async Polling:** Maintained the asynchronous `UPID` polling to prevent the script from hanging on long-running tasks and to reliably fetch task logs.

### Русский
**Добавлено:**
- **Метрики времени:** Скрипт теперь вычисляет и выводит **Медианное время** и **Максимальное время** наряду со скоростью. Время часто является более надежным показателем при колебаниях размера чанков.
- **Методика разработчиков:** Сброс кеша RAM (`sync && echo 3 > /proc/sys/vm/drop_caches`) перед каждым замером для обеспечения точного чтения с физических дисков («холодный» старт).

**Изменено:**
- **Устойчивая статистика:** Средняя скорость заменена на **Медиану (P50)** и **Минимум**. Скрипт использует медиану для расчета прироста производительности, что защищает от случайных всплесков или провалов диска.
- **Точное определение плато:** Каждый новый замер сравнивается с **абсолютным пиком скорости (`max_bw`)**, найденным за все время, а не только с предыдущим запуском. Это предотвращает ложные сбросы счетчика, если производительность просела, а затем немного восстановилась, не достигнув нового максимума.
- **Асинхронный опрос:** Сохранен асинхронный опрос `UPID`, чтобы скрипт не зависал на длительных задачах и мог надежно получать логи.

## [1.0.0] - 2026-12-06
- Initial release. Used Average speed, no cache dropping, and basic `proxmox-backup-debug api create` execution.
- Первый публичный релиз. Использовалась средняя скорость, без сброса кеша, с базовым вызовом `proxmox-backup-debug api create`.