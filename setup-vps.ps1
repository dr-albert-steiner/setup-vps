$ErrorActionPreference = 'Stop'

function Read-Required([string]$Prompt, [string]$Default = '') {
    $value = Read-Host $Prompt
    if ([string]::IsNullOrWhiteSpace($value)) { $value = $Default }
    if ([string]::IsNullOrWhiteSpace($value)) { throw 'Значение обязательно.' }
    return $value.Trim()
}

function Read-UserName([string]$Prompt, [string]$Default = '') {
    $name = Read-Required $Prompt $Default
    if ($name -cnotmatch '^[a-z_][a-z0-9_-]{0,30}$') { throw 'Недопустимое имя пользователя.' }
    return $name
}

function Read-PublicKey {
    Write-Host 'Укажите путь к файлу публичного ключа или вставьте одну строку ключа.'
    $inputKey = Read-Required 'Публичный ключ или путь'
    if (Test-Path -LiteralPath $inputKey -PathType Leaf) {
        $key = (Get-Content -Raw -LiteralPath $inputKey -Encoding UTF8).Trim()
    } else { $key = $inputKey.Trim() }
    if ($key -notmatch '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521)\s+\S+' -or $key -match '[\r\n]') {
        throw 'Требуется ровно один публичный SSH-ключ без опций.'
    }
    return [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($key))
}

function Read-PublicKeys {
    $keys = New-Object 'System.Collections.Generic.List[string]'
    do {
        $keys.Add((Read-PublicKey))
        do {
            $answer = (Read-Host 'Добавить ещё один ключ? [yes/no, по умолчанию no]').Trim()
        } while ($answer -notin @('', 'yes', 'no'))
    } while ($answer -eq 'yes')
    return $keys.ToArray()
}

function Confirm-SshHostKey {
    # The helper handles only the host-key question; passwords remain with SSH.
    $helperPath = Join-Path ([IO.Path]::GetTempPath()) ('vps-ssh-confirm-' + [Guid]::NewGuid().ToString('N') + '.exe')
    $oldAskPass = $env:SSH_ASKPASS
    $oldAskPassRequire = $env:SSH_ASKPASS_REQUIRE
    $source = @'
using System;
using System.Windows.Forms;

public static class SshHostKeyConfirmation {
    [STAThread]
    public static int Main(string[] args) {
        string prompt = args.Length > 0 ? args[0] : "";
        if (prompt.IndexOf("are you sure you want to continue connecting", StringComparison.OrdinalIgnoreCase) < 0) {
            return 1;
        }
        DialogResult result = MessageBox.Show(prompt, "Проверка SSH-ключа сервера", MessageBoxButtons.YesNo, MessageBoxIcon.Warning);
        Console.WriteLine(result == DialogResult.Yes ? "yes" : "no");
        return 0;
    }
}
'@
    try {
        Add-Type -TypeDefinition $source -ReferencedAssemblies 'System.Windows.Forms' -OutputAssembly $helperPath -OutputType ConsoleApplication
        $env:SSH_ASKPASS = $helperPath
        $env:SSH_ASKPASS_REQUIRE = 'force'
        # Authentication is disabled: this connection can only confirm a host key.
        # Exit 255 is expected when the server rejects the unauthenticated request.
        $ErrorActionPreference = 'Continue'
        & $Ssh -T -p $Port -o StrictHostKeyChecking=ask -o PreferredAuthentications=none -o PubkeyAuthentication=no -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no -o ConnectTimeout=10 -l $Login $Server true 2>$null
    } finally {
        $env:SSH_ASKPASS = $oldAskPass
        $env:SSH_ASKPASS_REQUIRE = $oldAskPassRequire
        if (Test-Path -LiteralPath $helperPath) { Remove-Item -LiteralPath $helperPath -Force }
    }
}

