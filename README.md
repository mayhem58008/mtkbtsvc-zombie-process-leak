# Windows 11: оперативная память «утекает» в никуда (зомби-процессы, MediaTek Bluetooth `mtkbtsvc`)

> **English TL;DR.** On Windows 11 26H2 (build 26300) the built-in scheduled task
> `\Microsoft\Windows\Flighting\FeatureConfig\GovernedFeatureUsageProcessing` can get stuck in a loop and start
> `taskhostw.exe` ~40 times per second. The MediaTek Bluetooth service `mtkbtsvc.exe` (driver 1.1044.0.556, MT7921)
> keeps a handle to every process and never closes it, so every exited process stays a **zombie** in the kernel.
> After a few hours: 150 000+ zombie processes, 700 000 handles in `mtkbtsvc`, RAM 97% used, while Task Manager's
> process list adds up to only ~4 GB. **Fix:** disable that task (and the `mtkbtsvc` service if you don't use
> Bluetooth), then reboot. Scripts in this repo diagnose and apply the fix; everything is reversible.

---

## Симптомы

- Через несколько часов работы память занята на 90–98%, ноутбук начинает лагать.
- В Диспетчере задач на вкладке «Процессы» всё вместе занимает всего несколько гигабайт, а в «Производительность → Память» занято 30 ГБ из 32.
- Растут «Невыгружаемый пул» (несколько ГБ при норме до 1 ГБ) и «Выделено» (commit).
- После перезагрузки всё нормально, потом снова растёт.

## Причина

Две ошибки, которые усиливают друг друга:

1. **Зациклилось системное задание Windows** `\Microsoft\Windows\Flighting\FeatureConfig\GovernedFeatureUsageProcessing` (библиотека `fcon.dll`, Windows Feature Config). Планировщик запускает `taskhostw.exe` **30–45 раз в секунду**.
2. **Служба MediaTek Bluetooth `mtkbtsvc.exe`** открывает дескриптор (handle) на каждый новый процесс и никогда его не закрывает. Процесс завершается, но не может исчезнуть из ядра и остаётся «зомби», который продолжает занимать память.

Что было измерено на реальном ноутбуке:

| Показатель | Значение |
|---|---|
| Работающих процессов | 267 |
| Объектов процессов в ядре (живые + зомби) | **167 819** |
| Дескрипторов у `mtkbtsvc` | **699 266** (≈4 на каждый зомби) |
| Запусков `taskhostw.exe` | ~44 в секунду |
| Память | 30,8 из 31,3 ГБ (98%), процессы при этом ≈ 4,5 ГБ |

После отключения задания запуски упали с ~44 до 0,3 в секунду. После отключения службы Bluetooth и перезагрузки память держится на уровне ≈ 39%, невыгружаемый пул ≈ 0,5 ГБ.

## Быстрое исправление

> Нужен PowerShell **от имени администратора**: Win + X → «Терминал (администратор)».

1. Скачайте репозиторий (Code → Download ZIP) и распакуйте в любую папку.
2. В терминале администратора перейдите в эту папку:
   ```powershell
   cd "C:\путь\к\папке"
   ```
3. Примените исправление:
   ```powershell
   # Только отключить зацикленное задание (Bluetooth продолжит работать):
   powershell -ExecutionPolicy Bypass -File .\apply-fix.ps1

   # Если Bluetooth не нужен: ещё и запретить запуск службы mtkbtsvc (утечка исчезнет полностью):
   powershell -ExecutionPolicy Bypass -File .\apply-fix.ps1 -DisableBluetoothService
   ```
4. **Перезагрузите компьютер.** Накопившиеся зомби уйдут только после перезагрузки.

Отменить всё: `powershell -ExecutionPolicy Bypass -File .\undo-fix.ps1`

> ⚠️ **Не перезапускайте службу `mtkbtsvc`** (`Restart-Service mtkbtsvc`), когда зомби уже накопилось много.
> Windows начнёт разом уничтожать сотни тысяч процессов и может зависнуть на 5+ минут. Перезагрузка надёжнее.

## Пошаговая диагностика

Если хотите сначала убедиться, что у вас та же проблема, запускайте скрипты по порядку. Все они **только читают** систему (кроме `fixtask.ps1`, о нём ниже). Отчёты сохраняются рядом со скриптами в файлы `*-report-*.txt`.

### Шаг 1. Куда уходит память - `memcheck.ps1`
```powershell
powershell -ExecutionPolicy Bypass -File .\memcheck.ps1
```
Аналог PoolMon без установки WDK. Показывает:
- разбивку памяти: пулы ядра, процессы, «необъяснённый» остаток;
- топ тегов пулов ядра с числом выделений и освобождений;
- какой драйвер `.sys` содержит самый «тяжёлый» тег.

**Признаки этой проблемы:**
- `Process objects in kernel` в сотни раз больше, чем `Processes (Get-Process)`;
- у `mtkbtsvc` сотни тысяч дескрипторов в списке «Top 10 processes by handles»;
- у тегов `Proc`, `MiP2`, `Job `, `PsIn`, `SeDt` огромное число `Outstanding`.

