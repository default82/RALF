#!/usr/bin/env bash
set -euo pipefail

# One-shot bootstrap for the concrete Gitea reference LXC. It is neither a
# recovery tool nor a general installer and must not run against VMID 103 again.

readonly VMID=103
readonly HOSTNAME=gitea
readonly TEMPLATE=local:vztmpl/ubuntu-26.04-standard_26.04-1_amd64.tar.zst
readonly STORAGE=local-lvm
readonly BRIDGE=vmbr0
readonly POSTGRESQL_VMID=101
readonly DATABASE_SECRET=/secrets/database-service/allocations/gitea/application-password
readonly GUEST_BOOTSTRAP=/run/gitea-bootstrap
readonly GITEA_BINARY=gitea-1.27.1-linux-amd64
readonly GITEA_URL=https://dl.gitea.com/gitea/1.27.1

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

require_root() {
  [[ ${EUID} -eq 0 ]] || die "run as root"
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
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc "SELECT count(*) FROM pg_database WHERE datname='gitea';") == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc "SELECT count(*) FROM pg_roles WHERE rolname='gitea' AND rolcanlogin;") == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc "SELECT count(*) FROM pg_roles WHERE rolname='gitea_owner' AND NOT rolcanlogin;") == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d gitea -Atqc "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relkind IN ('r','p','S','v','m','f');") == 0 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- grep -Fxc 'hostssl openbao openbao 10.10.30.10/32 scram-sha-256' /etc/postgresql/18/main/pg_hba.conf) == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- grep -Fxc 'hostssl gitea gitea 10.10.40.10/32 scram-sha-256' /etc/postgresql/18/main/pg_hba.conf) == 0 ]]

  [[ -f $DATABASE_SECRET && ! -L $DATABASE_SECRET && -s $DATABASE_SECRET ]] || die "database secret is missing or unsafe"
  [[ $(stat -Lc '%U:%G %a' "$DATABASE_SECRET") == 'root:root 600' ]] || die "unsafe database secret metadata"
  [[ ! -e /secrets/gitea && ! -L /secrets/gitea ]] || die "Gitea secrets path already exists"

  ! pct status "$VMID" >/dev/null 2>&1 || die "VMID $VMID already exists"
  [[ ! -e /etc/pve/lxc/103.conf ]] || die "LXC configuration already exists"
  ! pct list | awk 'NR > 1 {print $3}' | grep -Fxq "$HOSTNAME" || die "hostname already exists"
  ! qm list | awk 'NR > 1 {print $2}' | grep -Fxq "$HOSTNAME" || die "VM hostname already exists"
  ! lvs --noheadings -o lv_name | tr -d ' ' | grep -Eq '^vm-103-' || die "VMID storage volume exists"
  [[ ! -e /var/lib/lxc/103 ]] || die "LXC filesystem path already exists"
  pvesm status --storage "$STORAGE" | awk '$1 == "local-lvm" && $3 == "active" {found=1} END {exit !found}' ||
    die "$STORAGE is not active"
  available_kib=$(pvesm status --storage "$STORAGE" | awk '$1 == "local-lvm" {print $6}')
  [[ $available_kib =~ ^[0-9]+$ ]] || die "cannot determine free storage"
  (( available_kib >= 50 * 1024 * 1024 )) || die "less than 50 GiB available"
  ip link show dev "$BRIDGE" >/dev/null 2>&1 || die "$BRIDGE is missing"
  template_path=$(pvesm path "$TEMPLATE")
  [[ -f $template_path ]] || die "Ubuntu 26.04 template is missing"
  ! grep -RqsF '10.10.40.10' /etc/pve/lxc /etc/pve/qemu-server || die "target address appears in a guest configuration"
  ! ip -4 address show | grep -Fq '10.10.40.10/' || die "target address is assigned to the host"
  ! ip neigh show | awk '$1 == "10.10.40.10" && $NF !~ /FAILED|INCOMPLETE/ {found=1} END {exit !found}' ||
    die "active neighbor entry conflicts with target address"
  if command -v arping >/dev/null 2>&1; then
    arping -D -c 3 -w 3 -I "$BRIDGE" 10.10.40.10 >/dev/null 2>&1 || die "duplicate address detected"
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
      --rootfs "$STORAGE:50" \
      --net0 "name=eth0,bridge=$BRIDGE,ip=10.10.40.10/16,gw=10.10.0.1,type=veth,firewall=1" \
      --nameserver 10.10.0.1 \
      --onboot 1 \
      --start 0
  )

  [[ $(pct status "$VMID") == 'status: stopped' ]]
  pct config "$VMID" | grep -Fxq 'cores: 2'
  pct config "$VMID" | grep -Fxq 'features: nesting=1'
  pct config "$VMID" | grep -Fxq 'hostname: gitea'
  pct config "$VMID" | grep -Fxq 'memory: 4096'
  pct config "$VMID" | grep -Fxq 'nameserver: 10.10.0.1'
  pct config "$VMID" | grep -Fxq 'onboot: 1'
  pct config "$VMID" | grep -Fxq 'rootfs: local-lvm:vm-103-disk-0,size=50G'
  pct config "$VMID" | grep -Fxq 'swap: 1024'
  pct config "$VMID" | grep -Fxq 'unprivileged: 1'
  pct config "$VMID" | grep -Eq '^net0: name=eth0,bridge=vmbr0,firewall=1,gw=10\.10\.0\.1,hwaddr=[^,]+,ip=10\.10\.40\.10/16,type=veth$'
  ! pct pending "$VMID" | grep -q '^pending '
}