function Copy-ServerScript([string]$Login) {
    $remoteHost = $Server
    if ($Server.Contains(':')) { $remoteHost = "[$Server]" }
    $destination = '{0}@{1}:{2}' -f $Login, $remoteHost, $RemotePath
    $tempScript = Join-Path ([IO.Path]::GetTempPath()) ('vps-setup-upload-' + [Guid]::NewGuid().ToString('N') + '.sh')
    try {
        $content = [IO.File]::ReadAllText($ServerScript, [Text.Encoding]::UTF8).Replace("`r`n", "`n")
        [IO.File]::WriteAllText($tempScript, $content, (New-Object Text.UTF8Encoding($false)))
        & $Scp -P $Port -o BatchMode=no -o StrictHostKeyChecking=yes @ConnectionAuthentication -- $tempScript $destination
        if ($LASTEXITCODE -ne 0) { throw 'Не удалось передать серверный скрипт по SCP.' }
    } finally {
        if (Test-Path -LiteralPath $tempScript) { Remove-Item -LiteralPath $tempScript -Force }
    }
}

function Invoke-Remote([string]$Login, [string]$Action, [string[]]$Arguments = @()) {
    # All arguments are validated names, decimal ports, or base64 public keys.
    $parts = @($Action) + $Arguments
    foreach ($part in $parts) {
        if ($part -cnotmatch '^[A-Za-z0-9_+=/,-]+$') { throw 'Недопустимый аргумент серверного скрипта.' }
    }
    $argsString = ($parts | ForEach-Object { "'$_'" }) -join ' '
    $command = 'if [ "$(id -u)" -eq 0 ]; then bash ''{0}'' {1}; else sudo -p ''%u'' bash ''{0}'' {1}; fi' -f $RemotePath, $argsString
    & $Ssh -tt -p $Port -o BatchMode=no -o StrictHostKeyChecking=yes @ConnectionAuthentication -l $Login $Server $command
    $script:RemoteExit = $LASTEXITCODE
}

function Test-KeyLogin([string]$Login, [string]$Command = 'true') {
    & $Ssh -T -p $Port -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=5 @KeyAuthentication -l $Login $Server $Command | Out-Host
    return ($LASTEXITCODE -eq 0)
}

function Wait-ForReboot([string]$Login) {
    $deadline = [DateTime]::UtcNow.AddMinutes(2)
    Write-Host 'Ожидание перезагрузки и входа по ключу (до двух минут)...'
    do {
        Start-Sleep -Seconds 5
        $check = 'test -r /var/lib/vps-setup/pre-reboot-id && test "$(cat /proc/sys/kernel/random/boot_id)" != "$(cat /var/lib/vps-setup/pre-reboot-id)"'
        if (Test-KeyLogin $Login $check) { return $true }
    } while ([DateTime]::UtcNow -lt $deadline)
    return $false
}