### Шаг 2. Кто запускает процессы - `spawnwatch.ps1` (администратор)
```powershell
powershell -ExecutionPolicy Bypass -File .\spawnwatch.ps1
```
30 секунд записывает все запуски процессов и их родителей, а также сколько за это время прибавилось зомби и дескрипторов у `mtkbtsvc`.

**Признак:** сотни запусков `taskhostw.exe` от `svchost.exe [service: Schedule]`.

### Шаг 3. Какое задание виновато - `findtask.ps1` (администратор)
```powershell
powershell -ExecutionPolicy Bypass -File .\findtask.ps1
```
Показывает задания Планировщика, которые запускались в последнюю минуту или работают прямо сейчас: их DLL, триггеры, настройки.

### Шаг 4. Проверка и отключение виновника - `fixtask.ps1` (администратор, ⚠️ меняет настройки)
```powershell
powershell -ExecutionPolicy Bypass -File .\fixtask.ps1
```
Меряет частоту запусков `taskhostw.exe`. Затем **по очереди отключает на 10 секунд** каждое подозрительное задание и меряет снова. Если запуски упали хотя бы в 4 раза, это задание остаётся отключённым и скрипт выводит команду для отмены. Остальные задания сразу включаются обратно.

### Шаг 5. Проверка результата
Снова запустите `spawnwatch.ps1`. Норма - меньше одного запуска в секунду, и почти не растут `Process objects in kernel` и дескрипторы `mtkbtsvc`. Затем перезагрузитесь.

## Дополнительные инструменты

| Скрипт | Что делает |
|---|---|
| `syscheck.ps1` (администратор) | Аудит системы, только чтение. Состояние и исключения Defender, история угроз. Автозапуск, задания, службы и драйверы с проверкой цифровой подписи. Скрытое закрепление (WMI-подписки, Winlogon, IFEO, AppInit). Сеть (hosts, прокси, DNS, порты). Журналы за 14 дней (сбросы видеодрайвера, BSOD, WHEA, ошибки диска, падения программ). Здоровье SSD. |
| `flashwatch.ps1` (администратор) | Ловит «мелькания» на экране: пишет каждый запуск процесса и смену активного окна с точностью до 0,1 с. Нажмите **Enter** сразу после мелькания, чтобы поставить метку, и **Q**, чтобы остановить. |

## Все скрипты

| Файл | Права | Меняет систему? |
|---|---|---|
| `memcheck.ps1` | обычные (если пулы не читаются, нужен администратор) | нет |
| `spawnwatch.ps1` | администратор | нет |
| `findtask.ps1` | администратор | нет |
| `fixtask.ps1` | администратор | **да**: отключает найденное задание |
| `apply-fix.ps1` | администратор | **да**: задание и, по флагу, служба `mtkbtsvc` |
| `undo-fix.ps1` | администратор | **да**: возвращает всё обратно |
| `syscheck.ps1` | администратор | нет |
| `flashwatch.ps1` | администратор | нет |

Ручные команды вместо скриптов:
```powershell
# отключить / включить задание
Disable-ScheduledTask -TaskPath '\Microsoft\Windows\Flighting\FeatureConfig\' -TaskName 'GovernedFeatureUsageProcessing'
Enable-ScheduledTask  -TaskPath '\Microsoft\Windows\Flighting\FeatureConfig\' -TaskName 'GovernedFeatureUsageProcessing'

# запретить / вернуть службу Bluetooth MediaTek
Set-Service mtkbtsvc -StartupType Disabled
Set-Service mtkbtsvc -StartupType Automatic; Start-Service mtkbtsvc
```

## Где проверено

- Acer Nitro ANV15-41 (AMD Ryzen 7 7735HS, RTX 4060, 32 ГБ DDR5), BIOS V1.52
- Windows 11 Pro 26H2, сборка 26300
- MediaTek Wi-Fi 6 MT7921 / Bluetooth MT7921, драйвер Bluetooth 1.1044.0.556 (последний на сайте Acer на момент проверки)

Другие ноутбуки с адаптерами MediaTek MT79xx (Acer, ASUS, Lenovo, HP) и та же сборка Windows, вероятно, затронуты так же. Шаги 1–3 покажут, ваш ли это случай.

## Важно

- Отчёты `*-report-*.txt` и `flashwatch-log-*.txt` содержат сведения о вашем компьютере: имя пользователя, пути, список программ. Они уже исключены в `.gitignore`, **не публикуйте их**.
- Отключение `GovernedFeatureUsageProcessing` выключает только сбор статистики по экспериментальным функциям Windows. На работу системы это не влияет. Когда Microsoft выпустит исправление, задание можно включить обратно (`undo-fix.ps1`).
- Скрипты предоставляются «как есть». Перед запуском прочитайте код: он короткий и прокомментирован.