start_and_check_guest() {
  local ipv4 ready=0 route state

  pct start "$VMID"
  for _ in $(seq 1 60); do
    state=$(pct exec "$VMID" -- systemctl is-system-running 2>/dev/null || true)
    ipv4=$(pct exec "$VMID" -- ip -o -4 address show dev eth0 scope global 2>/dev/null || true)
    route=$(pct exec "$VMID" -- ip -4 route show default 2>/dev/null || true)
    if [[ $state == running && $ipv4 == *'10.10.40.10/16'* && $route == *'default via 10.10.0.1 '* ]]; then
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

allow_gitea_database_client() {
  pct exec "$POSTGRESQL_VMID" -- python3 - <<'PY'
import os
import pathlib
import stat

path = pathlib.Path('/etc/postgresql/18/main/pg_hba.conf')
rule = 'hostssl gitea gitea 10.10.40.10/32 scram-sha-256'
openbao_rule = 'hostssl openbao openbao 10.10.30.10/32 scram-sha-256'
text = path.read_text(encoding='utf-8')
active = [line.strip() for line in text.splitlines() if line.strip() and not line.lstrip().startswith('#')]
if active.count(rule) != 0 or active.count(openbao_rule) != 1:
    raise RuntimeError('unexpected allocation HBA source state')
for line in active:
    fields = line.split()
    if fields[0].startswith('host') and fields[3] not in {'127.0.0.1/32', '::1/128'} and line != openbao_rule:
        raise RuntimeError('unexpected existing remote HBA rule')
st = path.stat()
temporary = path.with_name('.pg_hba.conf.ralf-gitea.tmp')
fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, stat.S_IMODE(st.st_mode))
try:
    os.fchown(fd, st.st_uid, st.st_gid)
    payload = (text.rstrip('\n') + '\n' + rule + '\n').encode('utf-8')
    offset = 0
    while offset < len(payload):
        offset += os.write(fd, payload[offset:])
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
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc "SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL;") == 0 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- grep -Fxc 'hostssl gitea gitea 10.10.40.10/32 scram-sha-256' /etc/postgresql/18/main/pg_hba.conf) == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- grep -Fxc 'hostssl openbao openbao 10.10.30.10/32 scram-sha-256' /etc/postgresql/18/main/pg_hba.conf) == 1 ]]
  pct exec "$POSTGRESQL_VMID" -- pg_ctlcluster 18 main reload
  [[ $(pct exec "$POSTGRESQL_VMID" -- systemctl is-active postgresql.service) == active ]]
}

