#!/bin/bash
# Главное меню: только при интерактивном запуске без аргументов.
if [[ $# == 0 && -t 0 ]]; then
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
        printf '\033[1;36m%s\n%s\033[0m\n%s\n\033[1;36m%s\033[0m\n\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'TCPOptimizer' 'Оптимизация сетевого стека Linux' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
    else
        printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'TCPOptimizer' 'Оптимизация сетевого стека Linux' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' ''
    fi
    printf '%s\n' '  1. Установить / обновить' '  2. Удалить' '  0. Выход'
    read -r -p 'Выберите действие [0–2]: ' _ui_action || exit 1
    case "$_ui_action" in 1) ;; 2) set -- --uninstall ;; 0) exit 0 ;; *) printf '[ERROR] Неверный выбор.\n' >&2; exit 2 ;; esac
    unset _ui_action
fi
# Вычисляет и применяет sysctl-твики под реальные характеристики сервера.
# Каждый параметр тестируется через sysctl -w; неподдерживаемые ядром
# автоматически не попадают в /etc/sysctl.d/90-tcpoptimizer.conf.
# --keep-thp: не отключать THP и убрать автозапуск его отключения.

BOLD='\033[1m'
B_CYAN='\033[1;36m'
B_GREEN='\033[1;32m'
B_YELLOW='\033[1;33m'
B_RED='\033[1;31m'
NC='\033[0m'
if [[ ! -t 1 || ${TERM:-dumb} == dumb || -n ${NO_COLOR+x} ]]; then
    BOLD=''; B_CYAN=''; B_GREEN=''; B_YELLOW=''; B_RED=''; NC=''
fi

if [ "$EUID" -ne 0 ]; then
    echo -e "${B_RED}Ошибка: Запустите от имени root.${NC}"
    exit 1
fi

# Не допускаем параллельного запуска установщика.
KEEP_THP=0; UNINSTALL=0
case "${1:-}" in
    "") ;;
    --keep-thp) KEEP_THP=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    *) echo "Использование: $0 [--keep-thp|--uninstall]" >&2; exit 2 ;;
esac
[ "$#" -eq 0 ] || exit 2
if (( ! UNINSTALL )); then
    missing_deps=()
    if ! command -v ip >/dev/null || ! command -v tc >/dev/null; then missing_deps+=(iproute2); fi
    command -v sysctl >/dev/null || missing_deps+=(procps)
    if ((${#missing_deps[@]})); then
        printf '[INFO] Установка недостающих системных зависимостей...\n'
        if command -v apt-get >/dev/null; then
            DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing_deps[@]}" || { printf '[ERROR] Не удалось установить зависимости.\n' >&2; exit 1; }
        elif command -v dnf >/dev/null; then
            rpm_deps=(); for pkg in "${missing_deps[@]}"; do case $pkg in iproute2) rpm_deps+=(iproute);; procps) rpm_deps+=(procps-ng);; esac; done
            dnf -y install "${rpm_deps[@]}" || { printf '[ERROR] Не удалось установить зависимости.\n' >&2; exit 1; }
        else printf '[ERROR] Установите недостающие зависимости штатным способом.\n' >&2; exit 1; fi
    fi
