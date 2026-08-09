#!/usr/bin/env bash
set -euo pipefail

# One-shot bootstrap for the concrete Semaphore UI reference LXC. It is not a
# recovery tool, upgrade path, or general installer and must not run against
# VMID 104 again.

readonly VMID=104
readonly HOSTNAME=semaphore
readonly TEMPLATE=local:vztmpl/ubuntu-26.04-standard_26.04-1_amd64.tar.zst
readonly STORAGE=local-lvm
readonly BRIDGE=vmbr0
readonly POSTGRESQL_VMID=101
readonly DATABASE_SECRET=/secrets/database-service/allocations/semaphore/application-password
readonly GUEST_BOOTSTRAP=/run/semaphore-bootstrap
readonly SEMAPHORE_VERSION=2.19.7
readonly SEMAPHORE_PACKAGE=semaphore_${SEMAPHORE_VERSION}_linux_amd64.deb
readonly SEMAPHORE_CHECKSUMS=semaphore_${SEMAPHORE_VERSION}_checksums.txt
readonly SEMAPHORE_SHA256=ec52dd3484dc2f33549835c11c0071b011a4fa13f6017c817eebb8c2118cfff1
readonly SEMAPHORE_RELEASE=https://github.com/semaphoreui/semaphore/releases/download/v${SEMAPHORE_VERSION}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

require_root() {
  [[ ${EUID} -eq 0 ]] || die "run as root"
}

schema_object_count() {
  local database=$1
  pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d "$database" -Atqc \
    "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relkind IN ('r','p','S','v','m','f');"
}

preflight() {
  local available_kib repo_root template_path

  repo_root=$(git rev-parse --show-toplevel)
  [[ -z $(git -C "$repo_root" status --short) ]] || die "repository is not clean"
  [[ $(git -C "$repo_root" rev-parse HEAD) == $(git -C "$repo_root" rev-parse origin/main) ]] ||
    die "HEAD does not match origin/main"

  [[ $(pct status "$POSTGRESQL_VMID") == 'status: running' ]] || die "PostgreSQL LXC is not running"
  pct config "$POSTGRESQL_VMID" | grep -Fxq 'hostname: postgresql-main'
  pct exec "$POSTGRESQL_VMID" -- ip -4 -o address show dev eth0 scope global | grep -Fq '10.10.20.10/16'
  # shellcheck disable=SC2016
  [[ $(pct exec "$POSTGRESQL_VMID" -- dpkg-query -W -f='${Version}' postgresql-18) == 18.4-0ubuntu0.26.04.1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- systemctl is-active postgresql.service) == active ]]
  pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- pg_isready -q
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc 'SHOW ssl;') == on ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc 'SHOW password_encryption;') == scram-sha-256 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc 'SHOW listen_addresses;') == 'localhost,10.10.20.10' ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc "SELECT count(*) FROM pg_database WHERE datname='semaphore';") == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc "SELECT count(*) FROM pg_roles WHERE rolname='semaphore' AND rolcanlogin;") == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc "SELECT count(*) FROM pg_roles WHERE rolname='semaphore_owner' AND NOT rolcanlogin;") == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc "SELECT count(*) FROM pg_auth_members am JOIN pg_roles member ON member.oid=am.member JOIN pg_roles parent ON parent.oid=am.roleid WHERE member.rolname='semaphore' AND parent.rolname='semaphore_owner';") == 1 ]]
  [[ $(schema_object_count semaphore) == 0 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- grep -Fxc 'hostssl openbao openbao 10.10.30.10/32 scram-sha-256' /etc/postgresql/18/main/pg_hba.conf) == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- grep -Fxc 'hostssl gitea gitea 10.10.40.10/32 scram-sha-256' /etc/postgresql/18/main/pg_hba.conf) == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- grep -Fxc 'hostssl semaphore semaphore 10.10.100.10/32 scram-sha-256' /etc/postgresql/18/main/pg_hba.conf) == 0 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- grep -Fxc 'hostssl nodered nodered 10.10.100.20/32 scram-sha-256' /etc/postgresql/18/main/pg_hba.conf) == 0 ]]

  [[ -f $DATABASE_SECRET && ! -L $DATABASE_SECRET && -s $DATABASE_SECRET ]] ||
    die "database secret is missing or unsafe"
  [[ $(stat -Lc '%U:%G %a' "$DATABASE_SECRET") == 'root:root 600' ]] ||
    die "unsafe database secret metadata"
  [[ ! -e /secrets/semaphore && ! -L /secrets/semaphore ]] || die "Semaphore secrets path already exists"

  ! pct status "$VMID" >/dev/null 2>&1 || die "VMID $VMID already exists"
  [[ ! -e /etc/pve/lxc/104.conf ]] || die "LXC configuration already exists"
  ! pct list | awk 'NR > 1 {print $3}' | grep -Fxq "$HOSTNAME" || die "hostname already exists"
  ! qm list | awk 'NR > 1 {print $2}' | grep -Fxq "$HOSTNAME" || die "VM hostname already exists"
  ! lvs --noheadings -o lv_name | tr -d ' ' | grep -Eq '^vm-104-' || die "VMID storage volume exists"
  [[ ! -e /var/lib/lxc/104 ]] || die "LXC filesystem path already exists"
  pvesm status --storage "$STORAGE" | awk '$1 == "local-lvm" && $3 == "active" {found=1} END {exit !found}' ||
    die "$STORAGE is not active"
  available_kib=$(pvesm status --storage "$STORAGE" | awk '$1 == "local-lvm" {print $6}')
  [[ $available_kib =~ ^[0-9]+$ ]] || die "cannot determine free storage"
  (( available_kib >= 30 * 1024 * 1024 )) || die "less than 30 GiB available"
  ip link show dev "$BRIDGE" >/dev/null 2>&1 || die "$BRIDGE is missing"
  template_path=$(pvesm path "$TEMPLATE")
  [[ -f $template_path ]] || die "Ubuntu 26.04 template is missing"
  ! grep -RqsF '10.10.100.10' /etc/pve/lxc /etc/pve/qemu-server || die "target address appears in a guest configuration"
  ! ip -4 address show | grep -Fq '10.10.100.10/' || die "target address is assigned to the host"
  ! ip neigh show | awk '$1 == "10.10.100.10" && $NF !~ /FAILED|INCOMPLETE/ {found=1} END {exit !found}' ||
    die "active neighbor entry conflicts with target address"
  if command -v arping >/dev/null 2>&1; then
    arping -D -c 3 -w 3 -I "$BRIDGE" 10.10.100.10 >/dev/null 2>&1 || die "duplicate address detected"
  fi
}