$RunEvents = New-Object 'System.Collections.Generic.List[string]'
$CurrentStep = 'Запуск'
try {
    $Ssh = (Get-Command ssh -ErrorAction Stop).Source
    $Scp = (Get-Command scp -ErrorAction Stop).Source
    $ServerScript = Join-Path $PSScriptRoot 'vps-setup-server.sh'
    if (-not (Test-Path -LiteralPath $ServerScript -PathType Leaf)) { throw 'Рядом со скриптом не найден vps-setup-server.sh.' }
    $CurrentStep = 'Подключение к VPS и проверка его состояния'
    Write-Host "`n$CurrentStep"
    $Server = Read-Required 'IP-адрес или имя VPS'
    if ($Server -notmatch '^[A-Za-z0-9:][A-Za-z0-9.:%_-]*$') { throw 'Недопустимый адрес VPS.' }
    $portText = Read-Required 'Порт SSH [22]' '22'
    $Port = 0
    if (-not [int]::TryParse($portText, [ref]$Port) -or $Port -lt 1 -or $Port -gt 65535) { throw 'Недопустимый порт SSH.' }
    $Login = Read-UserName 'Пользователь для подключения [root]' 'root'
    $KeyAuthentication = @('-o', 'PreferredAuthentications=publickey', '-o', 'PubkeyAuthentication=yes', '-o', 'ControlPath=none')
    $ConnectionAuthentication = @('-o', 'PreferredAuthentications=publickey,keyboard-interactive,password', '-o', 'PubkeyAuthentication=yes', '-o', 'ControlPath=none')
    $RemotePath = '/tmp/vps-setup-{0}.sh' -f [Guid]::NewGuid().ToString('N')
    $ScheduledNow = $false

    Write-Host 'При первом подключении сверьте отпечаток SSH с данными провайдера и подтвердите его в диалоговом окне.'
    $CurrentStep = 'Проверка SSH-ключа сервера'
    Confirm-SshHostKey
    $CurrentStep = 'Подключение и передача скрипта'
    Copy-ServerScript $Login
    $CurrentStep = 'Проверка состояния VPS'
    Invoke-Remote $Login 'status'
    $status = $script:RemoteExit
    if ($status -notin @(10, 11, 12, 13, 14)) { throw 'Не удалось определить состояние VPS. Проверьте подключение и права sudo.' }
    if ($status -eq 14) {
        $CurrentStep = 'Восстановление настройки'
        Write-Host 'Состояние сервера отличается от сохранённого этапа. Можно повторить первоначальную настройку: потребуется снова указать администратора и задать его пароль.'
        if ((Read-Host 'Повторить настройку? Введите yes') -cne 'yes') { throw 'Операция отменена.' }
        Invoke-Remote $Login 'repair'
        if ($script:RemoteExit -ne 0) { throw 'Не удалось подготовить повторную настройку.' }
        $status = 10
    }

    if ($status -eq 10) {
        $CurrentStep = 'Подтверждение и параметры первоначальной настройки'
        Write-Host 'Будут обновлены пакеты, создан администратор, настроены SSH, UFW и обновления безопасности; сервер перезагрузится.'
        if ((Read-Host 'Продолжить? Введите yes') -cne 'yes') { throw 'Операция отменена.' }
        $CurrentStep = 'Обновление пакетов и установка необходимых компонентов'
        Write-Host "`n$CurrentStep"
        Write-Host 'После обновления скрипт запросит данные администратора VPS.'
        Invoke-Remote $Login 'update-packages'
        if ($script:RemoteExit -ne 0) { throw 'Не удалось обновить пакеты. Повторите запуск.' }
        $RunEvents.Add('Пакеты обновлены, необходимые компоненты установлены.')

        $CurrentStep = 'Настройка администратора VPS'
        Write-Host "`n$CurrentStep"
        $Admin = Read-UserName 'Имя администратора VPS'
        if ($Admin -eq 'root') { throw 'Администратор должен быть отдельным пользователем.' }
        $Keys = @(Read-PublicKeys)
        Invoke-Remote $Login 'prepare' (@($Admin) + $Keys)
        if ($script:RemoteExit -ne 0) { throw 'Подготовка прервана. Следующий запуск позволит продолжить её.' }
        $RunEvents.Add("Администратор VPS ${Admin} настроен.")
        $status = 11
    }
    if ($status -eq 11) {
        $CurrentStep = 'Проверка входа администратора по SSH-ключу'
        Write-Host "`n$CurrentStep"
        if (-not $Admin) { $Admin = Read-UserName 'Имя созданного администратора VPS' }
        if (-not (Test-KeyLogin $Admin)) { throw 'Вход по ключу не прошёл. Проверьте ключи SSH-клиента; настройки SSH не изменены этим запуском.' }
        $RunEvents.Add("SSH: вход пользователя ${Admin} по ключу проверен.")
        Write-Host "`nВыбор дополнительных портов и настройка SSH, межсетевого экрана и обновлений безопасности"
        $CurrentStep = 'Выбор дополнительных портов'
        $extraInput = Read-Host 'Дополнительные входящие TCP-порты через запятую [нет]'
        $extraPorts = @()
        if (-not [string]::IsNullOrWhiteSpace($extraInput)) {
            foreach ($item in $extraInput.Split(',')) {
                $extraPort = 0
                if (-not [int]::TryParse($item.Trim(), [ref]$extraPort) -or $extraPort -lt 1 -or $extraPort -gt 65535) { throw 'Недопустимый дополнительный порт.' }
                $extraPorts += [string]$extraPort
            }
        }
        $extraArgument = if ($extraPorts.Count) { ($extraPorts | Select-Object -Unique) -join ',' } else { 'none' }
        $CurrentStep = 'Настройка SSH, межсетевого экрана и обновлений безопасности'
        Invoke-Remote $Login 'harden' @([string]$Port, $Admin, $extraArgument)
        if ($script:RemoteExit -ne 0) { throw 'Настройка прервана. При повторном запуске подключитесь пользователем, у которого сохранился доступ.' }
        $RunEvents.Add('SSH, межсетевой экран и обновления безопасности: настроены; перезагрузка запланирована.')
        $ScheduledNow = $true
        $Login = $Admin
        $status = 12
    }
    if ($status -eq 12) {
        Write-Host "`nПерезагрузка и итоговая проверка"
        $ConnectionAuthentication = $KeyAuthentication
        # A rerun can schedule a reboot if execution stopped between saving the state and scheduling it.
        if (-not $Admin) { $Admin = $Login }
        if ($Admin -eq 'root') { throw 'Для продолжения подключитесь под созданным администратором.' }
        if (-not $ScheduledNow) {
            $CurrentStep = 'Проверка ожидающей перезагрузки'
            Invoke-Remote $Admin 'ensure-reboot' @($Admin)
            if ($script:RemoteExit -ne 0) { throw 'Не удалось проверить ожидающую перезагрузку.' }
        }
        $CurrentStep = 'Перезагрузка и повторное подключение по SSH'
        if (-not (Wait-ForReboot $Admin)) { throw 'За две минуты VPS не вернулся или вход по ключу не работает. Повторите запуск под администратором.' }
        $RunEvents.Add("Перезагрузка: выполнена; вход пользователя ${Admin} по SSH проверен.")
        $CurrentStep = 'Итоговая проверка VPS'
        Copy-ServerScript $Admin
        Invoke-Remote $Admin 'finish' @($Admin)
        if ($script:RemoteExit -ne 0) { throw 'Проверка после перезагрузки не завершилась. Повторите запуск под администратором.' }
        Write-Host "  SSH: вход пользователя ${Admin} по ключу после перезагрузки проверен."
        Write-Host 'VPS настроен.'
    } elseif ($status -eq 13) {
        $ConnectionAuthentication = $KeyAuthentication
        $CurrentStep = 'Выбор действия'
        Write-Host 'Первоначальная настройка завершена.'
        $choice = Read-Required 'Действие: 1 — добавить пользователя, 2 — добавить ключ [1]' '1'
        if ($choice -notin @('1', '2')) { throw 'Неизвестное действие.' }
        if ($choice -eq '1') {
            $CurrentStep = 'Параметры нового пользователя'
            $NewUser = Read-UserName 'Имя нового пользователя'
            if ($NewUser -eq 'root') { throw 'Укажите отдельного пользователя.' }
            $Keys = @(Read-PublicKeys)
            $CurrentStep = 'Добавление пользователя'
            Invoke-Remote $Login 'add-user' (@($NewUser) + $Keys)
            if ($script:RemoteExit -ne 0) { throw 'Добавление пользователя прервано.' }
        } else {
            $CurrentStep = 'Параметры дополнительного ключа'
            $ExistingUser = Read-UserName 'Имя существующего пользователя'
            if ($ExistingUser -eq 'root') { throw 'Укажите отдельного пользователя.' }
            $Key = Read-PublicKey
            $CurrentStep = 'Добавление ключа'
            Invoke-Remote $Login 'add-key' @($ExistingUser, $Key)
            if ($script:RemoteExit -ne 0) { throw 'Добавление ключа прервано.' }
        }
    }
} catch {
    Write-Host "`nИтог: не завершено."
    foreach ($event in $RunEvents) { Write-Host "  $event" }
    Write-Host "  ${CurrentStep}: не завершён."
    Write-Error $_
    exit 1
}