install_gitea() {
  if pct exec "$VMID" -- sh -c \
    'grep -RilE "apt\.postgresql\.org|postgresql\.org/pub/repos/apt|PGDG" /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null'; then
    die "PGDG source is present"
  fi
  pct exec "$VMID" -- apt-get update
  pct exec "$VMID" -- env DEBIAN_FRONTEND=noninteractive \
    apt-get install -y --no-install-recommends ca-certificates curl git postgresql-client-18
  pct exec "$VMID" -- install -d -o root -g root -m 0700 "$GUEST_BOOTSTRAP"
  pct exec "$VMID" -- curl --fail --silent --show-error --location \
    --output "$GUEST_BOOTSTRAP/$GITEA_BINARY" "$GITEA_URL/$GITEA_BINARY"
  pct exec "$VMID" -- curl --fail --silent --show-error --location \
    --output "$GUEST_BOOTSTRAP/$GITEA_BINARY.sha256" "$GITEA_URL/$GITEA_BINARY.sha256"
  pct exec "$VMID" -- python3 - <<'PY'
import hashlib
from pathlib import Path

expected = '86a7ac26e7f9c9cca0f56c4fac07fff205d5fc3bca0e54af23a204f07b833bc9'
binary = Path('/run/gitea-bootstrap/gitea-1.27.1-linux-amd64')
checksum = Path('/run/gitea-bootstrap/gitea-1.27.1-linux-amd64.sha256')
fields = checksum.read_text(encoding='ascii').strip().split()
if len(fields) != 2 or fields[0].lower() != expected or fields[1].lstrip('*') != binary.name:
    raise RuntimeError('official checksum file does not match the pinned Gitea binary')
if hashlib.sha256(binary.read_bytes()).hexdigest() != expected:
    raise RuntimeError('Gitea binary checksum mismatch')
PY
  pct exec "$VMID" -- install -o root -g root -m 0755 "$GUEST_BOOTSTRAP/$GITEA_BINARY" /usr/local/bin/gitea
  [[ $(pct exec "$VMID" -- /usr/local/bin/gitea --version) =~ ^gitea[[:space:]]version[[:space:]]1\.27\.1([[:space:]]|$) ]]
  pct exec "$VMID" -- rm -- "$GUEST_BOOTSTRAP/$GITEA_BINARY" "$GUEST_BOOTSTRAP/$GITEA_BINARY.sha256"
}

create_account_and_directories() {
  pct exec "$VMID" -- groupadd --system git
  pct exec "$VMID" -- useradd --system --gid git --home-dir /var/lib/gitea --shell /bin/bash git
  pct exec "$VMID" -- install -d -o git -g git -m 0750 \
    /var/lib/gitea /var/lib/gitea/custom /var/lib/gitea/data /var/lib/gitea/log \
    /var/lib/gitea/repositories /var/lib/gitea/tmp
  pct exec "$VMID" -- install -d -o root -g git -m 0750 /etc/gitea /etc/gitea/secrets
}