create_lxc() {
  (
    umask 022
    pct create "$VMID" "$TEMPLATE" \
      --hostname "$HOSTNAME" \
      --arch amd64 \
      --ostype ubuntu \
      --unprivileged 1 \
      --features nesting=1 \
      --cores 2 \
      --memory 4096 \
      --swap 1024 \
      --rootfs "$STORAGE:30" \
      --net0 "name=eth0,bridge=$BRIDGE,ip=10.10.100.10/16,gw=10.10.0.1,type=veth,firewall=1" \
      --nameserver 10.10.0.1 \
      --onboot 1 \
      --start 0
  )

  [[ $(pct status "$VMID") == 'status: stopped' ]]
  pct config "$VMID" | grep -Fxq 'cores: 2'
  pct config "$VMID" | grep -Fxq 'features: nesting=1'
  pct config "$VMID" | grep -Fxq 'hostname: semaphore'
  pct config "$VMID" | grep -Fxq 'memory: 4096'
  pct config "$VMID" | grep -Fxq 'nameserver: 10.10.0.1'
  pct config "$VMID" | grep -Fxq 'onboot: 1'
  pct config "$VMID" | grep -Fxq 'rootfs: local-lvm:vm-104-disk-0,size=30G'
  pct config "$VMID" | grep -Fxq 'swap: 1024'
  pct config "$VMID" | grep -Fxq 'unprivileged: 1'
  pct config "$VMID" | grep -Eq '^net0: name=eth0,bridge=vmbr0,firewall=1,gw=10\.10\.0\.1,hwaddr=[^,]+,ip=10\.10\.100\.10/16,type=veth$'
  if pct config "$VMID" | grep -Eq '^(mp[0-9]+|dev[0-9]+|hostpci[0-9]+|usb[0-9]+):'; then
    die "unexpected LXC device or mountpoint"
  fi
  ! pct pending "$VMID" | grep -q '^pending '
}

