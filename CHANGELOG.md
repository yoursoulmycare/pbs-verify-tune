# Changelog / История изменений

All notable changes to this project will be documented in this file.
Все значимые изменения в этом проекте будут документироваться в этом файле.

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