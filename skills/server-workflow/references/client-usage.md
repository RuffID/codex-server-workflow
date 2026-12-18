# Команды серверного клиента

Windows, PowerShell 7.5+. В `clientRepositoryPath` проверь `config.json` и файлы `client/server.ps1`, `client/Projects.ps1`, `client/Workflow.ps1`, `client/Connection.ps1`, `client/Operations.ps1`, `client/Storage.ps1`. При первом использовании на другом компьютере пользователь создаёт локальный config.json со schemaVersion 1 и пустым массивом repositories. Зависимости SSH.NET перечислены в Connection.ps1. Не скачивай пакеты автоматически.

Примеры ниже используют демонстрационные параметры. Вызывай клиент в отдельном процессе. В каждой команде подставляй проверенный абсолютный путь и полный путь текущего рабочего репозитория.

```powershell
$client = '<clientRepositoryPath>\client\server.ps1'
$repo = 'D:\Work\Example'
pwsh -NoProfile -File $client -Command Resolve -RepositoryPath $repo
```

Ответ JSON. При select-project повтори Resolve с выбранным `-Project ABC`, при select-server добавь выбранный `-Server PROD`. Сервер DEFAULT использует `ABC_SSH_*`, PROD использует `ABC_PROD_SSH_*`. Имена сервера и ключа начинаются с латинской буквы, далее только заглавные латинские буквы и цифры. DEFAULT зарезервирован для исходного формата. Для нового именованного сервера укажи его явно в Resolve. Перед сетевой операцией всегда указывай и проект, и сервер.

При unregistered после согласования запиши привязку в локальный config.json клиента, затем проверь её через Resolve.

```powershell
pwsh -NoProfile -File $client -Command Register -RepositoryPath $repo -Project MYSITE -Confirmed
```

## Отсутствующие настройки

Для пользователя составь блок PowerShell с фактическим префиксом из Resolve и только отсутствующими полями. Для ошибки missing-ИМЯ предложи заново задать только пустое поле. При некорректном значении сообщи имя и допустимый формат. Пароль вводится скрыто, но переменные Windows User хранятся открыто.

```powershell
[Environment]::SetEnvironmentVariable('ABC_PROD_SSH_HOST', (Read-Host 'Адрес сервера'), 'User')
[Environment]::SetEnvironmentVariable('ABC_PROD_SSH_PORT', (Read-Host 'Порт SSH'), 'User')
[Environment]::SetEnvironmentVariable('ABC_PROD_SSH_USER', (Read-Host 'Пользователь SSH'), 'User')
$password = Read-Host 'Пароль SSH' -AsSecureString
try {
    [Environment]::SetEnvironmentVariable('ABC_PROD_SSH_PASSWORD', [Net.NetworkCredential]::new('', $password).Password, 'User')
} finally {
    $password.Dispose()
    Remove-Variable password
}
```

## Автоматическая проверка ключа

Для нового сервера достаточно четырёх переменных. При первом разрешённом Read или подтверждённом Execute клиент получает отпечаток без передачи пароля и сохраняет его отдельно для каждой пары проект/сервер в локальной папке data/hostkeys. Повторное соединение с паролем допускается только при совпадении. Ранее настроенная переменная HOSTKEY остаётся дополнительным обязательным ограничением, если задана. Resolve и Prepare работают без сети.

Отдельный Fingerprint нужен для проверки без входа или сверки с ранее полученным в этом чате публичным отпечатком. Во втором случае обязательно добавь `-ExpectedFingerprint '<предыдущий SHA256:…>'`. При несовпадении ключ не записывается. Не отправляй эту команду повторно без параметра для обхода отказа.

```powershell
pwsh -NoProfile -File $client -Command Fingerprint -RepositoryPath $repo -Project ABC -Server PROD -ReadApproved
```

Статус pinned означает, что клиент запомнил ключ или подтвердил совпадение с сохранённым. Это не проверка пароля. После потери локальной папки с ключами защита первого подключения снова ограничена доверием первому ответу. Не очищай её.

## Диагностика

```powershell
pwsh -NoProfile -File $client -Command Read -RepositoryPath $repo -Project ABC -Server PROD -Action ContainerLogs -Name web -Lines 100 -ReadApproved
```