fi
for cmd in sysctl ip tc systemctl flock mktemp install awk sed grep readlink; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "Ошибка: не найдена команда $cmd" >&2; exit 1; }
done
umask 077
[[ ! -L /run/lock/tcpoptimizer.lock && ( ! -e /run/lock/tcpoptimizer.lock || ( -f /run/lock/tcpoptimizer.lock && $(stat -c '%u:%h' /run/lock/tcpoptimizer.lock) == 0:1 ) ) ]] || { echo '[ERROR] Небезопасный lock-файл' >&2; exit 1; }
exec 9>>/run/lock/tcpoptimizer.lock || exit 1
flock -n 9 || { echo "TCPOptimizer уже запущен." >&2; exit 1; }
# Проверка каталога временных снимков.
tx_dir_safe() {
    local p=$1 m
    [[ -d $p && ! -L $p && -O $p ]] || return 1
    m=$(stat -c %a -- "$p") || return 1
    (( (8#$m & 0022)==0 ))
}

NET_TX_ROOT=/var/backups/network-optimizer-transactions
NET_TX_DIR=''
net_tx_start() {
    local kind=$1 action=$2 backup=${3:-}
    tx_dir_safe /var/backups || return 1
    if [[ ! -e $NET_TX_ROOT && ! -L $NET_TX_ROOT ]]; then mkdir -m 700 -- "$NET_TX_ROOT" || return 1; fi
    tx_dir_safe "$NET_TX_ROOT" || return 1
    NET_TX_DIR=$(mktemp -d "$NET_TX_ROOT/$kind.$action.XXXXXXXX") || return 1
    printf 'kind=%s\naction=%s\nbackup=%s\n' "$kind" "$action" "$backup" > "$NET_TX_DIR/operation" || return 1
    sync -f "$NET_TX_DIR"
}
net_tx_remove() {
    local d=$1
    tx_dir_safe "$d" &&
    awk -v p="$d" '$5==p || index($5,p "/")==1 {found=1} END{exit found?1:0}' /proc/self/mountinfo &&
    rm -rf --one-file-system -- "$d"
}
net_tx_finish() {
    local kind=$1 action=$2 d
    [[ -n $NET_TX_DIR ]] && net_tx_remove "$NET_TX_DIR" || return 1
    if [[ $action == uninstall ]]; then
        for d in "$NET_TX_ROOT"/"$kind".install.???????? "$NET_TX_ROOT"/"$kind".uninstall.????????; do
            [[ -e $d || -L $d ]] || continue
            net_tx_remove "$d" || return 1
        done
    fi
    rmdir "$NET_TX_ROOT" 2>/dev/null || :
}

WORK_DIR=$(mktemp -d) || exit 1
STAGED_FILE=""
trap 'rm -rf -- "$WORK_DIR"; [ -z "$STAGED_FILE" ] || rm -f -- "$STAGED_FILE"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
FAILED=0
INSTALL_BACKUPS=()
fail() { echo -e "${B_RED}[ERROR]${NC} $*" >&2; FAILED=1; }
# Атомарная запись рядом с целевым файлом, без временных имён в общем /tmp.
atomic_install() {
    local src=$1 dest=$2 mode=$3
    STAGED_FILE=$(mktemp "${dest}.tmp.XXXXXX") || return 1
    if ! install -m "$mode" "$src" "$STAGED_FILE" || ! mv -fT -- "$STAGED_FILE" "$dest"; then
        rm -f -- "$STAGED_FILE"; STAGED_FILE=""; return 1
    fi
    STAGED_FILE=""
}

# Экран установки.
if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
    printf '\033[1;36m%s\n%s\033[0m\n%s\n\033[1;36m%s\033[0m\n\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'TCPOptimizer' 'Оптимизация сетевого стека Linux' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
else
    printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'TCPOptimizer' 'Оптимизация сетевого стека Linux' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' ''
fi

purge_optimizer_backups() {
    local p
    local -a candidates=()
    shopt -s nullglob
    for p in /var/backups/tcpoptimizer-uninstall.????????; do
        [[ -d $p && ! -L $p && $(stat -c %u "$p") == 0 ]] && ! mountpoint -q "$p" && rm -rf --one-file-system -- "$p" || return 1
    done
    candidates=(/etc/sysctl.conf.tcpoptimizer.bak.???????? /etc/sysctl.d/*.tcpoptimizer.bak.???????? /etc/sysctl.d/90-tcpoptimizer.conf.bak.????????)
    if [[ ! -e /etc/sysctl.d/90-tcpoptimizer.conf && ! -e /usr/local/bin/eth-optimizer.sh && ! -e /etc/systemd/system/eth-optimizer.service ]]; then
        candidates+=(/etc/udev/rules.d/99-network-txqueuelen.rules.tcpoptimizer.bak.????????)
    fi
    for p in "${candidates[@]}"; do
        [[ -f $p && ! -L $p && $(stat -c '%u:%h' "$p") == 0:1 ]] || return 1
        rm -- "$p" || return 1
    done
    shopt -u nullglob
}
uninstall_optimizer() {
    local f unit iface answer backup rc=0 fragment dropins
    local conf=/etc/sysctl.d/90-tcpoptimizer.conf rule=/etc/udev/rules.d/99-network-txqueuelen.rules
    local -a files=() units=() removed=() shared=() restored=()
    local -A shared_original=() shared_new=()
    local -A was_enabled=() was_active=()
    cat > "$WORK_DIR/expected-qdisc" <<'REMOVE_QDISC_EXPECTED'
#!/bin/bash
set -u
iface=${1:?}
current=$(tc qdisc show dev "$iface") || exit 1
root=$(printf '%s\n' "$current" | awk '$1=="qdisc" && $4=="root" {print $2; exit}')
case "$root" in
    fq_codel) echo "fq_codel уже активен" ;;
    fq|pfifo_fast) exec tc qdisc replace dev "$iface" root fq_codel ;;
    mq|multiq) echo "Сохраняю многоканальный qdisc $root; default_qdisc задан через sysctl" ;;
    *) echo "Сохраняю существующий qdisc ${root:-неизвестный}; автоматическая замена небезопасна" ;;
esac
REMOVE_QDISC_EXPECTED
    cat > "$WORK_DIR/expected-thp" <<'REMOVE_THP_EXPECTED'
#!/bin/bash
rc=0
for knob in enabled defrag; do
    path=/sys/kernel/mm/transparent_hugepage/$knob
    [ -f "$path" ] || continue
    if ! printf 'never\n' > "$path" || ! grep -q '\[never\]' "$path"; then
        echo "Не удалось отключить THP: $knob" >&2
        rc=1
    fi
done
exit "$rc"
REMOVE_THP_EXPECTED
    cat > "$WORK_DIR/expected-thp-unit" <<'REMOVE_THP_UNIT_EXPECTED'
[Unit]
Description=Disable Transparent Huge Pages
After=local-fs.target
Before=basic.target
DefaultDependencies=no

[Service]
Type=oneshot
ExecStart=/usr/local/bin/disable-thp.sh
RemainAfterExit=yes

[Install]
WantedBy=basic.target
REMOVE_THP_UNIT_EXPECTED
    for f in "$conf" "$rule" /usr/local/bin/tcpoptimizer-qdisc.sh /usr/local/bin/disable-thp.sh /etc/systemd/system/disable-thp.service; do
        [[ ! -L $f && ( ! -e $f || ( -f $f && $(stat -c '%u:%h' "$f") == 0:1 ) ) ]] || { fail "Небезопасный путь $f"; return 1; }
    done
    if [[ -f $conf ]]; then grep -Fxq '# Managed by TCPOptimizer' "$conf" || { fail 'Чужой sysctl-конфиг'; return 1; }; files+=("$conf"); fi
    if [[ -f /usr/local/bin/tcpoptimizer-qdisc.sh ]]; then cmp -s "$WORK_DIR/expected-qdisc" /usr/local/bin/tcpoptimizer-qdisc.sh || { fail 'Чужой обработчик qdisc'; return 1; }; files+=(/usr/local/bin/tcpoptimizer-qdisc.sh); fi
    if [[ -f /usr/local/bin/disable-thp.sh ]]; then cmp -s "$WORK_DIR/expected-thp" /usr/local/bin/disable-thp.sh || { fail 'Чужой обработчик THP'; return 1; }; files+=(/usr/local/bin/disable-thp.sh); fi
    if [[ -f /etc/systemd/system/disable-thp.service ]]; then cmp -s "$WORK_DIR/expected-thp-unit" /etc/systemd/system/disable-thp.service || { fail 'Чужая служба THP'; return 1; }; units+=(disable-thp.service); fi
    shopt -s nullglob
    for f in /etc/systemd/system/fq-codel-*.service; do
        [[ ! -L $f && -f $f && $(stat -c '%u:%h' "$f") == 0:1 ]] || { fail "Небезопасный файл $f"; return 1; }
        iface=${f##*/fq-codel-}; iface=${iface%.service}
        [[ $iface =~ ^[A-Za-z0-9_.-]+$ ]] || { fail "Некорректное имя $f"; return 1; }
        cat > "$WORK_DIR/expected-qdisc-unit" <<REMOVE_QDISC_UNIT_EXPECTED
[Unit]
Description=Apply fq_codel qdisc on $iface
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/tcpoptimizer-qdisc.sh $iface
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
REMOVE_QDISC_UNIT_EXPECTED
        if cmp -s "$WORK_DIR/expected-qdisc-unit" "$f"; then units+=("${f##*/}")
        elif grep -Fq '/usr/local/bin/tcpoptimizer-qdisc.sh' "$f"; then fail "Изменённая служба $f"; return 1
        fi
    done
    shopt -u nullglob
    for unit in "${units[@]}"; do
        f=/etc/systemd/system/$unit
        fragment=$(systemctl show -p FragmentPath --value "$unit") || return 1
        dropins=$(systemctl show -p DropInPaths --value "$unit") || return 1
        [[ $fragment == "$f" && -z $dropins ]] || { fail "Сторонняя конфигурация $unit"; return 1; }
        files+=("$f"); was_enabled[$unit]=0; was_active[$unit]=0
        systemctl is-enabled --quiet "$unit" && was_enabled[$unit]=1
        systemctl is-active --quiet "$unit" && was_active[$unit]=1
    done
    if [[ -f $rule ]]; then
        if [[ ! -e /usr/local/bin/eth-optimizer.sh && ! -L /usr/local/bin/eth-optimizer.sh && ! -e /etc/systemd/system/eth-optimizer.service && ! -L /etc/systemd/system/eth-optimizer.service ]] &&
           grep -Eq '^# Managed by (TCPOptimizer|EthOptimizer)$' "$rule" && [[ $(wc -l < "$rule") == 2 ]] &&
           grep -Eq '^SUBSYSTEM=="net", ACTION=="add", KERNEL=="[A-Za-z0-9_.-]+", ATTR\{txqueuelen\}="[0-9]+"$' "$rule"; then files+=("$rule")
        elif [[ ! -e /usr/local/bin/eth-optimizer.sh && ! -L /usr/local/bin/eth-optimizer.sh && ! -e /etc/systemd/system/eth-optimizer.service && ! -L /etc/systemd/system/eth-optimizer.service ]] &&
             [[ $(wc -l < "$rule") == 1 ]] && grep -Eq '^SUBSYSTEM=="net", ACTION=="add", KERNEL=="[A-Za-z0-9_.-]+", ATTR\{txqueuelen\}="[0-9]+"$' "$rule"; then
            printf '[WARN] Найдено старое правило без маркера: %s\n' "$rule"
            read -r -p 'Подтверждаете принадлежность правила старому оптимизатору? [y/N]: ' answer || return 1
            if [[ $answer == y || $answer == Y ]]; then files+=("$rule"); else printf '[WARN] Неотмеченное правило сохранено.\n'; fi
        else printf '[WARN] Общий или неотмеченный udev-файл сохранён: %s\n' "$rule"; fi
    fi
    # Восстанавливаем только строки, отключённые этим установщиком.
    shopt -s nullglob
    local target idx=0
    for f in /etc/sysctl.conf /etc/sysctl.d/*.conf; do
        [[ -f $f ]] || continue
        target=$(readlink -f -- "$f") || return 1
        [[ $target != "$conf" ]] || continue
        case "$target" in /etc/sysctl.conf|/etc/sysctl.d/*) ;; *) continue ;; esac
        [[ -z ${shared_original[$target]+x} ]] || continue
        grep -q '^# TCPOptimizer disabled: ' "$target" || continue
        [[ ! -L $target && $(stat -c '%u:%h' "$target") == 0:1 ]] || { fail "Небезопасный sysctl-файл $target"; return 1; }
        idx=$((idx+1)); shared+=("$target"); shared_original[$target]="$WORK_DIR/shared.$idx.old"; shared_new[$target]="$WORK_DIR/shared.$idx.new"
        cp -a -- "$target" "${shared_original[$target]}" && sed 's/^# TCPOptimizer disabled: //' "${shared_original[$target]}" > "${shared_new[$target]}" || return 1
    done
    shopt -u nullglob
    # Даже если активные файлы уже удалены, подтверждение требуется для очистки копий.
    printf '%s\n' '[INFO] Удаление конфигурации и автозапуска; текущие sysctl, qdisc и THP не меняются на лету.'
    read -r -p 'Подтвердите удаление [y/N]: ' answer || return 1
    [[ $answer == y || $answer == Y ]] || { printf '[INFO] Удаление отменено.\n'; return 0; }
    [[ -d /var/backups && ! -L /var/backups && $(stat -c %u /var/backups) == 0 ]] || return 1
    backup=$(mktemp -d /var/backups/tcpoptimizer-uninstall.XXXXXXXX) || return 1
    for f in "${files[@]}"; do cp -a -- "$f" "$backup/${f##*/}" || return 1; done
    for target in "${shared[@]}"; do cp -a -- "${shared_original[$target]}" "$backup/shared.${target//\//_}" || return 1; done
    net_tx_start tcp uninstall "$backup" || { fail 'Не удалось сохранить журнал удаления'; return 1; }
    for unit in "${units[@]}"; do systemctl disable --now "$unit" || { rc=1; break; }; done
    if ((rc==0)); then
        for f in "${files[@]}"; do
            if ! cmp -s "$backup/${f##*/}" "$f" || ! rm -- "$f"; then rc=1; break; fi
            removed+=("$f")
        done
    fi
    if ((rc==0)); then
        for target in "${shared[@]}"; do
            if ! cmp -s "$target" "${shared_original[$target]}" || ! atomic_install "${shared_new[$target]}" "$target" "$(stat -c %a "$target")"; then rc=1; break; fi
            restored+=("$target")
        done
    fi
    if ((rc==0)); then systemctl daemon-reload || rc=1; fi
    if ((rc==0)); then
        for unit in "${units[@]}"; do
            if systemctl is-enabled --quiet "$unit" || systemctl is-active --quiet "$unit"; then rc=1; fi
        done
    fi
    if ((rc)); then
        for target in "${restored[@]}"; do
            if cmp -s "$target" "${shared_new[$target]}"; then atomic_install "${shared_original[$target]}" "$target" "$(stat -c %a "${shared_original[$target]}")" || fail "Не восстановлен $target"; else fail "Изменён параллельно $target"; fi
        done
        for f in "${removed[@]}"; do atomic_install "$backup/${f##*/}" "$f" "$(stat -c %a "$backup/${f##*/}")" || fail "Не восстановлен $f"; done
        systemctl daemon-reload || :
        for unit in "${units[@]}"; do
            ((was_enabled[$unit]==0)) || systemctl enable "$unit" || :
            ((was_active[$unit]==0)) || systemctl start --no-block "$unit" || :
        done
        fail "Удаление не завершено. Копии: $backup"; return 1
    fi
    purge_optimizer_backups || { fail 'Не удалось очистить собственные копии'; return 1; }
    net_tx_finish tcp uninstall || { fail 'Не удалось очистить журнал'; return 1; }
    printf '[OK] TCPOptimizer и собственные копии удалены.\n'
    printf '%s\n' '[WARN] Строки, отключённые новой версией, восстановлены. Строки, физически удалённые прежними версиями, восстановить без старых копий невозможно. Перезагрузка только вручную.'
}

if ((UNINSTALL)); then uninstall_optimizer; exit $?; fi

# --- Сбор характеристик железа ---

RAM_KB=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
RAM_MB=$(( RAM_KB / 1024 ))
RAM_BYTES=$(( RAM_KB * 1024 ))
NCPU=$(nproc 2>/dev/null || echo 1)
PAGE_SIZE=$(getconf PAGE_SIZE 2>/dev/null || echo 4096)
TOTAL_PAGES=$(( RAM_BYTES / PAGE_SIZE ))
HAS_SWAP="no"
[ -n "$(swapon --show 2>/dev/null)" ] && HAS_SWAP="yes"

IFACE=$(ip route show default 2>/dev/null | awk '/default/ {for(i=1;i<=NF;i++) if ($i=="dev") print $(i+1)}' | head -n1)
[ -z "$IFACE" ] && IFACE="eth0"
if [[ ! "$IFACE" =~ ^[a-zA-Z0-9_.-]+$ ]] || ! ip link show dev "$IFACE" >/dev/null 2>&1; then
    echo -e "${B_RED}Ошибка: не найден подходящий сетевой интерфейс (${IFACE}).${NC}" >&2
    exit 1
fi

echo -e "${B_GREEN}[OK]${NC} Обнаружено железо:"
echo -e "    RAM:              ${RAM_MB} MB"
echo -e "    vCPU:             ${NCPU}"
echo -e "    Размер страницы:  ${PAGE_SIZE} байт"
echo -e "    Swap:             ${HAS_SWAP}"
echo -e "    Интерфейс:        ${IFACE}\n"

# Профиль по объёму RAM — под него подобраны нелинейные значения (somaxconn и т.п.)
if   [ "$RAM_MB" -lt 1024 ];  then TIER="low"
elif [ "$RAM_MB" -lt 4096 ];  then TIER="medium"
elif [ "$RAM_MB" -lt 16384 ]; then TIER="high"
else                               TIER="xhigh"
fi
echo -e "${B_CYAN}[INFO]${NC} Профиль сервера по RAM: ${TIER}\n"

# --- Вычисление значений ---

echo -e "${B_CYAN}[INFO]${NC} Вычисление параметров...\n"

case "$TIER" in
    low)    CORE_MEM_MAX=4194304  ;;
    medium) CORE_MEM_MAX=8388608  ;;
    high)   CORE_MEM_MAX=16777216 ;;
    xhigh)  CORE_MEM_MAX=33554432 ;;
