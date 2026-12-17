# Команды серверного клиента

Windows, PowerShell 7.5+. В `clientRepositoryPath` проверь `config.json` и файлы `client/server.ps1`, `client/Projects.ps1`, `client/Workflow.ps1`, `client/Connection.ps1`, `client/Operations.ps1`. При первом использовании на другом компьютере пользователь создаёт локальный config.json со schemaVersion 1 и пустым массивом repositories. Зависимости SSH.NET перечислены в Connection.ps1. Не скачивай пакеты автоматически.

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

## Подтверждение изменений

Поддерживаются только RestartContainer и RestartService. В чате Codex нужен CODEX_THREAD_ID. Сначала подготовка без SSH.

```powershell
pwsh -NoProfile -File $client -Command Prepare -RepositoryPath $repo -Project ABC -Server PROD -Action RestartContainer -Name web
```

После отдельного согласия на показанный вариант используй полученный operationId. Срок 15 минут. Не меняй параметры и не генерируй собственный идентификатор.

```powershell
pwsh -NoProfile -File $client -Command Execute -RepositoryPath $repo -Project ABC -Server PROD -Action RestartContainer -Name web -OperationId '<operationId>' -Confirmed
```

Использованный идентификатор повторно не работает. При unknown, ошибке после отправки или потере ответа не создавай новую операцию для обхода защиты. При completed сообщи об успешном завершении команды. Работоспособность проверяется отдельно.