start_and_check_guest() {
  local ipv4 ready=0 route state

  pct start "$VMID"
  for _ in $(seq 1 60); do
    state=$(pct exec "$VMID" -- systemctl is-system-running 2>/dev/null || true)
    ipv4=$(pct exec "$VMID" -- ip -o -4 address show dev eth0 scope global 2>/dev/null || true)
    route=$(pct exec "$VMID" -- ip -4 route show default 2>/dev/null || true)
    if [[ $state == running && $ipv4 == *'10.10.100.10/16'* && $route == *'default via 10.10.0.1 '* ]]; then
      ready=1
      break
    fi
    sleep 2
  done
  (( ready == 1 )) || die "guest boot readiness timed out"
  pct exec "$VMID" -- grep -Fxq 'VERSION_ID="26.04"' /etc/os-release
  [[ $(pct exec "$VMID" -- uname -m) == x86_64 ]]
  [[ $(pct exec "$VMID" -- dpkg --print-architecture) == amd64 ]]
  pct exec "$VMID" -- getent ahostsv4 archive.ubuntu.com >/dev/null
  pct exec "$VMID" -- python3 -c \
    'import urllib.request; assert urllib.request.urlopen("https://archive.ubuntu.com/ubuntu/", timeout=15).status == 200'
  [[ $(pct exec "$VMID" -- systemctl --failed --no-legend --plain | wc -l) -eq 0 ]]
}

allow_semaphore_database_client() {
  pct exec "$POSTGRESQL_VMID" -- python3 - <<'PY'
import os
import pathlib
import stat

path = pathlib.Path('/etc/postgresql/18/main/pg_hba.conf')
rule = 'hostssl semaphore semaphore 10.10.100.10/32 scram-sha-256'
allowed_remote = {
    'hostssl openbao openbao 10.10.30.10/32 scram-sha-256',
    'hostssl gitea gitea 10.10.40.10/32 scram-sha-256',
}
text = path.read_text(encoding='utf-8')
active = [line.strip() for line in text.splitlines() if line.strip() and not line.lstrip().startswith('#')]
if active.count(rule) != 0:
    raise RuntimeError('Semaphore HBA rule already exists')
for expected in allowed_remote:
    if active.count(expected) != 1:
        raise RuntimeError(f'unexpected required HBA source state: {expected}')
for line in active:
    fields = line.split()
    if fields[0].startswith('host') and len(fields) >= 5 and fields[3] not in {'127.0.0.1/32', '::1/128'} and line not in allowed_remote:
        raise RuntimeError(f'unexpected existing remote HBA rule: {line}')
st = path.stat()
temporary = path.with_name('.pg_hba.conf.ralf-semaphore.tmp')
fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, stat.S_IMODE(st.st_mode))
try:
    os.fchown(fd, st.st_uid, st.st_gid)
    payload = (text.rstrip('\n') + '\n' + rule + '\n').encode('utf-8')
    view = memoryview(payload)
    while view:
        written = os.write(fd, view)
        view = view[written:]
    os.fsync(fd)
finally:
    os.close(fd)
os.replace(temporary, path)
directory_fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
try:
    os.fsync(directory_fd)
finally:
    os.close(directory_fd)
PY
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc 'SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL;') == 0 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- grep -Fxc 'hostssl semaphore semaphore 10.10.100.10/32 scram-sha-256' /etc/postgresql/18/main/pg_hba.conf) == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- grep -Fxc 'hostssl openbao openbao 10.10.30.10/32 scram-sha-256' /etc/postgresql/18/main/pg_hba.conf) == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- grep -Fxc 'hostssl gitea gitea 10.10.40.10/32 scram-sha-256' /etc/postgresql/18/main/pg_hba.conf) == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- grep -Fxc 'hostssl nodered nodered 10.10.100.20/32 scram-sha-256' /etc/postgresql/18/main/pg_hba.conf) == 0 ]]
  pct exec "$POSTGRESQL_VMID" -- pg_ctlcluster 18 main reload
  [[ $(pct exec "$POSTGRESQL_VMID" -- systemctl is-active postgresql.service) == active ]]
  pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- pg_isready -q
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc 'SHOW listen_addresses;') == 'localhost,10.10.20.10' ]]
}