create_host_runtime_secrets() {
  /usr/bin/python3 - <<'PY'
import os
import secrets
import stat
import subprocess

root_fd = os.open('/secrets', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
opened = [root_fd]
try:
    st = os.fstat(root_fd)
    if st.st_uid != 0 or st.st_gid != 0 or stat.S_IMODE(st.st_mode) != 0o700:
        raise RuntimeError('unsafe /secrets metadata')
    parent_fd = root_fd
    for component in ('gitea', 'runtime'):
        os.mkdir(component, 0o700, dir_fd=parent_fd)
        child_fd = os.open(component, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=parent_fd)
        opened.append(child_fd)
        os.fchown(child_fd, 0, 0)
        os.fchmod(child_fd, 0o700)
        os.fsync(parent_fd)
        parent_fd = child_fd
    runtime_fd = parent_fd
    gitea_fd = opened[-2]
    os.mkdir('bootstrap', 0o700, dir_fd=gitea_fd)
    bootstrap_fd = os.open('bootstrap', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=gitea_fd)
    opened.append(bootstrap_fd)
    os.fchown(bootstrap_fd, 0, 0)
    os.fchmod(bootstrap_fd, 0o700)
    os.fsync(gitea_fd)
    commands = (
        ('secret-key', 'SECRET_KEY'),
        ('internal-token', 'INTERNAL_TOKEN'),
        ('oauth2-jwt-secret', 'JWT_SECRET'),
    )
    for filename, secret_type in commands:
        result = subprocess.run(
            ['pct', 'exec', '103', '--', 'runuser', '-u', 'git', '--', 'env', 'HOME=/var/lib/gitea', 'USER=git', 'GITEA_WORK_DIR=/var/lib/gitea', '/usr/local/bin/gitea', 'generate', 'secret', secret_type],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        if result.returncode:
            raise RuntimeError(f'redacted Gitea secret generation failure for {filename}')
        lines = result.stdout.decode('ascii').splitlines()
        if len(lines) != 1 or not lines[0] or any(character.isspace() or ord(character) < 33 or ord(character) > 126 for character in lines[0]):
            raise RuntimeError(f'unexpected Gitea secret output for {filename}')
        value = lines[0].encode('ascii')
        temporary = f'.{filename}.tmp-{secrets.token_hex(16)}'
        fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=runtime_fd)
        try:
            os.fchown(fd, 0, 0)
            os.fchmod(fd, 0o600)
            os.write(fd, value)
            os.fsync(fd)
        finally:
            os.close(fd)
        try:
            os.link(temporary, filename, src_dir_fd=runtime_fd, dst_dir_fd=runtime_fd, follow_symlinks=False)
            os.fsync(runtime_fd)
        finally:
            os.unlink(temporary, dir_fd=runtime_fd)
finally:
    for fd in reversed(opened):
        os.close(fd)
PY
}

install_configuration() {
  local filename

  for filename in secret-key internal-token oauth2-jwt-secret; do
    pct push "$VMID" "/secrets/gitea/runtime/$filename" "/etc/gitea/secrets/$filename" --perms 0640
    pct exec "$VMID" -- chown root:git "/etc/gitea/secrets/$filename"
  done
  pct push "$VMID" "$DATABASE_SECRET" "$GUEST_BOOTSTRAP/database-password" --perms 0600
  pct exec "$VMID" -- chown root:root "$GUEST_BOOTSTRAP/database-password"
  pct exec "$VMID" -- python3 - <<'PY'
import grp
import os
import pathlib
import subprocess

bundle = pathlib.Path('/run/gitea-bootstrap')
secret_path = bundle / 'database-password'
pgpass = bundle / 'database.pgpass'
password = secret_path.read_text(encoding='ascii')
try:
    fd = os.open(pgpass, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        os.write(fd, f'10.10.20.10:5432:*:gitea:{password}\n'.encode('ascii'))
        os.fsync(fd)
    finally:
        os.close(fd)
    env = {'PATH': '/usr/bin:/bin', 'PGPASSFILE': str(pgpass), 'PGSSLMODE': 'require', 'PGCONNECT_TIMEOUT': '10'}
    own = subprocess.run(
        ['psql', '-X', '--no-psqlrc', '--host', '10.10.20.10', '--username', 'gitea', '--dbname', 'gitea', '--tuples-only', '--no-align', '--command', "SELECT current_database(),current_user,(SELECT ssl FROM pg_stat_ssl WHERE pid=pg_backend_pid());"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
    )
    if own.returncode or own.stdout.strip() != 'gitea|gitea|t':
        raise RuntimeError('redacted Gitea PostgreSQL validation failure')
    for foreign in ('openbao', 'semaphore', 'nodered'):
        denied = subprocess.run(
            ['psql', '-X', '--no-psqlrc', '--host', '10.10.20.10', '--username', 'gitea', '--dbname', foreign, '--command', 'SELECT 1;'],
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, env=env,
        )
        if denied.returncode == 0:
            raise RuntimeError(f'cross-allocation access unexpectedly succeeded for {foreign}')
finally:
    pgpass.unlink(missing_ok=True)

target = pathlib.Path('/etc/gitea/app.ini')
payload = f'''APP_NAME = Gitea
RUN_MODE = prod
RUN_USER = git

[database]
DB_TYPE = postgres
HOST = 10.10.20.10:5432
NAME = gitea
USER = gitea
PASSWD = {password}
SSL_MODE = require
LOG_SQL = false
AUTO_MIGRATION = true

[repository]
ROOT = /var/lib/gitea/repositories

[server]
PROTOCOL = http
HTTP_ADDR = 127.0.0.1
HTTP_PORT = 3000
DOMAIN = localhost
ROOT_URL = http://127.0.0.1:3000/
LOCAL_ROOT_URL = http://127.0.0.1:3000/
APP_DATA_PATH = /var/lib/gitea/data
DISABLE_SSH = true
START_SSH_SERVER = false
LFS_START_SERVER = false
OFFLINE_MODE = true

[security]
INSTALL_LOCK = true
SECRET_KEY_URI = file:/etc/gitea/secrets/secret-key
INTERNAL_TOKEN_URI = file:/etc/gitea/secrets/internal-token
DISABLE_GIT_HOOKS = true
REVERSE_PROXY_LIMIT = 0

[service]
DISABLE_REGISTRATION = true
REQUIRE_SIGNIN_VIEW = true
ENABLE_NOTIFY_MAIL = false

[mailer]
ENABLED = false

[openid]
ENABLE_OPENID_SIGNIN = false
ENABLE_OPENID_SIGNUP = false

[oauth2]
ENABLED = false
JWT_SECRET_URI = file:/etc/gitea/secrets/oauth2-jwt-secret

[api]
ENABLE_SWAGGER = false

[actions]
ENABLED = false

[log]
MODE = console
LEVEL = Info
ROOT_PATH = /var/lib/gitea/log
'''.encode('utf-8')
temporary = target.with_name('.app.ini.ralf-gitea.tmp')
fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o640)
try:
    os.fchown(fd, 0, grp.getgrnam('git').gr_gid)
    os.fchmod(fd, 0o640)
    os.write(fd, payload)
    os.fsync(fd)
finally:
    os.close(fd)
os.replace(temporary, target)
directory_fd = os.open(target.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
try:
    os.fsync(directory_fd)
finally:
    os.close(directory_fd)
secret_path.unlink()
PY
}

migrate_database() {
  pct exec "$VMID" -- python3 - <<'PY'
import pathlib
import subprocess
import sys

app = pathlib.Path('/etc/gitea/app.ini').read_text(encoding='utf-8')
password = next(line.split('=', 1)[1].strip() for line in app.splitlines() if line.lstrip().startswith('PASSWD'))
redactions = [password.encode('utf-8'), *(pathlib.Path(f'/etc/gitea/secrets/{name}').read_bytes() for name in ('secret-key', 'internal-token', 'oauth2-jwt-secret'))]
result = subprocess.run(
    ['runuser', '-u', 'git', '--', 'env', 'HOME=/var/lib/gitea', 'USER=git', 'GITEA_WORK_DIR=/var/lib/gitea', '/usr/local/bin/gitea', '--config', '/etc/gitea/app.ini', 'migrate'],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
)
combined = result.stdout + b'\n' + result.stderr
for secret in redactions:
    combined = combined.replace(secret, b'<redacted>')
if result.returncode:
    sys.stderr.write(combined[-4000:].decode('utf-8', errors='replace'))
    raise SystemExit(result.returncode)
PY
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d gitea -Atqc "SELECT to_regclass('public.version') IS NOT NULL;") == t ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d gitea -Atqc 'SELECT count(*) FROM version;') -ge 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d openbao -Atqc "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relkind IN ('r','p','S','v','m','f');") == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d semaphore -Atqc "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relkind IN ('r','p','S','v','m','f');") == 0 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d nodered -Atqc "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relkind IN ('r','p','S','v','m','f');") == 0 ]]
}