esac
case "$TIER" in
    low)    CORE_MEM_DEFAULT=131072  ;;
    medium) CORE_MEM_DEFAULT=262144  ;;
    high)   CORE_MEM_DEFAULT=524288  ;;
    xhigh)  CORE_MEM_DEFAULT=1048576 ;;
esac

TCP_RMEM="4096 87380 ${CORE_MEM_MAX}"
TCP_WMEM="4096 65536 ${CORE_MEM_MAX}"

# tcp_mem/udp_mem — в страницах памяти, не в байтах; 5/10/15% от общего числа страниц
TCP_MEM_MIN=$(( TOTAL_PAGES * 5  / 100 ))
TCP_MEM_PRESSURE=$(( TOTAL_PAGES * 10 / 100 ))
TCP_MEM_MAX=$(( TOTAL_PAGES * 15 / 100 ))
UDP_MEM_MIN=$TCP_MEM_MIN
UDP_MEM_PRESSURE=$TCP_MEM_PRESSURE
UDP_MEM_MAX=$TCP_MEM_MAX

NETDEV_BACKLOG=$(( NCPU * 5000 ))
[ "$NETDEV_BACKLOG" -lt 5000 ]  && NETDEV_BACKLOG=5000
[ "$NETDEV_BACKLOG" -gt 65536 ] && NETDEV_BACKLOG=65536