install_base_packages() {
  if pct exec "$VMID" -- sh -c \
    'grep -RilE "apt\.postgresql\.org|postgresql\.org/pub/repos/apt|PGDG" /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null'; then
    die "PGDG source is present"
  fi
  pct exec "$VMID" -- apt-get update
  pct exec "$VMID" -- env DEBIAN_FRONTEND=noninteractive \
    apt-get install -y --no-install-recommends \
      ca-certificates curl git openssh-client ansible-core python3 postgresql-client-18
  pct exec "$VMID" -- git --version
  pct exec "$VMID" -- ansible --version
  pct exec "$VMID" -- psql --version
  pct exec "$VMID" -- python3 --version
}

check_database_connection() {
  pct exec "$VMID" -- install -d -o root -g root -m 0700 "$GUEST_BOOTSTRAP"
  pct push "$VMID" "$DATABASE_SECRET" "$GUEST_BOOTSTRAP/database-password" --perms 0600
  pct exec "$VMID" -- chown root:root "$GUEST_BOOTSTRAP/database-password"
  pct exec "$VMID" -- python3 - <<'PY'
import os
import pathlib
import subprocess

bundle = pathlib.Path('/run/semaphore-bootstrap')
secret_path = bundle / 'database-password'
pgpass = bundle / 'database.pgpass'
password = secret_path.read_text(encoding='ascii')
try:
    fd = os.open(pgpass, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        os.write(fd, f'10.10.20.10:5432:*:semaphore:{password}\n'.encode('ascii'))
        os.fsync(fd)
    finally:
        os.close(fd)
    env = {'PATH': '/usr/bin:/bin', 'PGPASSFILE': str(pgpass), 'PGSSLMODE': 'require', 'PGCONNECT_TIMEOUT': '10'}
    own = subprocess.run(
        ['psql', '-X', '--no-psqlrc', '--host', '10.10.20.10', '--username', 'semaphore', '--dbname', 'semaphore', '--tuples-only', '--no-align', '--command', 'SELECT current_database(),current_user,(SELECT ssl FROM pg_stat_ssl WHERE pid=pg_backend_pid());'],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
    )
    if own.returncode or own.stdout.strip() != 'semaphore|semaphore|t':
        raise RuntimeError('redacted Semaphore PostgreSQL validation failure')
    for foreign in ('gitea', 'openbao', 'nodered'):
        denied = subprocess.run(
            ['psql', '-X', '--no-psqlrc', '--host', '10.10.20.10', '--username', 'semaphore', '--dbname', foreign, '--command', 'SELECT 1;'],
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, env=env,
        )
        if denied.returncode == 0:
            raise RuntimeError(f'cross-allocation access unexpectedly succeeded for {foreign}')
finally:
    pgpass.unlink(missing_ok=True)
    secret_path.unlink(missing_ok=True)
PY
}

install_semaphore_package() {
  pct exec "$VMID" -- curl --fail --silent --show-error --location \
    --output "$GUEST_BOOTSTRAP/$SEMAPHORE_CHECKSUMS" "$SEMAPHORE_RELEASE/$SEMAPHORE_CHECKSUMS"
  pct exec "$VMID" -- curl --fail --silent --show-error --location \
    --output "$GUEST_BOOTSTRAP/$SEMAPHORE_PACKAGE" "$SEMAPHORE_RELEASE/$SEMAPHORE_PACKAGE"
  pct exec "$VMID" -- python3 - "$SEMAPHORE_SHA256" <<'PY'
import hashlib
import sys
from pathlib import Path

expected = sys.argv[1]
bundle = Path('/run/semaphore-bootstrap')
package = bundle / 'semaphore_2.19.7_linux_amd64.deb'
checksums = bundle / 'semaphore_2.19.7_checksums.txt'
entries = {}
for line in checksums.read_text(encoding='ascii').splitlines():
    fields = line.split()
    if len(fields) == 2:
        entries[fields[1].lstrip('*')] = fields[0].lower()
if entries.get(package.name) != expected:
    raise RuntimeError('official checksum file does not contain pinned package hash')
if hashlib.sha256(package.read_bytes()).hexdigest() != expected:
    raise RuntimeError('Semaphore package checksum mismatch')
PY
  pct exec "$VMID" -- dpkg-deb --contents "$GUEST_BOOTSTRAP/$SEMAPHORE_PACKAGE"
  pct exec "$VMID" -- test ! -e /etc/semaphore
  pct exec "$VMID" -- test ! -e /var/lib/semaphore
  pct exec "$VMID" -- apt-get install -y "$GUEST_BOOTSTRAP/$SEMAPHORE_PACKAGE"
  [[ $(pct exec "$VMID" -- semaphore version) == 2.19.7-* ]]
  pct exec "$VMID" -- rm -- "$GUEST_BOOTSTRAP/$SEMAPHORE_PACKAGE" "$GUEST_BOOTSTRAP/$SEMAPHORE_CHECKSUMS"
}

create_account_and_directories() {
  if ! pct exec "$VMID" -- getent group semaphore >/dev/null; then
    pct exec "$VMID" -- groupadd --system semaphore
  fi
  if ! pct exec "$VMID" -- getent passwd semaphore >/dev/null; then
    pct exec "$VMID" -- useradd --system --gid semaphore --home-dir /var/lib/semaphore --shell /usr/sbin/nologin semaphore
  fi
  [[ $(pct exec "$VMID" -- id -Gn semaphore) == semaphore ]]
  pct exec "$VMID" -- install -d -o root -g semaphore -m 0750 /etc/semaphore
  pct exec "$VMID" -- install -d -o semaphore -g semaphore -m 0750 \
    /var/lib/semaphore /var/lib/semaphore/tmp /var/lib/semaphore/repositories \
    /var/lib/semaphore/secrets /var/lib/semaphore/ssh-agent
}

create_host_secrets() {
  /usr/bin/python3 - <<'PY'
import base64
import os
import secrets
import stat

root_fd = os.open('/secrets', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
opened = [root_fd]
try:
    st = os.fstat(root_fd)
    if st.st_uid != 0 or st.st_gid != 0 or stat.S_IMODE(st.st_mode) != 0o700:
        raise RuntimeError('unsafe /secrets metadata')
    os.mkdir('semaphore', 0o700, dir_fd=root_fd)
    semaphore_fd = os.open('semaphore', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=root_fd)
    opened.append(semaphore_fd)
    os.fchown(semaphore_fd, 0, 0)
    os.fchmod(semaphore_fd, 0o700)
    os.fsync(root_fd)
    directories = {}
    for name in ('runtime', 'bootstrap'):
        os.mkdir(name, 0o700, dir_fd=semaphore_fd)
        directory_fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=semaphore_fd)
        opened.append(directory_fd)
        os.fchown(directory_fd, 0, 0)
        os.fchmod(directory_fd, 0o700)
        os.fsync(semaphore_fd)
        directories[name] = directory_fd
    values = {
        ('runtime', 'cookie-hash'): base64.b64encode(secrets.token_bytes(32)),
        ('runtime', 'cookie-encryption'): base64.b64encode(secrets.token_bytes(32)),
        ('runtime', 'access-key-encryption'): base64.b64encode(secrets.token_bytes(32)),
        ('runtime', 'option-encryption'): base64.b64encode(secrets.token_bytes(32)),
        ('bootstrap', 'initial-admin-password'): secrets.token_urlsafe(48).encode('ascii'),
    }
    for (directory, name), value in values.items():
        expected_length = 44 if directory == 'runtime' else 64
        if len(value) != expected_length or any(byte < 33 or byte > 126 for byte in value):
            raise RuntimeError(f'unexpected generated format for {name}')
        fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=directories[directory])
        try:
            os.fchown(fd, 0, 0)
            os.fchmod(fd, 0o600)
            view = memoryview(value)
            while view:
                written = os.write(fd, view)
                view = view[written:]
            os.fsync(fd)
        finally:
            os.close(fd)
        os.fsync(directories[directory])
finally:
    for fd in reversed(opened):
        os.close(fd)
PY
}