create_initial_admin() {
  local help option

  help=$(pct exec "$VMID" -- runuser -u git -- env HOME=/var/lib/gitea USER=git GITEA_WORK_DIR=/var/lib/gitea \
    /usr/local/bin/gitea --config /etc/gitea/app.ini admin user create --help)
  for option in --username --email --admin --random-password --random-password-length --must-change-password; do
    grep -Fq -- "$option" <<<"$help"
  done
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d gitea -Atqc "SELECT count(*) FROM \"user\" WHERE lower_name='gitea-admin' OR lower(email)='gitea-admin@localhost.invalid';") == 0 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d gitea -Atqc 'SELECT count(*) FROM access_token;') == 0 ]]
  [[ ! -e /secrets/gitea/bootstrap/initial-admin-password ]]
  pct exec "$VMID" -- python3 - <<'PY'
import os
import pathlib
import re
import subprocess

output = pathlib.Path('/run/gitea-bootstrap/initial-admin-password')
result = subprocess.run(
    ['runuser', '-u', 'git', '--', 'env', 'HOME=/var/lib/gitea', 'USER=git', 'GITEA_WORK_DIR=/var/lib/gitea', '/usr/local/bin/gitea', '--config', '/etc/gitea/app.ini', 'admin', 'user', 'create', '--username', 'gitea-admin', '--email', 'gitea-admin@localhost.invalid', '--admin', '--random-password', '--random-password-length', '48', '--must-change-password=true'],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
)
if result.returncode:
    raise RuntimeError('redacted Gitea administrator creation failure')