- Без имени доступны Uptime, Memory, Disk, Processes, Containers, ContainerStats.
- Для ContainerState, ContainerLogs и RestartContainer задай точное имя контейнера.
- Для ServiceState, ServiceLogs и RestartService задай базовое имя systemd без окончания .service.
- Для логов Lines от 1 до 500. При truncated вывод неполный. Клиент маскирует совпадения с реквизитами, поэтому отдельные строки и цифры могут быть искажены. Не считай вывод проверенным на отсутствие других секретов.
- При host-key-mismatch остановись, попроси владельца проверить причину смены. При ssh-failed не подбирай параметры, при ssh-dependency-missing сообщи о необходимости подготовить локальный кеш NuGet. Не обходи отказ.

Для Containers, ContainerStats, ContainerState и ContainerLogs после docker-socket-permission-denied клиент повторяет ту же команду с `sudo -n --` и возвращает usedSudo. Только при sudo-password-required допускается одна автоматическая попытка через `/usr/bin/sudo -k -S` с паролем этой SSH-сессии через stdin. При sudo-auth-failed, sudo-terminal-required, sudo-denied или иной ошибке не повторяй попытки и не запрашивай пароль. Повышение не применяется к Prepare и Execute.

## Диск и память

Используй Read с явной целью и разрешением на чтение. Новые команды не повышают права. При отказе остановись.

```powershell
pwsh -NoProfile -File $client -Command Read -RepositoryPath $repo -Project ABC -Server PROD -Action DiskUsage -Name Var -ReadApproved
pwsh -NoProfile -File $client -Command Read -RepositoryPath $repo -Project ABC -Server PROD -Action DockerDisk -ReadApproved
pwsh -NoProfile -File $client -Command Read -RepositoryPath $repo -Project ABC -Server PROD -Action BackupFiles -Name sql1 -ReadApproved
pwsh -NoProfile -File $client -Command Read -RepositoryPath $repo -Project ABC -Server PROD -Action SqlMemoryLimits -Name sql1 -ReadApproved
```

- DiskUsage использует GNU du с глубиной 1 в пределах одного раздела. Допустимы Root, Var, Log, Docker, Opt и Home для /, /var, /var/log, /var/lib/docker, /opt и /home. На большом разделе возможен тайм-аут. Начинай с Disk и DockerDisk.
- DockerDisk показывает использование места и оценку очистки через docker system df. DockerImages перечисляет образы. Не суммируй размеры общих слоёв.
- BackupFiles показывает байты и имена обычных файлов вида `backup_Project_2026.01.31_180000.bak` непосредственно в /var/opt/mssql/backups внутри контейнера. Нужен GNU find. Проверь принадлежность копий проекту, полноту вывода и возможную маскировку.
- ContainerMemory с именем контейнера показывает настройки Docker в байтах. Нулевой memoryBytes означает отсутствие отдельного лимита Docker. ContainerStats показывает текущее потребление.
- SqlMemoryLimits с именем контейнера читает только MSSQL_MEMORY_LIMIT_MB и memory.memorylimitmb из секции [memory] файла /var/opt/mssql/mssql.conf. Нужны sh и awk. unset означает отсутствие явно заданного значения. Эти параметры и min/max server memory внутри SQL Server проверяются раздельно.

### Проверка пользователем в отдельном терминале

Агент не выполняет SqlMemory. Пользователь сам запускает команду в интерактивном PowerShell вне сессии Codex, с проверенными путями, именем контейнера и собственной учётной записью SQL с правом чтения настроек. Согласие на SSH не разрешает агенту вход в БД.

```powershell
pwsh -NoProfile -File $client -Command SqlMemory -RepositoryPath $repo -Project ABC -Server PROD -Name sql1 -ReadApproved
```

После проверки SSH клиент скрыто запрашивает логин и пароль SQL и передаёт их через stdin в выбранный контейнер. Используй только доверенный контейнер. Пароль доступен процессу sqlcmd в его окружении на время запроса. Поддерживаются /opt/mssql-tools18/bin/sqlcmd и /opt/mssql-tools/bin/sqlcmd. Соединение идёт на localhost внутри контейнера с доверием локальному сертификату. Клиент возвращает только configuredMB и inUseMB для min и max. При отсутствии sqlcmd пользователь может выполнить этот запрос в SSMS самостоятельно.

```sql
SELECT name, value, value_in_use FROM sys.configurations
WHERE name IN ('min server memory (MB)', 'max server memory (MB)');
```

## Системный журнал

Проверяй объём постоянного журнала Linux, наличие файла клиента и явные SystemMaxUse и SystemKeepFree в порядке чтения настроек. При отсутствии директив действуют значения systemd по умолчанию. Фактический лимит после запуска сверяй по последней строке System Journal службы systemd-journald. Старые сообщения могут относиться к другой конфигурации.