install_configuration() {
  local mapping source target
  for mapping in \
    "$DATABASE_SECRET:database-password" \
    '/secrets/semaphore/runtime/cookie-hash:cookie-hash' \
    '/secrets/semaphore/runtime/cookie-encryption:cookie-encryption' \
    '/secrets/semaphore/runtime/access-key-encryption:access-key-encryption' \
    '/secrets/semaphore/runtime/option-encryption:option-encryption'; do
    source=${mapping%%:*}
    target=${mapping##*:}
    pct push "$VMID" "$source" "$GUEST_BOOTSTRAP/$target" --perms 0600
    pct exec "$VMID" -- chown root:root "$GUEST_BOOTSTRAP/$target"
  done
  pct exec "$VMID" -- python3 - <<'PY'
import grp
import json
import os
import pathlib

bundle = pathlib.Path('/run/semaphore-bootstrap')
names = ('database-password', 'cookie-hash', 'cookie-encryption', 'access-key-encryption', 'option-encryption')
try:
    values = {name: (bundle / name).read_text(encoding='ascii') for name in names}
    config = {
        'dialect': 'postgres',
        'postgres': {
            'host': '10.10.20.10:5432',
            'user': 'semaphore',
            'pass': values['database-password'],
            'name': 'semaphore',
            'options': {'sslmode': 'require', 'application_name': 'semaphore'},
        },
        'interface': '127.0.0.1',
        'port': ':3000',
        'web_host': 'http://127.0.0.1:3000',
        'tmp_path': '/var/lib/semaphore/tmp',
        'dirs': {
            'secrets': '/var/lib/semaphore/secrets',
            'repos': '/var/lib/semaphore/repositories',
            'ssh_agent_sockets': '/var/lib/semaphore/ssh-agent',
        },
        'git_client': 'cmd_git',
        'cookie_hash': values['cookie-hash'],
        'cookie_encryption': values['cookie-encryption'],
        'access_key_encryption': values['access-key-encryption'],
        'option_encryption': values['option-encryption'],
        'schedule': {'timezone': 'Europe/Berlin'},
        'use_remote_runner': False,
        'max_parallel_tasks': 2,
        'non_admin_can_create_project': False,
        'password_login_disable': False,
        'mfa': {'totp': {'enabled': False, 'allow_recovery': True}},
        'log': {'events': {'enabled': False}},
    }
    target = pathlib.Path('/etc/semaphore/config.json')
    if target.exists() or target.is_symlink():
        raise RuntimeError('Semaphore config already exists')
    payload = (json.dumps(config, indent=2, sort_keys=True) + '\n').encode('utf-8')
    temporary = target.with_name('.config.json.ralf-semaphore.tmp')
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o640)
    try:
        os.fchown(fd, 0, grp.getgrnam('semaphore').gr_gid)
        os.fchmod(fd, 0o640)
        view = memoryview(payload)
        while view:
            written = os.write(fd, view)
            view = view[written:]
        os.fsync(fd)
    finally:
        os.close(fd)
    os.replace(temporary, target)
    directory_fd = os.open(target.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    try:
        os.fsync(directory_fd)
    finally:
        os.close(directory_fd)
finally:
    for name in names:
        (bundle / name).unlink(missing_ok=True)
PY
  pct exec "$VMID" -- python3 -c 'import json; json.load(open("/etc/semaphore/config.json", encoding="utf-8"))'
  pct exec "$VMID" -- runuser -u semaphore -- test -r /etc/semaphore/config.json
  ! pct exec "$VMID" -- runuser -u semaphore -- test -w /etc/semaphore/config.json
}

migrate_database() {
  local before_gitea before_nodered before_openbao
  [[ $(schema_object_count semaphore) == 0 ]]
  if pct exec "$VMID" -- pgrep -x semaphore >/dev/null 2>&1; then
    die "Semaphore process is already running"
  fi
  if pct exec "$VMID" -- ss -ltn | awk '$4 ~ /:3000$/ {found=1} END {exit !found}'; then
    die "port 3000 is already in use"
  fi
  before_gitea=$(schema_object_count gitea)
  before_openbao=$(schema_object_count openbao)
  before_nodered=$(schema_object_count nodered)
  pct exec "$VMID" -- python3 - <<'PY'
import json
import pathlib
import subprocess
import sys

config = json.loads(pathlib.Path('/etc/semaphore/config.json').read_text(encoding='utf-8'))
redactions = [
    config['postgres']['pass'].encode('utf-8'),
    config['cookie_hash'].encode('utf-8'),
    config['cookie_encryption'].encode('utf-8'),
    config['access_key_encryption'].encode('utf-8'),
    config['option_encryption'].encode('utf-8'),
]
result = subprocess.run(
    ['runuser', '-u', 'semaphore', '--', 'env', 'HOME=/var/lib/semaphore', 'USER=semaphore', '/usr/bin/semaphore', 'migrate', '--config', '/etc/semaphore/config.json'],
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    check=False,
)
if result.returncode:
    combined = result.stdout + b'\n' + result.stderr
    for secret in redactions:
        combined = combined.replace(secret, b'<redacted>')
    sys.stderr.write(combined[-5000:].decode('utf-8', errors='replace'))
    raise SystemExit(result.returncode)
PY
  (( $(schema_object_count semaphore) > 0 ))
  [[ $(schema_object_count gitea) == "$before_gitea" ]]
  [[ $(schema_object_count openbao) == "$before_openbao" ]]
  [[ $(schema_object_count nodered) == "$before_nodered" ]]
}

create_initial_admin() {
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d semaphore -Atqc 'SELECT count(*) FROM "user";') == 0 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d semaphore -Atqc 'SELECT count(*) FROM user__token;') == 0 ]]
  pct push "$VMID" /secrets/semaphore/bootstrap/initial-admin-password "$GUEST_BOOTSTRAP/initial-admin-password" --perms 0600
  pct exec "$VMID" -- chown root:root "$GUEST_BOOTSTRAP/initial-admin-password"
  pct exec "$VMID" -- python3 - <<'PY'
