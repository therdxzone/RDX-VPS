#!/usr/bin/env bash
# RDX VPS Manager 2.0 — standalone QEMU manager, original implementation.
# Requires a Linux host that permits QEMU and access to Ubuntu cloud images.
set -Eeuo pipefail
umask 077
BIN_DIR="${RDX_BIN_DIR:-$HOME/.local/bin}"
mkdir -p "$BIN_DIR"
TMP=$(mktemp "$BIN_DIR/.vps.XXXXXX")
trap 'rm -f -- "$TMP"' EXIT
cat > "$TMP" <<'MANAGER'
#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
STATE="${RDX_STATE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/rdx-vps}"
VM="$STATE/vm"
DISK="$VM/disk.qcow2"
SEED="$VM/seed.img"
CONF="$VM/settings"
PID="$VM/qemu.pid"
SOCK="$VM/qmp.sock"
LOG="$VM/console.log"
mkdir -p "$STATE"
chmod 700 "$STATE"
if [[ -t 1 && ${TERM:-dumb} != dumb ]]; then
    CY=$'\033[36m'; GR=$'\033[32m'; RD=$'\033[31m'; DIM=$'\033[2m'; NC=$'\033[0m'
else CY='' GR='' RD='' DIM='' NC=''; fi
say() { printf '%s\n' "$*"; }
ok() { printf '%s[OK]%s %s\n' "$GR" "$NC" "$*"; }
err() { printf '%s[ERROR]%s %s\n' "$RD" "$NC" "$*" >&2; }
die() { err "$*"; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "Missing dependency: $1"; }
read_tty() { IFS= read -r -p "$1" "$2" </dev/tty; }
num() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 >= $2 && 10#$1 <= $3 )); }
exists() { [[ -f $CONF && -f $DISK && -f $SEED ]]; }
load() {
    exists || die 'No VM yet. Run: vps create'
    # Parse fixed keys; never source a configuration file as shell code.
    RAM='' CPU='' SIZE='' LOGIN='' PORT=''
    while IFS='=' read -r key val; do
        case "$key" in
            RAM) RAM=$val;; CPU) CPU=$val;; SIZE) SIZE=$val;;
            LOGIN) LOGIN=$val;; PORT) PORT=$val;;
        esac
    done < "$CONF"
    num "$RAM" 1 512 && num "$CPU" 1 128 && num "$SIZE" 8 2048 &&
    num "$PORT" 1024 65535 && [[ $LOGIN =~ ^[a-z_][a-z0-9_-]{0,30}$ ]] || die 'Invalid saved configuration.'
}
lock() {
    need flock
    exec 9>"$STATE/manager.lock"
    flock -x 9
}
unlock() { flock -u 9; exec 9>&-; }
running() {
    local pid arg found=0
    [[ -r $PID ]] || return 1
    read -r pid < "$PID" || return 1
    [[ $pid =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null || return 1
    [[ -r /proc/$pid/cmdline ]] || return 1
    while IFS= read -r -d '' arg; do
        [[ $arg == "file=$DISK,format=qcow2,if=virtio" ]] && found=1
    done < "/proc/$pid/cmdline"
    (( found == 1 ))
}
install_deps() {
    local missing=0 cmd
    for cmd in qemu-system-x86_64 qemu-img cloud-localds curl ssh ssh-keyscan openssl python3 sha256sum; do
        command -v "$cmd" >/dev/null 2>&1 || missing=1
    done
    if (( missing )); then
        need apt-get
        local -a elevated=()
        if (( EUID != 0 )); then need sudo; elevated=(sudo); fi
        say 'Installing QEMU and cloud-image dependencies (requires permitted package network)...'
        "${elevated[@]}" apt-get update
        "${elevated[@]}" apt-get install -y --no-install-recommends qemu-system-x86 qemu-utils cloud-image-utils curl openssh-client openssl python3 ca-certificates
    fi
    for cmd in qemu-system-x86_64 qemu-img cloud-localds curl ssh ssh-keyscan openssl python3 sha256sum; do need "$cmd"; done
}
check_resources() {
    local mem limit available free_kb
    mem=$(awk '/^MemAvailable:/ {print $2*1024; exit}' /proc/meminfo)
    # Account for a typical cgroup v2 sandbox's memory cap and current usage.
    available=$(awk -v m="${mem:-0}" 'BEGIN {printf "%.0f",m}')
    local cg max cur cgdir
    cg=$(awk -F: '$1==0 {print $3; exit}' /proc/self/cgroup)
    cgdir="/sys/fs/cgroup${cg%/}"
    [[ -r $cgdir/memory.max ]] || cgdir=/sys/fs/cgroup
    while [[ $cgdir == /sys/fs/cgroup* ]]; do
        if [[ -r $cgdir/memory.max && -r $cgdir/memory.current ]]; then
            read -r max < "$cgdir/memory.max"; read -r cur < "$cgdir/memory.current"
            if [[ $max =~ ^[0-9]+$ && $cur =~ ^[0-9]+$ ]]; then
                limit=$((max-cur)); (( limit >= available )) || available=$limit
            fi
        fi
        [[ $cgdir == /sys/fs/cgroup ]] && break
        cgdir=${cgdir%/*}
    done
    if (( available < RAM*1073741824 + 268435456 )); then
        die "Not enough currently available RAM for ${RAM} GiB plus QEMU overhead. Reduce RAM or stop other workloads."
    fi
    if (( CPU > $(nproc) )); then say 'Warning: vCPU count exceeds visible host CPU count.'; fi
}
create() {
    lock
    [[ ! -e $VM ]] || die 'A VM directory already exists; refusing to overwrite it. Use vps to reconnect.'
    [[ $(uname -m) == x86_64 ]] || die 'This version requires an x86_64 Linux host.'
    say 'Create one Ubuntu 22.04 LTS virtual machine'
    read_tty 'RAM in GiB [2]: ' RAM; RAM=${RAM:-2}
    read_tty 'vCPU cores [2]: ' CPU; CPU=${CPU:-2}
    read_tty 'Virtual disk in GiB [10]: ' SIZE; SIZE=${SIZE:-10}
    read_tty 'Linux username [ubuntu]: ' LOGIN; LOGIN=${LOGIN:-ubuntu}
    read_tty 'Local SSH port [2222]: ' PORT; PORT=${PORT:-2222}
    num "$RAM" 1 512 && num "$CPU" 1 128 && num "$SIZE" 8 2048 && num "$PORT" 1024 65535 || die 'Invalid resource or port value.'
    [[ $LOGIN =~ ^[a-z_][a-z0-9_-]{0,30}$ && $LOGIN != root ]] || die 'Choose a valid non-root Linux username.'
    local pass confirm hash tmp expected actual url filename free_kb
    IFS= read -r -s -p 'New VM password (at least 12 characters): ' pass </dev/tty; say ''
    IFS= read -r -s -p 'Confirm password: ' confirm </dev/tty; say ''
    [[ ${#pass} -ge 12 && $pass == "$confirm" ]] || die 'Passwords do not match or are too short.'
    check_resources
    install_deps
    hash=$(printf '%s\n' "$pass" | openssl passwd -6 -stdin)
    unset pass confirm
    free_kb=$(df -Pk "$STATE" | awk 'END {print $4}')
    (( free_kb >= 2*1024*1024 )) || die 'At least 2 GiB of physical free disk space is needed to begin.'
    if (( free_kb < SIZE*1024*1024 )); then
        say 'Warning: QCOW2 disk is thin-provisioned. It can run out of physical host disk as it grows.'
        read_tty 'Continue with sparse disk? [y/N]: ' answer
        [[ $answer == y || $answer == Y ]] || die 'Creation cancelled.'
    fi
    tmp=$(mktemp -d "$STATE/.create.XXXXXX")
    # Clean staging on failed/interrupted creation; never remove an existing VM.
    trap 'rm -rf -- "$tmp"' EXIT
    filename=jammy-server-cloudimg-amd64.img
    url=https://cloud-images.ubuntu.com/jammy/current
    say 'Downloading official Ubuntu cloud image...'
    curl --fail --location --retry 2 --connect-timeout 15 "$url/$filename" -o "$tmp/disk.qcow2"
    curl --fail --location --retry 2 --connect-timeout 15 "$url/SHA256SUMS" -o "$tmp/SHA256SUMS"
    expected=$(awk -v f="$filename" '{n=$2; sub(/^\*/,"",n); if(n==f){print $1; exit}}' "$tmp/SHA256SUMS")
    [[ $expected =~ ^[a-fA-F0-9]{64}$ ]] || die 'Image checksum not found.'
    actual=$(sha256sum "$tmp/disk.qcow2" | awk '{print $1}')
    [[ ${actual,,} == ${expected,,} ]] || die 'Image checksum mismatch.'
    qemu-img info "$tmp/disk.qcow2" >/dev/null
    qemu-img resize -f qcow2 "$tmp/disk.qcow2" "${SIZE}G"
    cat > "$tmp/user-data" <<CLOUD
#cloud-config
users:
  - name: $LOGIN
    groups: [adm, sudo]
    shell: /bin/bash
    sudo: 'ALL=(ALL) NOPASSWD:ALL'
    lock_passwd: false
    passwd: '$hash'
ssh_pwauth: true
disable_root: true
chpasswd:
  expire: false
CLOUD
    printf 'instance-id: rdx-%s\nlocal-hostname: rdx-vps\n' "$(openssl rand -hex 8)" > "$tmp/meta-data"
    cloud-localds "$tmp/seed.img" "$tmp/user-data" "$tmp/meta-data"
    rm -f -- "$tmp/user-data" "$tmp/meta-data" "$tmp/SHA256SUMS"
    printf 'RAM=%s\nCPU=%s\nSIZE=%s\nLOGIN=%s\nPORT=%s\n' "$RAM" "$CPU" "$SIZE" "$LOGIN" "$PORT" > "$tmp/settings"
    mv -- "$tmp" "$VM"
    trap - EXIT
    ok 'VM created. Settings and disk saved.'
    unlock
    connect
}
start_locked() {
    load
    if running; then ok 'VM is already running.'; return; fi
    need qemu-system-x86_64; need python3
    check_resources
    [[ $STATE != *','* && $STATE != *$'\n'* && ${#SOCK} -lt 104 ]] || die 'State path is unsuitable for QEMU. Use a shorter RDX_STATE_DIR without commas.'
    # Bind only to loopback. Provider-authorized forwarding is separate.
    python3 - "$PORT" <<'PY'
import socket, sys
with socket.socket() as s:
    try: s.bind(('127.0.0.1', int(sys.argv[1])))
    except OSError as e: sys.exit('SSH port unavailable: ' + str(e))
PY
    rm -f -- "$PID" "$SOCK"
    # Use portable software emulation by default; KVM is not required.
    local -a accel=(-accel tcg)
    # No attempt to bypass provider controls.
    say 'Starting existing VM in background...'
    qemu-system-x86_64 "${accel[@]}" -m "${RAM}G" -smp "$CPU" \
        -name rdx-vps -drive "file=$DISK,format=qcow2,if=virtio" \
        -drive "file=$SEED,format=raw,if=virtio,readonly=on" \
        -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:$PORT-:22" \
        -device virtio-net-pci,netdev=net0 -display none -monitor none \
        -serial "file:$LOG" -qmp "unix:$SOCK,server=on,wait=off" \
        -pidfile "$PID" -daemonize 9>&-
    running || die 'QEMU did not stay running. Check console log.'
    ok "VM running. Local SSH port: $PORT"
}
start() { lock; start_locked; unlock; }
connect() {
    start
    load
    need ssh; need ssh-keyscan
    say 'Waiting for SSH (first boot may take several minutes)...'
    local i
    for ((i=0;i<120;i++)); do
        running || die 'VM stopped. Run vps logs.'
        if ssh-keyscan -T 2 -p "$PORT" 127.0.0.1 2>/dev/null | grep 'ssh-' >/dev/null; then
            say 'Enter the password you chose. Exit SSH to return; the VM stays running.'
            ssh -o "UserKnownHostsFile=$VM/known_hosts" -o StrictHostKeyChecking=ask -o ConnectTimeout=10 -p "$PORT" "$LOGIN@127.0.0.1"
            return
        fi
        sleep 2
    done
    die 'SSH not ready yet. Run vps logs, then try vps again.'
}
stop_locked() {
    load
    if ! running; then ok 'VM is already stopped.'; return; fi
    need python3
    say 'Requesting graceful guest shutdown...'
    python3 - "$SOCK" <<'PY'
import json, socket, sys
with socket.socket(socket.AF_UNIX) as s:
    s.settimeout(8)
    s.connect(sys.argv[1])
    with s.makefile('rwb') as f:
        greeting=json.loads(f.readline())
        if 'QMP' not in greeting: raise SystemExit('Invalid QMP greeting')
        for cmd in ('qmp_capabilities','system_powerdown'):
            f.write((json.dumps({'execute':cmd,'id':cmd})+'\n').encode()); f.flush()
            while True:
                line=f.readline()
                if not line: raise SystemExit('QMP disconnected')
                msg=json.loads(line)
                if msg.get('id')==cmd:
                    if 'error' in msg: raise SystemExit(str(msg['error']))
                    break
PY
    local i
    for ((i=0;i<60;i++)); do
        if ! running; then ok 'VM stopped. Disk preserved.'; return; fi
        sleep 2
    done
    die 'Guest has not shut down. Connect with vps and run sudo poweroff; no forced termination performed.'
}
stop() { lock; stop_locked; unlock; }
restart() { lock; stop_locked; start_locked; unlock; }
status() {
    if ! exists; then say 'Status: NOT CREATED'; return; fi
    load
    if running; then ok 'Status: RUNNING (QEMU process)'; else say 'Status: STOPPED'; fi
    printf 'OS: Ubuntu 22.04 LTS\nRAM: %s GiB | CPU: %s | Virtual disk: %s GiB\nSSH: %s@127.0.0.1:%s\nData: %s\n' "$RAM" "$CPU" "$SIZE" "$LOGIN" "$PORT" "$VM"
    du -h "$DISK" | awk '{print "Physical disk used: " $1}'
}
logs() { exists || die 'No VM created.'; [[ -f $LOG ]] || die 'No console log yet.'; tail -n 80 "$LOG"; }
ports() {
    lock; load
    ! running || die 'Stop the VM before changing its SSH port.'
    local new tmp
    read_tty "Local SSH port [$PORT]: " new; new=${new:-$PORT}
    num "$new" 1024 65535 || die 'Invalid port.'
    tmp=$(mktemp "$VM/.settings.XXXXXX")
    printf 'RAM=%s\nCPU=%s\nSIZE=%s\nLOGIN=%s\nPORT=%s\n' "$RAM" "$CPU" "$SIZE" "$LOGIN" "$new" > "$tmp"
    mv -f -- "$tmp" "$CONF"; unlock; ok 'SSH port saved.'
}
help_text() {
    cat <<'HELP'
RDX VPS Manager 2.0
  vps          Connect (or create on first use)
  vps create   Create one Ubuntu VM
  vps start    Start in background
  vps stop     Graceful shutdown
  vps restart  Restart VM
  vps status   Show configuration and process state
  vps port     Change local SSH port (when stopped)
  vps logs     Show recent guest console output
  vps menu     Interactive dashboard
HELP
}
menu() {
    local choice action
    while true; do
        printf '\n%s╔════════════════════════════════╗\n║   R D X  ·  VPS MANAGER  2.0   ║\n╚════════════════════════════════╝%s\n' "$CY" "$NC"
        if running; then printf '%s● RUNNING%s\n' "$GR" "$NC"; elif exists; then say '○ STOPPED'; else say '○ NOT CREATED'; fi
        printf '\n  1  Create VPS\n  2  Connect VPS\n  3  Start VPS\n  4  Stop VPS\n  5  Restart VPS\n  6  VPS information\n  7  Change SSH port\n  8  Console logs\n  0  Exit\n\n'
        read_tty 'RDX > ' choice || return
        # A separate invocation retains errexit and isolates failed operations.
        case "$choice" in
            1) action=create;; 2) action=connect-existing;; 3) action=start;;
            4) action=stop;; 5) action=restart;; 6) action=status;;
            7) action=port;; 8) action=logs;; 0) return;;
            *) err 'Invalid selection.'; continue;;
        esac
        "$0" "$action" || err 'Operation failed; returning to menu.' 
    done
}
case "${1:-connect}" in
    connect) if exists; then connect; else create; fi ;;
    connect-existing) connect;; create) create;; start) start;; stop) stop;; restart) restart;;
    status) status;; port) ports;; logs) logs;; menu) menu;;
    help|-h|--help) help_text;; *) help_text; exit 2;;
esac
MANAGER
chmod 755 "$TMP"
bash -n "$TMP"
mv -f -- "$TMP" "$BIN_DIR/vps"
trap - EXIT
# Persist PATH for future Bash login and interactive shells, without duplicating lines.
if [[ $BIN_DIR == "$HOME/.local/bin" ]]; then
    PATH_LINE='export PATH="$HOME/.local/bin:$PATH"'
    for profile in "$HOME/.bashrc" "$HOME/.profile"; do
        [[ -f $profile ]] || touch "$profile"
        grep -Fqx "$PATH_LINE" "$profile" || printf '\n%s\n' "$PATH_LINE" >> "$profile"
    done
    # /usr/local/bin is already in PATH on most Linux sandboxes; only link if free.
    if [[ -w /usr/local/bin && ! -e /usr/local/bin/vps && ! -L /usr/local/bin/vps ]]; then
        ln -s "$BIN_DIR/vps" /usr/local/bin/vps || true
    fi
fi
printf '\nRDX VPS Manager installed: %s/vps\n' "$BIN_DIR"
printf 'If vps is not found in this shell, run: export PATH="$HOME/.local/bin:$PATH"\n'
if [[ ${1:-} != --no-menu ]]; then exec "$BIN_DIR/vps" menu; fi