```powershell
pwsh -NoProfile -File $client -Command Read -RepositoryPath $repo -Project ABC -Server PROD -Action JournalStatus -ReadApproved
pwsh -NoProfile -File $client -Command Read -RepositoryPath $repo -Project ABC -Server PROD -Action ServiceState -Name systemd-journald -ReadApproved
pwsh -NoProfile -File $client -Command Read -RepositoryPath $repo -Project ABC -Server PROD -Action ServiceLogs -Name systemd-journald -Lines 25 -ReadApproved
```

Для каждой из следующих операций требуется отдельное подтверждение. Значение JournalMiB задаётся целым положительным числом в МиБ. Каждая команда работает с системным журналом всего хоста.

```powershell
pwsh -NoProfile -File $client -Command Prepare -RepositoryPath $repo -Project ABC -Server PROD -Action SetJournalLimit -JournalMiB 512
pwsh -NoProfile -File $client -Command Prepare -RepositoryPath $repo -Project ABC -Server PROD -Action RestartService -Name systemd-journald
pwsh -NoProfile -File $client -Command Prepare -RepositoryPath $repo -Project ABC -Server PROD -Action VacuumJournal -JournalMiB 512
```

1. SetJournalLimit создаёт /etc/systemd/journald.conf.d/90-server-workflow.conf только при его отсутствии. При dropin=present не перезаписывай файл. Проверь через JournalStatus, что последняя директива SystemMaxUse соответствует согласованной.
2. RestartService для systemd-journald применяет настройку. Возможны краткая задержка записи и автоматическое удаление старых журналов. Проверь active/running, фактический лимит и текущий объём перед дальнейшими действиями.
3. VacuumJournal выполняет ротацию и необратимо удаляет самые старые архивы до указанного размера. Активные файлы учитываются в общем объёме и могут давать небольшое превышение. Повтори JournalStatus и Disk для проверки. При условном согласии и уже достигнутом размере не отправляй команду.

В Execute передавай те же параметры, включая JournalMiB для SetJournalLimit и VacuumJournal, и отдельный operationId с -Confirmed. Повышения прав нет.

## Подтверждение изменений

Поддерживаются RestartContainer, RestartService, PruneImages, DeleteBackups, SetJournalLimit и VacuumJournal. В чате Codex нужен CODEX_THREAD_ID. Сначала подготовка без SSH. Каждый пример ниже представляет отдельную операцию.

```powershell
pwsh -NoProfile -File $client -Command Prepare -RepositoryPath $repo -Project ABC -Server PROD -Action RestartContainer -Name web
pwsh -NoProfile -File $client -Command Prepare -RepositoryPath $repo -Project ABC -Server PROD -Action PruneImages
pwsh -NoProfile -File $client -Command Prepare -RepositoryPath $repo -Project ABC -Server PROD -Action DeleteBackups -Name sql1 -BackupFiles 'backup_Project_2026.01.31_180000.bak,backup_Project_2026.02.01_180000.bak'
```

PruneImages удаляет все образы хоста, на которые при выполнении не ссылается ни один контейнер, включая остановленные контейнеры при проверке ссылок. Состав может измениться с момента просмотра. Локальный откат может потребовать повторной загрузки или сборки. Тома, контейнеры и файлы резервных копий эта команда не удаляет.

DeleteBackups принимает от 1 до 100 точных имён через запятую без пробелов, каталогов и масок. Все имена проверяются до удаления. Символические ссылки запрещены. Удаление необратимо, операция не атомарна. Проверь возможность восстановления и согласуй удаление последней копии. S3 клиент не проверяет. После ошибки возможна частичная очистка, проверь оставшиеся файлы разрешённым чтением.

После отдельного согласия на показанный вариант используй полученный operationId. Срок 15 минут. Не меняй параметры и не генерируй собственный идентификатор.

```powershell
pwsh -NoProfile -File $client -Command Execute -RepositoryPath $repo -Project ABC -Server PROD -Action RestartContainer -Name web -OperationId '<operationId>' -Confirmed
```

Для очистки в Execute перенеси из соответствующего Prepare точные Action, Name и BackupFiles, если они использовались. Для PruneImages имя не передаётся. Проверяй результат через Disk, DockerDisk и BackupFiles.

Использованный идентификатор повторно не работает. При unknown, ошибке после отправки или потере ответа не создавай новую операцию для обхода защиты. При completed сообщи об успешном завершении команды. Работоспособность проверяется отдельно.