import pathlib
import subprocess
import sys

secret_path = pathlib.Path('/run/semaphore-bootstrap/initial-admin-password')
password = secret_path.read_text(encoding='ascii')
try:
    if len(password) != 64 or any(character.isspace() or ord(character) < 33 or ord(character) > 126 for character in password):
        raise RuntimeError('unexpected admin password format')
    result = subprocess.run(
        ['runuser', '-u', 'semaphore', '--', 'env', 'HOME=/var/lib/semaphore', 'USER=semaphore', '/usr/bin/semaphore', 'user', 'add', '--admin', '--login', 'semaphore-admin', '--name', 'Semaphore Administrator', '--email', 'semaphore-admin@localhost.invalid', '--password', password, '--config', '/etc/semaphore/config.json'],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=False,
    )
    if result.returncode:
        safe = (result.stdout + '\n' + result.stderr).replace(password, '<redacted>')
        sys.stderr.write(safe[-4000:])
        raise SystemExit(result.returncode)
finally:
    secret_path.unlink(missing_ok=True)
PY
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d semaphore -Atqc "SELECT count(*) FROM \"user\" WHERE username='semaphore-admin' AND email='semaphore-admin@localhost.invalid' AND admin;") == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d semaphore -Atqc 'SELECT count(*) FROM "user";') == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d semaphore -Atqc 'SELECT count(*) FROM user__token;') == 0 ]]
}