matches = re.findall(r"^generated random password is '([^']+)'$", result.stdout.decode('utf-8'), flags=re.MULTILINE)
if len(matches) != 1 or len(matches[0]) != 48:
    raise RuntimeError('administrator exists but generated password output was not recognized')
password = matches[0]
if any(character.isspace() or ord(character) < 33 or ord(character) > 126 for character in password):
    raise RuntimeError('administrator exists but generated password format is invalid')
fd = os.open(output, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
try:
    os.fchown(fd, 0, 0)
    os.fchmod(fd, 0o600)
    os.write(fd, password.encode('ascii'))
    os.fsync(fd)
finally:
    os.close(fd)
PY
  /usr/bin/python3 - <<'PY'
import os
import secrets
import subprocess

reader = 'import pathlib,sys; sys.stdout.buffer.write(pathlib.Path("/run/gitea-bootstrap/initial-admin-password").read_bytes())'
result = subprocess.run(['pct', 'exec', '103', '--', 'python3', '-c', reader], stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
if result.returncode or len(result.stdout) != 48:
    raise RuntimeError('redacted initial admin password transfer failure')
directory_fd = os.open('/secrets/gitea/bootstrap', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
try:
    name = 'initial-admin-password'
    temporary = f'.{name}.tmp-{secrets.token_hex(16)}'
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=directory_fd)
    try:
        os.fchown(fd, 0, 0)
        os.fchmod(fd, 0o600)
        os.write(fd, result.stdout)
        os.fsync(fd)
    finally:
        os.close(fd)
    try:
        os.link(temporary, name, src_dir_fd=directory_fd, dst_dir_fd=directory_fd, follow_symlinks=False)
        os.fsync(directory_fd)
    finally:
        os.unlink(temporary, dir_fd=directory_fd)
finally:
    os.close(directory_fd)
PY
  pct exec "$VMID" -- rm -- "$GUEST_BOOTSTRAP/initial-admin-password"
}

install_and_start_service() {
  pct exec "$VMID" -- test ! -e /etc/systemd/system/gitea.service
  pct exec "$VMID" -- test ! -e /etc/systemd/system/gitea.service.d
  pct exec "$VMID" -- test -x /usr/local/bin/gitea
  pct exec "$VMID" -- runuser -u git -- test -r /etc/gitea/app.ini
  pct exec "$VMID" -- python3 - <<'PY'
import os
import pathlib

path = pathlib.Path('/etc/systemd/system/gitea.service')
payload = b'''[Unit]
Description=Gitea
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=git
Group=git
WorkingDirectory=/var/lib/gitea
Environment=USER=git
Environment=HOME=/var/lib/gitea
Environment=GITEA_WORK_DIR=/var/lib/gitea
ExecStart=/usr/local/bin/gitea web --config /etc/gitea/app.ini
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
ReadWritePaths=/var/lib/gitea

[Install]
WantedBy=multi-user.target
'''
temporary = path.with_name('.gitea.service.ralf-gitea.tmp')
fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o644)
try:
    os.fchown(fd, 0, 0)
    os.fchmod(fd, 0o644)
    os.write(fd, payload)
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
  pct exec "$VMID" -- systemd-analyze verify /etc/systemd/system/gitea.service
  pct exec "$VMID" -- systemctl daemon-reload
  pct exec "$VMID" -- systemctl enable gitea.service
  pct exec "$VMID" -- systemctl start gitea.service
}