# netdev_budget/netdev_budget_usecs — сколько пакетов softirq успевает разобрать за один проход
NETDEV_BUDGET=$(( NCPU * 300 ))
[ "$NETDEV_BUDGET" -lt 300 ]  && NETDEV_BUDGET=300
[ "$NETDEV_BUDGET" -gt 1200 ] && NETDEV_BUDGET=1200

KERNEL_HZ=$(sed -n 's/^CONFIG_HZ=//p' "/boot/config-$(uname -r)" 2>/dev/null)
MIN_BUDGET_USECS=2000

if [[ "$KERNEL_HZ" =~ ^[1-9][0-9]*$ ]]; then
    MIN_BUDGET_USECS=$(( (2000000 + KERNEL_HZ - 1) / KERNEL_HZ ))
fi

NETDEV_BUDGET_USECS=$(( NCPU * 2000 ))
[ "$NETDEV_BUDGET_USECS" -gt 8000 ] && NETDEV_BUDGET_USECS=8000
[ "$NETDEV_BUDGET_USECS" -lt "$MIN_BUDGET_USECS" ] && NETDEV_BUDGET_USECS=$MIN_BUDGET_USECS

# rps_sock_flow_entries — глобальная таблица RFS (Receive Flow Steering)
RPS_SOCK_FLOW_ENTRIES=$(( NCPU * 8192 ))
[ "$RPS_SOCK_FLOW_ENTRIES" -lt 8192 ]  && RPS_SOCK_FLOW_ENTRIES=8192
[ "$RPS_SOCK_FLOW_ENTRIES" -gt 65536 ] && RPS_SOCK_FLOW_ENTRIES=65536

case "$TIER" in
    low)    SOMAXCONN=1024  ;;
    medium) SOMAXCONN=4096  ;;
    high)   SOMAXCONN=8192  ;;
    xhigh)  SOMAXCONN=65535 ;;
esac
SYN_BACKLOG=$(( SOMAXCONN * 4 ))
[ "$SYN_BACKLOG" -gt 65536 ] && SYN_BACKLOG=65536

# ~100 orphan-сокетов на 1 МБ RAM
TCP_MAX_ORPHANS=$(( RAM_MB * 100 ))
[ "$TCP_MAX_ORPHANS" -lt 8192 ]    && TCP_MAX_ORPHANS=8192
[ "$TCP_MAX_ORPHANS" -gt 1000000 ] && TCP_MAX_ORPHANS=1000000

TCP_MAX_TW_BUCKETS=$(( SOMAXCONN * 20 ))
[ "$TCP_MAX_TW_BUCKETS" -lt 16384 ]   && TCP_MAX_TW_BUCKETS=16384
[ "$TCP_MAX_TW_BUCKETS" -gt 2000000 ] && TCP_MAX_TW_BUCKETS=2000000

# neighbor-таблица: важно при активном Docker (veth-пары при (пере)создании контейнеров)
case "$TIER" in
    low)    GC_THRESH1=512;  GC_THRESH2=2048; GC_THRESH3=4096  ;;
    medium) GC_THRESH1=1024; GC_THRESH2=4096; GC_THRESH3=8192  ;;
    high)   GC_THRESH1=2048; GC_THRESH2=8192; GC_THRESH3=16384 ;;
    xhigh)  GC_THRESH1=4096; GC_THRESH2=16384;GC_THRESH3=32768 ;;
esac

MIN_FREE_KBYTES=$(( RAM_KB * 1 / 100 ))
[ "$MIN_FREE_KBYTES" -lt 65536 ]   && MIN_FREE_KBYTES=65536
[ "$MIN_FREE_KBYTES" -gt 1048576 ] && MIN_FREE_KBYTES=1048576

# ~10 КБ RAM на файловый дескриптор
FILE_MAX=$(( RAM_KB / 10 ))
[ "$FILE_MAX" -lt 100000 ]  && FILE_MAX=100000
[ "$FILE_MAX" -gt 2000000 ] && FILE_MAX=2000000


# conntrack: до 5% RAM, ~350 байт на запись, buckets = max / 4
CONNTRACK_PERCENT=5
BYTES_PER_ENTRY=350
CONNTRACK_BUDGET_BYTES=$(( RAM_BYTES * CONNTRACK_PERCENT / 100 ))
NF_CONNTRACK_MAX=$(( CONNTRACK_BUDGET_BYTES / BYTES_PER_ENTRY ))
[ "$NF_CONNTRACK_MAX" -lt 32768 ]   && NF_CONNTRACK_MAX=32768
[ "$NF_CONNTRACK_MAX" -gt 1048576 ] && NF_CONNTRACK_MAX=1048576

# buckets = max / 4 с выравниванием по размеру страницы
BUCKET_ALIGN=$(( PAGE_SIZE / ($(getconf LONG_BIT) / 8) ))
NF_CONNTRACK_BUCKETS=$(( NF_CONNTRACK_MAX / 4 ))
NF_CONNTRACK_BUCKETS=$(( (NF_CONNTRACK_BUCKETS + BUCKET_ALIGN - 1) / BUCKET_ALIGN * BUCKET_ALIGN ))

if [ "$TIER" = "low" ] && [ "$HAS_SWAP" = "yes" ]; then
    SWAPPINESS=20
else
    SWAPPINESS=10
fi

case "$TIER" in
    low)    DIRTY_BG=3;  DIRTY=10 ;;
    medium) DIRTY_BG=5;  DIRTY=15 ;;
    high)   DIRTY_BG=10; DIRTY=20 ;;
    xhigh)  DIRTY_BG=10; DIRTY=20 ;;
esac