install_and_start_service() {
  pct exec "$VMID" -- test ! -e /etc/systemd/system/semaphore.service
  pct exec "$VMID" -- test ! -e /etc/systemd/system/semaphore.service.d
  pct exec "$VMID" -- test -x /usr/bin/semaphore
  pct exec "$VMID" -- runuser -u semaphore -- test -r /etc/semaphore/config.json
  pct exec "$VMID" -- runuser -u semaphore -- test -w /var/lib/semaphore
  pct exec "$VMID" -- python3 - <<'PY'
import os
import pathlib

path = pathlib.Path('/etc/systemd/system/semaphore.service')
payload = b'''[Unit]
Description=Semaphore UI
Documentation=https://semaphoreui.com/docs
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=semaphore
Group=semaphore
WorkingDirectory=/var/lib/semaphore
Environment=HOME=/var/lib/semaphore
Environment=USER=semaphore
ExecStart=/usr/bin/semaphore server --config /etc/semaphore/config.json
ExecReload=/bin/kill -HUP $MAINPID
Restart=on-failure
RestartSec=5
TimeoutStopSec=60
KillSignal=SIGTERM
LimitNOFILE=65535
UMask=0027

NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true
CapabilityBoundingSet=
AmbientCapabilities=
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
ReadWritePaths=/var/lib/semaphore

[Install]
WantedBy=multi-user.target
'''
temporary = path.with_name('.semaphore.service.ralf-semaphore.tmp')
fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o644)
try:
    os.fchown(fd, 0, 0)
    os.fchmod(fd, 0o644)
    view = memoryview(payload)
    while view:
        written = os.write(fd, view)
        view = view[written:]
    os.fsync(fd)
