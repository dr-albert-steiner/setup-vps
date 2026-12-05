#!/usr/bin/env bash
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C

STATE=/var/lib/vps-setup
PHASE=$STATE/phase
ADMIN=$STATE/admin
BOOT=$STATE/pre-reboot-id
PORTFILE=$STATE/ssh-port
EXTRAPORTS=$STATE/extra-ports
SSH_CONFIG=/etc/ssh/sshd_config.d/00-vps-setup.conf

die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }
phase() { [[ -f $PHASE ]] && cat "$PHASE" || printf 'new\n'; }
save_phase() { printf '%s\n' "$1" > "$PHASE.tmp"; chmod 644 "$PHASE.tmp"; mv -f "$PHASE.tmp" "$PHASE"; }
check_system() {
  [[ $(id -u) == 0 ]] || die 'Нужны права root.'
  [[ -r /etc/os-release ]] || die 'Не удалось определить ОС.'
  . /etc/os-release
  [[ ${ID:-} == ubuntu && ( ${VERSION_ID:-} == 24.04 || ${VERSION_ID:-} == 26.04 ) ]] || die 'Поддерживаются только Ubuntu 24.04 и 26.04 LTS.'
  command -v systemctl >/dev/null || die 'Не найден systemd.'
  mkdir -p "$STATE"; chmod 755 "$STATE"
}
valid_name() { [[ $1 =~ ^[a-z_][a-z0-9_-]{0,30}$ && $1 != root ]] || die 'Недопустимое имя пользователя.'; }
confirm() { local answer; read -r -p "$1 [yes/no]: " answer; [[ $answer == yes ]] || die 'Операция отменена.'; }
install_key() {
  local name=$1 encoded=$2 allow_existing=${3:-no} home key tmp
  key=$(printf '%s' "$encoded" | base64 -d) || die 'Не удалось прочитать ключ.'
  [[ $key != *$'\n'* && $key =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521)[[:space:]] ]] || die 'Нужен один публичный SSH-ключ без дополнительных опций.'
  tmp=$(mktemp); trap 'rm -f "${tmp:-}"' RETURN
  printf '%s\n' "$key" > "$tmp"
  ssh-keygen -lf "$tmp" >/dev/null 2>&1 || die 'Некорректный публичный SSH-ключ.'
  home=$(getent passwd "$name" | cut -d: -f6)
  [[ -n $home && -d $home && $home != / ]] || die 'Домашний каталог пользователя не найден.'
  install -d -m 700 -o "$name" -g "$(id -gn "$name")" "$home/.ssh"
  touch "$home/.ssh/authorized_keys"
  if ! grep -Fqx -- "$key" "$home/.ssh/authorized_keys"; then
    if [[ -s $home/.ssh/authorized_keys && $allow_existing != yes ]]; then
      confirm 'У пользователя уже есть ключи. Добавить ещё один, сохранив существующие?'
    fi
    printf '%s\n' "$key" >> "$home/.ssh/authorized_keys"
  fi
  chown "$name:$(id -gn "$name")" "$home/.ssh/authorized_keys"
  chmod 600 "$home/.ssh/authorized_keys"
}
restore_masked_tty() {
  if [[ -n ${MASKED_TTY_STATE:-} ]]; then
    stty "$MASKED_TTY_STATE" 2>/dev/null || :
    unset MASKED_TTY_STATE
  fi
}
read_masked_password() {
  local LC_ALL=C.UTF-8 character value=''
  if [[ -t 0 ]]; then
    MASKED_TTY_STATE=$(stty -g) || die 'Не удалось проверить настройки терминала.'
    trap 'restore_masked_tty' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    stty -echo || die 'Не удалось отключить отображение пароля.'
  fi
  printf '%s' "$1"
  while :; do
    if ! IFS= read -r -n 1 character; then
      printf '\n' >&2
      die 'Ввод пароля прерван.'
    fi
    case $character in
      '') break ;;
      $'\177'|$'\010')
        if [[ -n $value ]]; then value=${value%?}; printf '\b \b'; fi ;;
      [[:cntrl:]]) : ;;
      *) value+=$character; printf '*' ;;
    esac
  done
  restore_masked_tty
  trap - EXIT INT TERM HUP
  printf '\n'
  REPLY=$value
}
set_user_password() {
  local name=$1 password='' confirmation='' attempt
  for attempt in 1 2 3; do
    read_masked_password "Новый пароль $name для sudo: "
    password=$REPLY; unset REPLY
    read_masked_password "Повторите новый пароль $name: "
    confirmation=$REPLY; unset REPLY
    if [[ -n $password && $password == "$confirmation" ]]; then
      if ! printf '%s:%s\n' "$name" "$password" | chpasswd; then
        unset password confirmation
        die 'Не удалось установить пароль.'
      fi
      unset password confirmation
      return
    fi
    unset password confirmation
    printf 'Пароли пусты или не совпадают.\n' >&2
  done
  die 'Пароль не подтверждён за три попытки.'
}
configure_user() {
  local name=$1 sudo_rule encoded allow_existing=no
  shift
  (( $# > 0 )) || die 'Нужен хотя бы один публичный SSH-ключ.'
  valid_name "$name"
  if id "$name" >/dev/null 2>&1; then
    confirm "Пользователь $name уже существует. Настроить его?"
  else
    adduser --disabled-password --gecos '' "$name"
  fi
  usermod -aG sudo "$name"
  sudo_rule=$(mktemp)
  printf '%s ALL=(ALL:ALL) PASSWD: ALL\n' "$name" > "$sudo_rule"
  visudo -cf "$sudo_rule" >/dev/null || die 'Не удалось проверить правило sudo.'
  install -m 440 -o root -g root "$sudo_rule" "/etc/sudoers.d/zz-vps-setup-$name"
  rm -f "$sudo_rule"
  if runuser -u "$name" -- sudo -k -n true 2>/dev/null; then
    die 'Другая настройка разрешает этому пользователю sudo без пароля.'
  fi
  set_user_password "$name"
  for encoded in "$@"; do
    install_key "$name" "$encoded" "$allow_existing"
    allow_existing=yes
  done
}
check_sshd() {
  /usr/sbin/sshd -t || die 'Ошибка конфигурации SSH.'
  local effective
  effective=$(/usr/sbin/sshd -T)
  grep -qx 'permitrootlogin no' <<< "$effective" || die 'Другая настройка SSH не позволяет отключить root.'
  grep -qx 'passwordauthentication no' <<< "$effective" || die 'Другая настройка SSH не позволяет отключить вход по паролю.'
  grep -qx 'kbdinteractiveauthentication no' <<< "$effective" || die 'Другая настройка SSH не позволяет отключить интерактивный вход по паролю.'
}
check_admin() {
  local name home groups
  [[ -s $ADMIN ]] || die 'Не найдено имя администратора.'
  name=$(cat "$ADMIN"); valid_name "$name"
  id "$name" >/dev/null 2>&1 || die 'Администратор отсутствует.'
  groups=$(id -nG "$name")
  [[ " $groups " == *' sudo '* ]] || die 'Администратор не состоит в группе sudo.'
  home=$(getent passwd "$name" | cut -d: -f6)
  [[ -n $home && -s $home/.ssh/authorized_keys ]] || die 'Не найдены ключи администратора.'
}
check_security() {
  local rules port extra apt_settings
  check_admin
  check_sshd
  [[ -s $PORTFILE ]] || die 'Не сохранён порт SSH.'
  port=$(cat "$PORTFILE")
  [[ $port =~ ^[0-9]+$ ]] || die 'Сохранён некорректный порт SSH.'
  rules=$(ufw status)
  grep -q '^Status: active' <<< "$rules" || die 'Межсетевой экран не активен.'
  if grep -Eq '[[:space:]](DENY|REJECT)[[:space:]]' <<< "$rules"; then die 'Обнаружены запрещающие правила UFW.'; fi
  [[ -f $EXTRAPORTS ]] || die 'Не сохранён список дополнительных портов.'
  mapfile -t extra < "$EXTRAPORTS"
  for port in "$port" 80 443 "${extra[@]}"; do
    [[ $port =~ ^[0-9]+$ ]] || die 'Сохранён некорректный порт.'
    grep -Eq "^${port}/tcp[[:space:]]+ALLOW" <<< "$rules" || die "Нет правила IPv4 для порта $port."
    grep -Eq "^${port}/tcp[[:space:]]+\\(v6\\)[[:space:]]+ALLOW" <<< "$rules" || die "Нет правила IPv6 для порта $port."
  done
  systemctl is-enabled --quiet unattended-upgrades || die 'Автоматические обновления не включены.'
  [[ -f /etc/apt/apt.conf.d/99-vps-setup ]] || die 'Настройки автоматической перезагрузки отсутствуют.'
  grep -Fq 'Unattended-Upgrade::Automatic-Reboot "true";' /etc/apt/apt.conf.d/99-vps-setup || die 'Автоматическая перезагрузка отключена.'
  grep -Fq 'Unattended-Upgrade::Automatic-Reboot-Time "03:00";' /etc/apt/apt.conf.d/99-vps-setup || die 'Время автоматической перезагрузки изменилось.'
  apt_settings=$(apt-config dump)
  grep -Fxq 'APT::Periodic::Update-Package-Lists "1";' <<< "$apt_settings" || die 'Автоматическое обновление списков пакетов отключено другой настройкой.'
  grep -Fxq 'APT::Periodic::Unattended-Upgrade "1";' <<< "$apt_settings" || die 'Автоматическая установка обновлений отключена другой настройкой.'
  grep -Fxq 'Unattended-Upgrade::Automatic-Reboot "true";' <<< "$apt_settings" || die 'Автоматическая перезагрузка отключена другой настройкой.'
  grep -Fxq 'Unattended-Upgrade::Automatic-Reboot-Time "03:00";' <<< "$apt_settings" || die 'Время перезагрузки переопределено другой настройкой.'
}
schedule_reboot() {
  if ! systemctl is-active --quiet vps-setup-reboot.timer; then
    systemd-run --unit=vps-setup-reboot --on-active=5s /usr/bin/systemctl reboot
  fi
}
print_initial_summary() {
  local name port extra
  name=$(cat "$ADMIN"); port=$(cat "$PORTFILE")
  printf '\nИтог первоначальной настройки:\n'
  printf '  Обновления пакетов: выполнены.\n'
  printf '  Пользователь: %s — настроен, sudo включён.\n' "$name"
  printf '  SSH: вход по ключу включён, вход по паролю и под root отключён.\n'
  printf '  Межсетевой экран: включён; открыты TCP %s, 80, 443' "$port"
  while IFS= read -r extra; do printf ', %s' "$extra"; done < "$EXTRAPORTS"
  printf ' для IPv4 и IPv6.\n'
  printf '  Обновления безопасности: включены; перезагрузка при необходимости в 03:00.\n'
  printf '  Перезагрузка после настройки: выполнена.\n'
}

check_system
case ${1:-} in
  status)
    case $(phase) in
      new|preparing) exit 10 ;;
      prepared|hardening) (check_admin) || exit 14; exit 11 ;;
      reboot_pending) (check_admin && [[ -s $BOOT && -s $PORTFILE ]]) || exit 14; exit 12 ;;
      complete) (check_security) || exit 14; exit 13 ;;
      *) die 'Неизвестное состояние; автоматическое продолжение невозможно.' ;;
    esac ;;
  repair)
    [[ $(phase) != new ]] || die 'Нечего восстанавливать.'
    save_phase preparing
    printf 'Настройка будет повторена с проверкой существующего пользователя.\n' ;;
  update-packages)
    [[ $(phase) == new || $(phase) == preparing ]] || die 'Первоначальная подготовка уже завершена.'
    apt-get update
    apt-get -y -o Dpkg::Options::=--force-confold upgrade
    apt-get -y -o Dpkg::Options::=--force-confold install sudo openssh-server ufw unattended-upgrades ;;
  prepare)
    [[ $(phase) == new || $(phase) == preparing ]] || die 'Этап подготовки уже завершён.'
    name=${2:?}; shift 2; (( $# > 0 )) || die 'Нужен хотя бы один публичный SSH-ключ.'; valid_name "$name"
    if [[ -f $ADMIN && $(cat "$ADMIN") != "$name" ]]; then die "Ранее выбран другой администратор: $(cat "$ADMIN")."; fi
    printf '%s\n' "$name" > "$ADMIN"; chmod 644 "$ADMIN"
    save_phase preparing
    configure_user "$name" "$@"
    save_phase prepared
    printf 'Администратор %s настроен. Проверка входа будет выполнена с Windows.\n' "$name" ;;
  harden)
    [[ $(phase) == prepared || $(phase) == hardening ]] || die 'Неверный этап настройки.'
    port=${2:?}; [[ $port =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 )) || die 'Недопустимый порт.'
    [[ -f $ADMIN && $(cat "$ADMIN") == "${3:?}" ]] || die 'Проверен не тот администратор, который был создан.'
    extra_text=${4:?}; extra=()
    if [[ $extra_text != none ]]; then
      [[ $extra_text =~ ^[0-9]+(,[0-9]+)*$ ]] || die 'Недопустимый список портов.'
      IFS=, read -r -a extra <<< "$extra_text"
      for extra_port in "${extra[@]}"; do
        (( 10#$extra_port >= 1 && 10#$extra_port <= 65535 )) || die 'Недопустимый дополнительный порт.'
      done
    fi
    check_admin
    if { ufw status; ufw show added; } | grep -Eiq '(^|[[:space:]])(DENY|REJECT)([[:space:]]|$)'; then
      die 'Обнаружены запрещающие правила UFW. Проверьте их вручную перед продолжением: они могут блокировать доступ по SSH.'
    fi
    save_phase hardening
    printf '%s\n' "$port" > "$PORTFILE"; chmod 644 "$PORTFILE"
    : > "$EXTRAPORTS"
    if (( ${#extra[@]} )); then printf '%s\n' "${extra[@]}" > "$EXTRAPORTS"; fi
    chmod 644 "$EXTRAPORTS"
    # Preserve any prior file if this configuration is rejected before reload.
    backup=$(mktemp); had_config=0
    if [[ -e $SSH_CONFIG ]]; then cp -p "$SSH_CONFIG" "$backup"; had_config=1; fi
    mkdir -p /etc/ssh/sshd_config.d
    printf 'PermitRootLogin no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n' > "$SSH_CONFIG"
    if ! (check_sshd); then
      if (( had_config )); then cp -p "$backup" "$SSH_CONFIG"; else rm -f "$SSH_CONFIG"; fi
      rm -f "$backup"; die 'Конфигурация SSH восстановлена; изменения не применены.'
    fi
    rm -f "$backup"
    if grep -q '^[[:space:]]*IPV6=' /etc/default/ufw; then
      sed -i 's/^[[:space:]]*IPV6=.*/IPV6=yes/' /etc/default/ufw
    else
      printf '\nIPV6=yes\n' >> /etc/default/ufw
    fi
    ufw allow "$port/tcp"
    ufw allow 80/tcp
    ufw allow 443/tcp
    for extra_port in "${extra[@]}"; do ufw allow "$extra_port/tcp"; done
    ufw default deny incoming
    ufw --force enable
    systemctl try-reload-or-restart ssh
    cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
    cat > /etc/apt/apt.conf.d/99-vps-setup <<'EOF'
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "03:00";
EOF
    systemctl enable --now unattended-upgrades
    cat /proc/sys/kernel/random/boot_id > "$BOOT"; chmod 644 "$BOOT"
    save_phase reboot_pending
    schedule_reboot
    printf 'Перезагрузка запланирована.\n' ;;
  ensure-reboot)
    [[ $(phase) == reboot_pending && -s $BOOT ]] || die 'Нет ожидающей перезагрузки.'
    [[ -f $ADMIN && $(cat "$ADMIN") == "${2:?}" ]] || die 'Подключитесь под созданным администратором.'
    if [[ $(cat "$BOOT") == $(cat /proc/sys/kernel/random/boot_id) ]]; then schedule_reboot; fi ;;
  finish)
    [[ $(phase) == reboot_pending && -s $BOOT ]] || die 'Нет ожидающей проверки.'
    [[ -f $ADMIN && $(cat "$ADMIN") == "${2:?}" ]] || die 'Проверять нужно созданного администратора.'
    [[ $(cat "$BOOT") != $(cat /proc/sys/kernel/random/boot_id) ]] || die 'Сервер ещё не перезагрузился.'
    check_security
    save_phase complete
    print_initial_summary ;;
  add-user)
    [[ $(phase) == complete ]] || die 'Первоначальная настройка ещё не завершена.'
    name=${2:?}; shift 2; (( $# > 0 )) || die 'Нужен хотя бы один публичный SSH-ключ.'
    configure_user "$name" "$@"
    printf '\nИтог добавления пользователя:\n'
    printf '  Пользователь: %s — настроен, sudo включён.\n' "$name"
    printf '  SSH: публичные ключи установлены; вход владельцев ключей не проверялся.\n' ;;
  add-key)
    [[ $(phase) == complete ]] || die 'Первоначальная настройка ещё не завершена.'
    name=${2:?}; valid_name "$name"
    id "$name" >/dev/null 2>&1 || die "Пользователь $name не существует."
    install_key "$name" "${3:?}" yes
    printf '\nИтог добавления ключа:\n'
    printf '  Пользователь: %s.\n' "$name"
    printf '  SSH: публичный ключ установлен; вход владельца ключа не проверялся.\n' ;;
  *) die 'Неизвестная команда.' ;;
esac