case "$TIER" in
    low)    INOTIFY_WATCHES=65536;  INOTIFY_INSTANCES=128 ;;
    medium) INOTIFY_WATCHES=262144; INOTIFY_INSTANCES=256 ;;
    high)   INOTIFY_WATCHES=524288; INOTIFY_INSTANCES=512 ;;
    xhigh)  INOTIFY_WATCHES=1048576;INOTIFY_INSTANCES=1024 ;;
esac

case "$TIER" in
    low)    TXQUEUELEN=5000  ;;
    medium) TXQUEUELEN=10000 ;;
    high)   TXQUEUELEN=20000 ;;
    xhigh)  TXQUEUELEN=20000 ;;
esac

# kernel.pid_max — потолок числа PID одновременно в системе
PID_MAX=$(( NCPU * 32768 ))
[ "$PID_MAX" -lt 32768 ]   && PID_MAX=32768
[ "$PID_MAX" -gt 4194304 ] && PID_MAX=4194304

# --- Сводка ---

echo -e "${B_GREEN}[OK]${NC} Вычисленные параметры:"
printf "    %-38s %s\n" "core rmem/wmem max:"        "${CORE_MEM_MAX} байт"
printf "    %-38s %s\n" "tcp_rmem:"                    "${TCP_RMEM}"
printf "    %-38s %s\n" "tcp_wmem:"                    "${TCP_WMEM}"
printf "    %-38s %s\n" "tcp_mem (страницы):"           "${TCP_MEM_MIN} ${TCP_MEM_PRESSURE} ${TCP_MEM_MAX}"
printf "    %-38s %s\n" "netdev_max_backlog:"           "${NETDEV_BACKLOG}"
printf "    %-38s %s\n" "netdev_budget / usecs:"        "${NETDEV_BUDGET} / ${NETDEV_BUDGET_USECS}"
printf "    %-38s %s\n" "rps_sock_flow_entries:"        "${RPS_SOCK_FLOW_ENTRIES}"
printf "    %-38s %s\n" "somaxconn:"                    "${SOMAXCONN}"
printf "    %-38s %s\n" "tcp_max_syn_backlog:"          "${SYN_BACKLOG}"
printf "    %-38s %s\n" "fs.file-max:"                  "${FILE_MAX}"
printf "    %-38s %s\n" "nf_conntrack_max / buckets:"   "${NF_CONNTRACK_MAX} / ${NF_CONNTRACK_BUCKETS}"
printf "    %-38s %s\n" "vm.swappiness:"                "${SWAPPINESS}"
printf "    %-38s %s\n" "dirty_background_ratio/dirty:" "${DIRTY_BG} / ${DIRTY}"
printf "    %-38s %s\n" "inotify watches/instances:"    "${INOTIFY_WATCHES} / ${INOTIFY_INSTANCES}"
printf "    %-38s %s\n" "txqueuelen:"                    "${TXQUEUELEN}"
printf "    %-38s %s\n" "kernel.pid_max:"                "${PID_MAX}"
echo ""

# --- Формирование собственного sysctl.d-конфига ---
# "Вкл/выкл"-параметры (BBR, fq, ECN и т.п.) не детектируются заранее -
# просто тестируются ниже через sysctl -w вместе с числовыми.

LINES=()
add() { LINES+=("$1"); }
add_comment() { LINES+=("# $1"); }
add_blank() { LINES+=(""); }

add_comment "Сгенерировано TCPOptimizer.sh: RAM=${RAM_MB}MB vCPU=${NCPU} tier=${TIER} $(date '+%Y-%m-%d %H:%M:%S')"
add_blank

# Изменение ip_forward может сбросить ряд IPv4-параметров; применяем первым.
add_comment "Форвардинг"
add "net.ipv4.ip_forward = 1"
add "net.ipv6.conf.all.forwarding = 1"
add "net.ipv6.conf.default.forwarding = 1"
add_blank

add_comment "Буферы сокетов"
add "net.core.rmem_max = ${CORE_MEM_MAX}"
add "net.core.wmem_max = ${CORE_MEM_MAX}"
add "net.core.rmem_default = ${CORE_MEM_DEFAULT}"
add "net.core.wmem_default = ${CORE_MEM_DEFAULT}"
add "net.ipv4.tcp_rmem = ${TCP_RMEM}"
add "net.ipv4.tcp_wmem = ${TCP_WMEM}"
add "net.ipv4.tcp_mem = ${TCP_MEM_MIN} ${TCP_MEM_PRESSURE} ${TCP_MEM_MAX}"
add "net.ipv4.udp_mem = ${UDP_MEM_MIN} ${UDP_MEM_PRESSURE} ${UDP_MEM_MAX}"
add "net.core.optmem_max = 262144"
add "net.unix.max_dgram_qlen = 256"
add_blank

add_comment "Очереди и backlog"
add "net.core.netdev_max_backlog = ${NETDEV_BACKLOG}"
add "net.core.netdev_budget = ${NETDEV_BUDGET}"
add "net.core.netdev_budget_usecs = ${NETDEV_BUDGET_USECS}"
add "net.core.rps_sock_flow_entries = ${RPS_SOCK_FLOW_ENTRIES}"
add "net.core.somaxconn = ${SOMAXCONN}"
add "net.ipv4.tcp_max_syn_backlog = ${SYN_BACKLOG}"
add "net.ipv4.tcp_max_orphans = ${TCP_MAX_ORPHANS}"
add "net.ipv4.tcp_max_tw_buckets = ${TCP_MAX_TW_BUCKETS}"
add "net.ipv4.ip_local_port_range = 10240 65535"
add_blank

add_comment "Congestion control / qdisc"
add "net.core.default_qdisc = fq_codel"
add "net.ipv4.tcp_congestion_control = bbr"
add_blank

add_comment "TCP hardening / поведение соединений"
add "net.ipv4.tcp_syncookies = 1"
add "net.ipv4.tcp_fin_timeout = 15"
add "net.ipv4.tcp_tw_reuse = 1"
add "net.ipv4.tcp_slow_start_after_idle = 0"
add "net.ipv4.tcp_rfc1337 = 1"
add "net.ipv4.tcp_mtu_probing = 1"
add "net.ipv4.tcp_notsent_lowat = 32768"
add "net.ipv4.tcp_retries2 = 8"
add "net.ipv4.tcp_sack = 1"
add "net.ipv4.tcp_dsack = 1"
add "net.ipv4.tcp_window_scaling = 1"
add "net.ipv4.tcp_adv_win_scale = -2"
add "net.ipv4.tcp_fastopen = 3"
add "net.ipv4.tcp_keepalive_time = 300"
add "net.ipv4.tcp_keepalive_probes = 7"
add "net.ipv4.tcp_keepalive_intvl = 30"
add "net.ipv4.tcp_no_metrics_save = 1"
add "net.ipv4.tcp_autocorking = 0"
add_blank

# ECN может мешать некоторым мобильным сетям/middlebox'ам — при проблемах у части клиентов пробовать tcp_ecn=0
add "net.ipv4.tcp_ecn = 1"
add "net.ipv4.tcp_ecn_fallback = 1"
add_blank

add_comment "Redirects / source route / rp_filter"
add "net.ipv4.conf.all.accept_redirects = 0"
add "net.ipv4.conf.default.accept_redirects = 0"
add "net.ipv4.conf.all.send_redirects = 0"
add "net.ipv4.conf.default.send_redirects = 0"
add "net.ipv4.conf.all.accept_source_route = 0"
add "net.ipv4.conf.default.accept_source_route = 0"
add "net.ipv4.conf.all.rp_filter = 2"
add "net.ipv4.conf.default.rp_filter = 2"
add_blank