finally:
    os.close(fd)
os.replace(temporary, path)
directory_fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
try:
    os.fsync(directory_fd)
finally:
    os.close(directory_fd)
PY
  pct exec "$VMID" -- systemd-analyze verify /etc/systemd/system/semaphore.service
  pct exec "$VMID" -- systemctl daemon-reload
  pct exec "$VMID" -- systemctl enable semaphore.service
  pct exec "$VMID" -- systemctl start semaphore.service
}

cleanup_guest() {
  local path
  for path in \
    "$GUEST_BOOTSTRAP/database-password" \
    "$GUEST_BOOTSTRAP/database.pgpass" \
    "$GUEST_BOOTSTRAP/cookie-hash" \
    "$GUEST_BOOTSTRAP/cookie-encryption" \
    "$GUEST_BOOTSTRAP/access-key-encryption" \
    "$GUEST_BOOTSTRAP/option-encryption" \
    "$GUEST_BOOTSTRAP/initial-admin-password" \
    "$GUEST_BOOTSTRAP/$SEMAPHORE_PACKAGE" \
    "$GUEST_BOOTSTRAP/$SEMAPHORE_CHECKSUMS"; do
    pct exec "$VMID" -- rm -f -- "$path" >/dev/null 2>&1 || true
  done
  pct exec "$VMID" -- rmdir -- "$GUEST_BOOTSTRAP" >/dev/null 2>&1 || true
}

final_validation() {
  local login_status listeners ready=0 root_status
  for _ in $(seq 1 30); do
    if [[ $(pct exec "$VMID" -- systemctl is-active semaphore.service 2>/dev/null || true) == active ]] &&
      [[ $(pct exec "$VMID" -- ss -ltn 2>/dev/null | awk '$4 ~ /:3000$/ {print $4}') == '127.0.0.1:3000' ]]; then
      ready=1
      break
    fi
    sleep 1
  done
  (( ready == 1 )) || die "Semaphore readiness timed out"
  [[ $(pct exec "$VMID" -- systemctl is-enabled semaphore.service) == enabled ]]
  [[ $(pct exec "$VMID" -- systemctl is-active semaphore.service) == active ]]
  [[ $(pct exec "$VMID" -- systemctl show semaphore.service -p Result --value) == success ]]
  [[ $(pct exec "$VMID" -- systemctl show semaphore.service -p ExecMainStatus --value) == 0 ]]
  [[ $(pct exec "$VMID" -- systemctl show semaphore.service -p NRestarts --value) == 0 ]]
  listeners=$(pct exec "$VMID" -- ss -ltn | awk '$4 ~ /:3000$/ {print $4}')
  [[ $listeners == '127.0.0.1:3000' ]]
  root_status=$(pct exec "$VMID" -- curl -sS -o /dev/null -w '%{http_code}' http://127.0.0.1:3000/)
  login_status=$(pct exec "$VMID" -- curl -sS -o /dev/null -w '%{http_code}' http://127.0.0.1:3000/api/auth/login)
  [[ $root_status == 200 && $login_status == 200 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d semaphore -Atqc "SELECT count(*) FROM \"user\" WHERE username='semaphore-admin' AND admin;") == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d semaphore -Atqc 'SELECT count(*) FROM user__token;') == 0 ]]
  cleanup_guest
  printf 'Semaphore UI 2.19.7 is healthy on 127.0.0.1:3000 with PostgreSQL storage\n'
}

require_root
preflight
create_lxc
start_and_check_guest
trap cleanup_guest EXIT
allow_semaphore_database_client
install_base_packages
check_database_connection
install_semaphore_package
create_account_and_directories
create_host_secrets
install_configuration
migrate_database
create_initial_admin
install_and_start_service
final_validation
trap - EXIT