cleanup_guest() {
  local path
  for path in \
    "$GUEST_BOOTSTRAP/database-password" \
    "$GUEST_BOOTSTRAP/database.pgpass" \
    "$GUEST_BOOTSTRAP/initial-admin-password" \
    "$GUEST_BOOTSTRAP/$GITEA_BINARY" \
    "$GUEST_BOOTSTRAP/$GITEA_BINARY.sha256"; do
    pct exec "$VMID" -- rm -f -- "$path" >/dev/null 2>&1 || true
  done
  pct exec "$VMID" -- rmdir -- "$GUEST_BOOTSTRAP" >/dev/null 2>&1 || true
}

final_validation() {
  local health listeners ready=0
  for _ in $(seq 1 30); do
    if health=$(pct exec "$VMID" -- curl -fsS http://127.0.0.1:3000/api/healthz 2>/dev/null); then
      ready=1
      break
    fi
    sleep 1
  done
  (( ready == 1 )) || die "Gitea health readiness timed out"
  python3 -c 'import json,sys; assert json.loads(sys.argv[1])["status"] == "pass"' "$health"
  [[ $(pct exec "$VMID" -- systemctl is-enabled gitea.service) == enabled ]]
  [[ $(pct exec "$VMID" -- systemctl is-active gitea.service) == active ]]
  [[ $(pct exec "$VMID" -- systemctl show gitea.service -p NRestarts --value) == 0 ]]
  listeners=$(pct exec "$VMID" -- ss -ltn | awk '$4 ~ /:3000$/ {print $4}')
  [[ $listeners == '127.0.0.1:3000' ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d gitea -Atqc "SELECT count(*) FROM \"user\" WHERE lower_name='gitea-admin' AND is_admin AND must_change_password;") == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d gitea -Atqc 'SELECT count(*) FROM access_token;') == 0 ]]
  cleanup_guest
  printf 'Gitea 1.27.1 is healthy on 127.0.0.1:3000 with PostgreSQL storage\n'
}

require_root
preflight
create_lxc
start_and_check_guest
trap cleanup_guest EXIT
allow_gitea_database_client
install_gitea
create_account_and_directories
create_host_runtime_secrets
install_configuration
migrate_database
create_initial_admin
install_and_start_service
final_validation
trap - EXIT