add_comment "IPv6: аналоги security-твиков из IPv4"
add "net.ipv6.conf.all.accept_redirects = 0"
add "net.ipv6.conf.default.accept_redirects = 0"
add "net.ipv6.conf.all.accept_source_route = 0"
add "net.ipv6.conf.default.accept_source_route = 0"
add_blank

add_comment "ARP / neighbor table"
add "net.ipv4.neigh.default.gc_thresh1 = ${GC_THRESH1}"
add "net.ipv4.neigh.default.gc_thresh2 = ${GC_THRESH2}"
add "net.ipv4.neigh.default.gc_thresh3 = ${GC_THRESH3}"
add "net.ipv4.neigh.default.gc_stale_time = 60"
add "net.ipv4.conf.default.arp_announce = 2"
add "net.ipv4.conf.lo.arp_announce = 2"
add "net.ipv4.conf.all.arp_announce = 2"
add_blank

add_comment "Conntrack"
add "net.netfilter.nf_conntrack_max = ${NF_CONNTRACK_MAX}"
add "net.netfilter.nf_conntrack_buckets = ${NF_CONNTRACK_BUCKETS}"
add "net.netfilter.nf_conntrack_tcp_timeout_established = 3600"
add "net.netfilter.nf_conntrack_tcp_timeout_time_wait = 30"
add "net.netfilter.nf_conntrack_tcp_timeout_close_wait = 15"
add "net.netfilter.nf_conntrack_tcp_timeout_fin_wait = 15"
add "net.netfilter.nf_conntrack_tcp_timeout_syn_sent = 30"
add "net.netfilter.nf_conntrack_tcp_timeout_syn_recv = 30"
add "net.netfilter.nf_conntrack_tcp_loose = 1"
add "net.netfilter.nf_conntrack_tcp_be_liberal = 1"
add "net.netfilter.nf_conntrack_udp_timeout = 30"
add "net.netfilter.nf_conntrack_udp_timeout_stream = 120"
add "net.netfilter.nf_conntrack_icmp_timeout = 30"
add "net.netfilter.nf_conntrack_generic_timeout = 120"
# add "net.netfilter.nf_conntrack_helper = 0"
add_blank

add_comment "Файловые дескрипторы и inotify"
add "fs.file-max = ${FILE_MAX}"
add "fs.inotify.max_user_watches = ${INOTIFY_WATCHES}"
add "fs.inotify.max_user_instances = ${INOTIFY_INSTANCES}"
add_blank

add_comment "Память"
add "vm.swappiness = ${SWAPPINESS}"
add "vm.vfs_cache_pressure = 100"
add "vm.dirty_background_ratio = ${DIRTY_BG}"
add "vm.dirty_ratio = ${DIRTY}"
add "vm.min_free_kbytes = ${MIN_FREE_KBYTES}"
add "vm.overcommit_memory = 0"
add "vm.overcommit_ratio = 100"
add_blank

# panic=10, а не 1 — чтобы сообщение о панике успело попасть в лог перед ребутом
add "kernel.panic = 10"
add "kernel.pid_max = ${PID_MAX}"
add_blank

add "net.ipv4.icmp_ratelimit = 100"
add "net.ipv4.icmp_ratemask = 6168"

# --- Проверка и применение ---

echo -e "${B_CYAN}[INFO]${NC} Предзагрузка модуля nf_conntrack..."
net_tx_start tcp install || { fail 'Не удалось сохранить журнал установки'; exit 1; }
modprobe nf_conntrack 2>/dev/null
if [ -d /proc/sys/net/netfilter ] && [ -e /proc/sys/net/netfilter/nf_conntrack_max ]; then
    echo -e "${B_GREEN}[OK]${NC} Параметры nf_conntrack доступны.\n"
else
    echo -e "${B_YELLOW}[WARN]${NC} Параметры nf_conntrack недоступны — соответствующие твики будут проверены и при необходимости пропущены.\n"
fi

echo -e "${B_CYAN}[INFO]${NC} Проверка применимости каждого параметра на этом ядре..."

CONF_FILE="/etc/sysctl.d/90-tcpoptimizer.conf"
LEGACY_FILE="/etc/sysctl.conf"
FILTERED_FILE="$WORK_DIR/sysctl.conf"
ERR_FILE="$WORK_DIR/error"
KEYS_FILE="$WORK_DIR/keys"
APPLIED_COUNT=0
SKIPPED_COUNT=0
SKIPPED_KEYS=()
# Информационный комментарий, не участвующий в проверках.
printf '%s\n' '# Managed by TCPOptimizer' > "$FILTERED_FILE" || exit 1
: > "$KEYS_FILE" || exit 1

# Выделенный конфиг TCPOptimizer: резервируем перед каждой заменой.
backup_config() {
    local file=$1 backup
    [ -e "$file" ] || return 0
    backup=$(mktemp "${file}.tcpoptimizer.bak.XXXXXXXX") || return 1
    if ! cp -p -- "$file" "$backup"; then rm -f -- "$backup"; return 1; fi
    INSTALL_BACKUPS+=("$backup")
    printf '%s\n' "$backup" >> "$NET_TX_DIR/backups.list" && sync -f "$NET_TX_DIR" || return 1
    echo -e "${B_GREEN}[OK]${NC} Временная копия: ${backup}"
}
# Этот путь выделен TCPOptimizer. Содержимое и маркеры не проверяем.
[ ! -L "$CONF_FILE" ] || { fail "Неожиданная символическая ссылка $CONF_FILE"; exit 1; }
if [ -e "$CONF_FILE" ]; then
    [ -f "$CONF_FILE" ] && [ "$(stat -c '%u:%h' "$CONF_FILE")" = 0:1 ] && grep -Fxq '# Managed by TCPOptimizer' "$CONF_FILE" || { fail "Не подтверждён файл $CONF_FILE; старая версия без маркера требует ручной проверки"; exit 1; }
fi
backup_config "$CONF_FILE" || { fail "Не удалось сохранить $CONF_FILE"; exit 1; }
for line in "${LINES[@]}"; do
    trimmed="$(echo "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    if [ -z "$trimmed" ] || [[ "$trimmed" == \#* ]]; then
        printf '%s\n' "$line" >> "$FILTERED_FILE" || exit 1
        continue
    fi
    if [[ "$trimmed" =~ ^([a-zA-Z0-9_\.-]+)[[:space:]]*=[[:space:]]*(.+)$ ]]; then
        key="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        prior=$(sysctl -n "$key" 2>/dev/null) || prior='[недоступно]'
        printf '%s\t%s\n' "$key" "$prior" >> "$NET_TX_DIR/sysctl.before" && sync -f "$NET_TX_DIR" || { fail 'Не удалось сохранить исходное значение sysctl'; exit 1; }
        if sysctl -w "${key}=${value}" >/dev/null 2>"$ERR_FILE"; then
            printf '%s\n' "$line" >> "$FILTERED_FILE" || exit 1
            APPLIED_COUNT=$((APPLIED_COUNT + 1))
        else
            err_msg=$(cat "$ERR_FILE")
            echo -e "  ${B_YELLOW}[WARN]${NC} Пропущен: ${key} = ${value}"
            [ -z "$err_msg" ] || echo "      причина: ${err_msg}"
            SKIPPED_KEYS+=("$key")
            SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
            # Отсутствующий параметр ожидаем на другом ядре. Ошибка записи существующего — нет.
            if [ -e "/proc/sys/${key//./\/}" ]; then FAILED=1; fi
        fi
    fi
done

echo -e "\n${B_CYAN}[INFO]${NC} Результат проверки: применено ${APPLIED_COUNT}, пропущено ${SKIPPED_COUNT}"
[ "$SKIPPED_COUNT" -eq 0 ] || echo -e "${B_YELLOW}    Пропущенные параметры: ${SKIPPED_KEYS[INFO]}${NC}"
[ "$APPLIED_COUNT" -gt 0 ] || { fail "Ни один параметр не применён; конфигурация не заменена."; exit 1; }

if ! atomic_install "$FILTERED_FILE" "$CONF_FILE" 0644; then
    fail "Не удалось записать $CONF_FILE; настройки текущего ядра уже могли измениться."
    exit 1
fi
# Проверяем применённые значения, не запускаем повторное применение всего sysctl.
while IFS= read -r line; do
    [[ "$line" =~ ^([a-zA-Z0-9_\.-]+)[[:space:]]*=[[:space:]]*(.+)$ ]] || continue
    key=${BASH_REMATCH[1]}; expected=${BASH_REMATCH[2]}
    actual=$(sysctl -n "$key" 2>"$ERR_FILE") || { fail "Не удалось прочитать $key"; continue; }
    if [ "$(echo "$actual" | awk '{$1=$1;print}')" != "$(echo "$expected" | awk '{$1=$1;print}')" ]; then
        fail "$key: ожидалось $expected, фактически $actual"
    else
        printf '%s\n' "$key" >> "$KEYS_FILE" || exit 1
    fi
done < "$FILTERED_FILE"

# Удаляем только дубли успешно применённых и проверенных параметров.
# Нормализуем ключи по правилам sysctl.d: первый разделитель определяет синтаксис.
SYSCTL_KEY_AWK='
    function key(line, k,p) {
        if (line !~ /^[[:space:]]*-?[[:space:]]*[[:alnum:]_.\/-]+[[:space:]]*=/) return ""
        k=line
        sub(/^[[:space:]]*-?[[:space:]]*/, "", k)
        sub(/[[:space:]]*=.*/, "", k)
        p=match(k, /[.\/]/)
        if (p && substr(k,p,1)==".") {
            gsub(/\//, "\034", k); gsub(/\./, "/", k); gsub(/\034/, ".", k)
        }
        return k
    }'
declare -A CLEANED_TARGETS=()
clean_local_config() {
    local file=$1 target backup links removed
    [ -s "$KEYS_FILE" ] && [ -f "$file" ] || return 0
    target=$(readlink -f -- "$file") || { fail "Не удалось разрешить путь $file"; return 1; }
    [ "$target" != "$(readlink -f -- "$CONF_FILE")" ] || return 0
    [ -z "${CLEANED_TARGETS[$target]+x}" ] || return 0
    CLEANED_TARGETS[$target]=1
    cat -- "$target" > "$WORK_DIR/original" || { fail "Не удалось прочитать $file"; return 1; }
    : > "$WORK_DIR/removed-keys" || { fail "Не удалось создать список дублей"; return 1; }
    if awk -v removed="$WORK_DIR/removed-keys" "$SYSCTL_KEY_AWK"'
        FILENAME==ARGV[1] { keys[key($0 " = 0")]=1; next }
        {
            k=key($0)
            if (k!="" && k in keys) {
                print k >> removed
                # Оригинальная строка остаётся в файле в обратимом виде.
                print "# TCPOptimizer disabled: " $0
                next
            }
            print
        }' "$KEYS_FILE" "$WORK_DIR/original" > "$WORK_DIR/cleaned"; then
        [ -s "$WORK_DIR/removed-keys" ] || return 0
    else
        fail "Не удалось проверить $file"; return 1
    fi
    # Не изменяем системные файлы или цели ссылок за пределами локальных конфигов.
    case "$target" in
        /etc/sysctl.conf|/etc/sysctl.d/*) ;;
        *) echo -e "${B_YELLOW}[WARN]${NC} Не очищаю $file: цель $target вне локальных конфигов."; return 0 ;;
    esac
    cmp -s -- "$target" "$WORK_DIR/original" || { fail "Файл $target изменился во время проверки"; return 1; }
    links=$(stat -c %h -- "$target") || { fail "Не удалось проверить $target"; return 1; }
    if [ "$links" -ne 1 ]; then
        fail "Не очищаю $target: обнаружены жёсткие ссылки"; return 1
    fi
    backup=$(mktemp "${target}.tcpoptimizer.bak.XXXXXXXX") || { fail "Не удалось создать резервную копию $target"; return 1; }
    if ! cp -a -- "$target" "$backup"; then
        rm -f -- "$backup"; fail "Не удалось сохранить $target"; return 1
    fi
    INSTALL_BACKUPS+=("$backup")
    printf '%s\n' "$backup" >> "$NET_TX_DIR/backups.list" && sync -f "$NET_TX_DIR" || return 1
    echo -e "${B_GREEN}[OK]${NC} Временная копия: ${backup}"
    # Запись рядом с реальной целью сохраняет символические ссылки и атрибуты файла.
    STAGED_FILE=$(mktemp "${target}.tmp.XXXXXX") || { fail "Не удалось подготовить $target"; return 1; }
    if ! cp -a -- "$backup" "$STAGED_FILE" ||
       ! cat "$WORK_DIR/cleaned" > "$STAGED_FILE" ||
       ! cmp -s -- "$backup" "$WORK_DIR/original" ||
       ! cmp -s -- "$target" "$backup" ||
       ! mv -fT -- "$STAGED_FILE" "$target"; then
        rm -f -- "$STAGED_FILE"; STAGED_FILE=""
        fail "Не удалось безопасно очистить $target; сохранена копия $backup"; return 1
    fi
    STAGED_FILE=""
    echo -e "${B_GREEN}[OK]${NC} Дубли удалены из ${target}:"
    while IFS= read -r removed; do
        echo "    ${removed//\//.}"
    done < "$WORK_DIR/removed-keys"
}

echo -e "${B_CYAN}[INFO]${NC} Автоматическое устранение конфликтов sysctl..."
shopt -s nullglob
for file in /etc/sysctl.d/*.conf "$LEGACY_FILE"; do
    clean_local_config "$file" || continue
done
shopt -u nullglob

# Проверяем оставшиеся конфликты в более поздних файлах, включая системные.
# Для одинаковых имён файлов учитываем приоритет каталогов systemd.
check_conflicts() {
    local file=$1 conflicts
    conflicts=$(awk "$SYSCTL_KEY_AWK"'
        function value(line) { sub(/^[^=]*=[[:space:]]*/, "", line); sub(/[[:space:]]*[#;].*$/, "", line); gsub(/[[:space:]]+/, " ", line); sub(/ $/, "", line); return line }
        /^[[:space:]]*-?[[:alnum:]_.\/-]+[[:space:]]*=/ {
            k=key($0); v=value($0)
            if (NR==FNR) want[k]=v
            else if (k in want && want[k]!=v) { gsub(/\//,".",k); print k " = " v }
        }' "$FILTERED_FILE" "$file") || { fail "Не удалось проверить $file"; return; }
    if [ -n "$conflicts" ]; then fail "Конфликт в $file: $conflicts"; fi
}
declare -A SYSCTL_SEEN=()
shopt -s nullglob
for dir in /etc/sysctl.d /run/sysctl.d /usr/local/lib/sysctl.d /usr/lib/sysctl.d /lib/sysctl.d; do
    for file in "$dir"/*.conf; do
        base=${file##*/}
        [ -z "${SYSCTL_SEEN[$base]+x}" ] || continue
        SYSCTL_SEEN[$base]=1
        [[ "$base" > "${CONF_FILE##*/}" ]] || continue
        [ -f "$file" ] || continue
        check_conflicts "$file"
    done
done
shopt -u nullglob
# procps дополнительно читает /etc/sysctl.conf; он может не быть ссылкой из sysctl.d.
if [ -f "$LEGACY_FILE" ] && [ "$(readlink -f /etc/sysctl.d/99-sysctl.conf 2>/dev/null)" != "$(readlink -f "$LEGACY_FILE")" ]; then
    check_conflicts "$LEGACY_FILE"
fi
echo -e "${B_GREEN}[OK]${NC} Конфигурация TCPOptimizer записана в ${CONF_FILE}.\n"

echo -e "\n${B_CYAN}[INFO]${NC} Настройка txqueuelen=${TXQUEUELEN} для ${IFACE}..."
if ip link set dev "$IFACE" txqueuelen "$TXQUEUELEN" 2>/dev/null; then
    printf '%s\n' '# Managed by TCPOptimizer' "SUBSYSTEM==\"net\", ACTION==\"add\", KERNEL==\"$IFACE\", ATTR{txqueuelen}=\"$TXQUEUELEN\"" \
        | (umask 022; tee /etc/udev/rules.d/99-network-txqueuelen.rules >/dev/null)
    if [ "${PIPESTATUS[1]}" -eq 0 ]; then
        echo -e "${B_GREEN}[OK]${NC} txqueuelen применён и сохранён в udev-правиле."
    else
        fail "Не удалось сохранить udev-правило txqueuelen"
    fi
else
    fail "Не удалось изменить txqueuelen для ${IFACE}."
fi

# --- Горячее включение fq_codel без разрушения mq и пользовательских иерархий ---
echo -e "\n${B_CYAN}[INFO]${NC} Применение qdisc fq_codel на ${IFACE}..."
cat > "$WORK_DIR/qdisc" <<'EOF_QDISC_SCRIPT'
#!/bin/bash
set -u
iface=${1:?}
current=$(tc qdisc show dev "$iface") || exit 1
root=$(printf '%s\n' "$current" | awk '$1=="qdisc" && $4=="root" {print $2; exit}')
case "$root" in
    fq_codel) echo "fq_codel уже активен" ;;
    fq|pfifo_fast) exec tc qdisc replace dev "$iface" root fq_codel ;;
    mq|multiq) echo "Сохраняю многоканальный qdisc $root; default_qdisc задан через sysctl" ;;
    *) echo "Сохраняю существующий qdisc ${root:-неизвестный}; автоматическая замена небезопасна" ;;
esac
EOF_QDISC_SCRIPT
QDISC_HELPER=/usr/local/bin/tcpoptimizer-qdisc.sh
QDISC_UNIT="fq-codel-${IFACE}.service"
if atomic_install "$WORK_DIR/qdisc" "$QDISC_HELPER" 0755; then
    cat > "$WORK_DIR/qdisc.service" <<EOF_QDISC
[Unit]
Description=Apply fq_codel qdisc on ${IFACE}
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${QDISC_HELPER} ${IFACE}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF_QDISC
    if atomic_install "$WORK_DIR/qdisc.service" "/etc/systemd/system/$QDISC_UNIT" 0644 &&
       systemctl daemon-reload && systemctl enable "$QDISC_UNIT" && systemctl restart "$QDISC_UNIT"; then
        echo -e "${B_GREEN}[OK]${NC} Проверка qdisc выполнена; служба включена."
    else
        fail "Не удалось установить или запустить $QDISC_UNIT"
    fi
else
    fail "Не удалось установить обработчик qdisc"
fi

# --- Transparent Huge Pages ---
# По умолчанию сохраняем прежнее поведение; --keep-thp отключает управление THP.
if [ "$KEEP_THP" -eq 1 ]; then
    if [ -f /etc/systemd/system/disable-thp.service ]; then
        systemctl disable --now disable-thp.service || fail "Не удалось отключить disable-thp.service"
    fi
    echo -e "${B_YELLOW}[WARN]${NC} THP не изменяется. Ранее применённый режим останется до перезагрузки или ручного изменения."
elif [ -f /sys/kernel/mm/transparent_hugepage/enabled ] || [ -f /sys/kernel/mm/transparent_hugepage/defrag ]; then
    echo -e "\n${B_CYAN}[INFO]${NC} Отключение Transparent Huge Pages (defrag/enabled)..."
    cat > "$WORK_DIR/thp" <<'EOF_THP'
#!/bin/bash
rc=0
for knob in enabled defrag; do
    path=/sys/kernel/mm/transparent_hugepage/$knob
    [ -f "$path" ] || continue
    if ! printf 'never\n' > "$path" || ! grep -q '\[never\]' "$path"; then
        echo "Не удалось отключить THP: $knob" >&2
        rc=1
    fi
done
exit "$rc"
EOF_THP
    cat > "$WORK_DIR/thp.service" <<'EOF_THP_UNIT'
[Unit]
Description=Disable Transparent Huge Pages
After=local-fs.target
Before=basic.target
DefaultDependencies=no

[Service]
Type=oneshot
ExecStart=/usr/local/bin/disable-thp.sh
RemainAfterExit=yes

[Install]
WantedBy=basic.target
EOF_THP_UNIT
    if atomic_install "$WORK_DIR/thp" /usr/local/bin/disable-thp.sh 0755 &&
       atomic_install "$WORK_DIR/thp.service" /etc/systemd/system/disable-thp.service 0644 &&
       systemctl daemon-reload && systemctl enable disable-thp.service && systemctl restart disable-thp.service; then
        echo -e "${B_GREEN}[OK]${NC} THP отключён; служба включена."
    else
        fail "Не удалось отключить THP или настроить автозапуск"
    fi
else
    echo -e "${B_YELLOW}[WARN]${NC} THP-интерфейс отсутствует — пропускаю."
fi

if [ "$FAILED" -ne 0 ]; then
    echo -e "\n${B_RED}[ERROR]${NC} Оптимизация завершена с ошибками или конфликтами. Проверьте вывод выше."
    exit 1
fi
for backup in "${INSTALL_BACKUPS[@]}"; do rm -- "$backup" || { fail 'Не удалось удалить временную копию'; exit 1; }; done
net_tx_finish tcp install || { fail 'Не удалось очистить журнал'; exit 1; }
echo -e "\n${B_GREEN}[OK]${NC} Готово. Параметры применены под RAM=${RAM_MB}MB, vCPU=${NCPU} (профиль: ${TIER}). Пропущено: ${SKIPPED_COUNT}."
