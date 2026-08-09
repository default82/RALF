#!/usr/bin/env bash
set -euo pipefail

# One-shot bootstrap for the concrete Node-RED reference LXC. It is not a
# recovery tool, upgrade path, or general installer and must not run against
# VMID 105 again.

readonly VMID=105
readonly HOSTNAME=nodered
readonly TEMPLATE=local:vztmpl/ubuntu-26.04-standard_26.04-1_amd64.tar.zst
readonly STORAGE=local-lvm
readonly BRIDGE=vmbr0
readonly POSTGRESQL_VMID=101
readonly DATABASE_SECRET=/secrets/database-service/allocations/nodered/application-password
readonly GUEST_BOOTSTRAP=/run/nodered-bootstrap

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

schema_object_count() {
  local database=$1
  pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -XAt -d "$database" -c \
    "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname !~ '^pg_toast' AND c.relkind IN ('r','p','v','m','S','f');"
}

preflight() {
  local available_kib repo_root template_path

  [[ ${EUID} -eq 0 ]] || die "run as root"
  repo_root=$(git rev-parse --show-toplevel)
  [[ -z $(git -C "$repo_root" status --short) ]] || die "repository is not clean"
  [[ $(git -C "$repo_root" rev-parse HEAD) == $(git -C "$repo_root" rev-parse origin/main) ]] ||
    die "HEAD does not match origin/main"

  [[ $(pct status "$POSTGRESQL_VMID") == 'status: running' ]] || die "PostgreSQL LXC is not running"
  pct exec "$POSTGRESQL_VMID" -- ip -4 -o address show dev eth0 scope global | grep -Fq '10.10.20.10/16'
  # shellcheck disable=SC2016
  [[ $(pct exec "$POSTGRESQL_VMID" -- dpkg-query -W -f='${Version}' postgresql-18) == 18.4-0ubuntu0.26.04.1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- systemctl is-active postgresql.service) == active ]]
  pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- pg_isready -q
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -XAtqc 'SHOW ssl;') == on ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -XAtqc 'SHOW password_encryption;') == scram-sha-256 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -XAtqc 'SHOW listen_addresses;') == 'localhost,10.10.20.10' ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -XAtqc "SELECT count(*) FROM pg_database WHERE datname='nodered';") == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -XAtqc "SELECT count(*) FROM pg_roles WHERE rolname='nodered' AND rolcanlogin;") == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -XAtqc "SELECT count(*) FROM pg_roles WHERE rolname='nodered_owner' AND NOT rolcanlogin;") == 1 ]]
  [[ $(schema_object_count nodered) == 0 ]]
  for rule in \
    'hostssl openbao openbao 10.10.30.10/32 scram-sha-256' \
    'hostssl gitea gitea 10.10.40.10/32 scram-sha-256' \
    'hostssl semaphore semaphore 10.10.100.10/32 scram-sha-256'; do
    [[ $(pct exec "$POSTGRESQL_VMID" -- grep -Fxc "$rule" /etc/postgresql/18/main/pg_hba.conf) == 1 ]]
  done
  [[ $(pct exec "$POSTGRESQL_VMID" -- grep -Fxc 'hostssl nodered nodered 10.10.100.20/32 scram-sha-256' /etc/postgresql/18/main/pg_hba.conf) == 0 ]]
  [[ -f $DATABASE_SECRET && ! -L $DATABASE_SECRET && -s $DATABASE_SECRET ]] || die "unsafe database secret"
  [[ $(stat -Lc '%U:%G %a' "$DATABASE_SECRET") == 'root:root 600' ]] || die "unsafe database secret metadata"
  [[ ! -e /secrets/nodered && ! -L /secrets/nodered ]] || die "Node-RED secrets path already exists"

  ! pct status "$VMID" >/dev/null 2>&1 || die "VMID $VMID already exists"
  [[ ! -e /etc/pve/lxc/105.conf && ! -e /var/lib/lxc/105 ]] || die "VMID 105 filesystem state exists"
  ! pct list | awk 'NR > 1 {print $3}' | grep -Fxq "$HOSTNAME" || die "hostname already exists"
  ! qm list | awk 'NR > 1 {print $2}' | grep -Fxq "$HOSTNAME" || die "VM hostname already exists"
  ! lvs --noheadings -o lv_name | tr -d ' ' | grep -Eq '^vm-105-' || die "VMID storage volume exists"
  pvesm status --storage "$STORAGE" | awk '$1 == "local-lvm" && $3 == "active" {found=1} END {exit !found}' || die "$STORAGE is not active"
  available_kib=$(pvesm status --storage "$STORAGE" | awk '$1 == "local-lvm" {print $6}')
  [[ $available_kib =~ ^[0-9]+$ ]] || die "cannot determine free storage"
  (( available_kib >= 30 * 1024 * 1024 )) || die "less than 30 GiB available"
  ip link show dev "$BRIDGE" >/dev/null 2>&1 || die "$BRIDGE is missing"
  template_path=$(pvesm path "$TEMPLATE")
  [[ -f $template_path ]] || die "Ubuntu 26.04 template is missing"
  ! grep -RqsF '10.10.100.20' /etc/pve/lxc /etc/pve/qemu-server || die "target address appears in a guest configuration"
  ! ip -4 address show | grep -Fq '10.10.100.20/' || die "target address is assigned to the host"
  ! ip neigh show | awk '$1 == "10.10.100.20" && $NF !~ /FAILED|INCOMPLETE/ {found=1} END {exit !found}' || die "active neighbor conflict"
  if command -v arping >/dev/null 2>&1; then
    arping -D -c 3 -w 3 -I "$BRIDGE" 10.10.100.20 >/dev/null 2>&1 || die "duplicate address detected"
  fi
}

create_and_start_lxc() {
  local ipv4 ready=0 route state
  (
    umask 022
    pct create "$VMID" "$TEMPLATE" \
      --hostname "$HOSTNAME" --arch amd64 --ostype ubuntu --unprivileged 1 \
      --features nesting=1 --cores 2 --memory 4096 --swap 1024 \
      --rootfs "$STORAGE:30" \
      --net0 "name=eth0,bridge=$BRIDGE,ip=10.10.100.20/16,gw=10.10.0.1,type=veth,firewall=1" \
      --nameserver 10.10.0.1 --onboot 1 --start 0
  )
  [[ $(pct status "$VMID") == 'status: stopped' ]]
  pct config "$VMID" | grep -Fxq 'cores: 2'
  pct config "$VMID" | grep -Fxq 'features: nesting=1'
  pct config "$VMID" | grep -Fxq 'hostname: nodered'
  pct config "$VMID" | grep -Fxq 'memory: 4096'
  pct config "$VMID" | grep -Fxq 'rootfs: local-lvm:vm-105-disk-0,size=30G'
  pct config "$VMID" | grep -Fxq 'swap: 1024'
  pct config "$VMID" | grep -Fxq 'unprivileged: 1'
  pct config "$VMID" | grep -Eq '^net0: name=eth0,bridge=vmbr0,firewall=1,gw=10\.10\.0\.1,hwaddr=[^,]+,ip=10\.10\.100\.20/16,type=veth$'
  if pct config "$VMID" | grep -Eq '^(mp[0-9]+|dev[0-9]+|hostpci[0-9]+|usb[0-9]+):'; then
    die "unexpected LXC device or mountpoint"
  fi
  if pct pending "$VMID" | grep -q '^pending '; then
    die "unexpected pending LXC configuration"
  fi

  pct start "$VMID"
  for _ in $(seq 1 60); do
    state=$(pct exec "$VMID" -- systemctl is-system-running 2>/dev/null || true)
    ipv4=$(pct exec "$VMID" -- ip -o -4 address show dev eth0 scope global 2>/dev/null || true)
    route=$(pct exec "$VMID" -- ip -4 route show default 2>/dev/null || true)
    if [[ $state == running && $ipv4 == *'10.10.100.20/16'* && $route == *'default via 10.10.0.1 '* ]]; then
      ready=1
      break
    fi
    sleep 2
  done
  (( ready == 1 )) || die "guest boot readiness timed out"
  pct exec "$VMID" -- grep -Fxq 'VERSION_ID="26.04"' /etc/os-release
  [[ $(pct exec "$VMID" -- uname -m) == x86_64 ]]
  pct exec "$VMID" -- getent ahostsv4 archive.ubuntu.com >/dev/null
  pct exec "$VMID" -- python3 -c 'import urllib.request; assert urllib.request.urlopen("https://archive.ubuntu.com/ubuntu/", timeout=15).status == 200'
  [[ $(pct exec "$VMID" -- systemctl --failed --no-legend --plain | wc -l) -eq 0 ]]
}

allow_database_client() {
  pct exec "$POSTGRESQL_VMID" -- python3 - <<'PY'
import os
from pathlib import Path

path = Path('/etc/postgresql/18/main/pg_hba.conf')
rule = 'hostssl nodered nodered 10.10.100.20/32 scram-sha-256'
allowed = {
    'hostssl openbao openbao 10.10.30.10/32 scram-sha-256',
    'hostssl gitea gitea 10.10.40.10/32 scram-sha-256',
    'hostssl semaphore semaphore 10.10.100.10/32 scram-sha-256',
}
text = path.read_text(encoding='utf-8')
active = [line.strip() for line in text.splitlines() if line.strip() and not line.lstrip().startswith('#')]
if active.count(rule):
    raise RuntimeError('Node-RED HBA rule already exists')
for expected in allowed:
    if active.count(expected) != 1:
        raise RuntimeError('unexpected required HBA source state')
for line in active:
    fields = line.split()
    if fields[0].startswith('host') and len(fields) >= 5 and fields[3] not in {'127.0.0.1/32', '::1/128'} and line not in allowed:
        raise RuntimeError('unexpected remote HBA rule')
st = path.stat()
temporary = path.with_name('.pg_hba.conf.ralf-nodered.tmp')
fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, st.st_mode & 0o777)
try:
    os.fchown(fd, st.st_uid, st.st_gid)
    os.write(fd, (text.rstrip('\n') + '\n' + rule + '\n').encode())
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
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -XAtqc 'SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL;') == 0 ]]
  for rule in \
    'hostssl openbao openbao 10.10.30.10/32 scram-sha-256' \
    'hostssl gitea gitea 10.10.40.10/32 scram-sha-256' \
    'hostssl semaphore semaphore 10.10.100.10/32 scram-sha-256' \
    'hostssl nodered nodered 10.10.100.20/32 scram-sha-256'; do
    [[ $(pct exec "$POSTGRESQL_VMID" -- grep -Fxc "$rule" /etc/postgresql/18/main/pg_hba.conf) == 1 ]]
  done
  pct exec "$POSTGRESQL_VMID" -- pg_ctlcluster 18 main reload
  [[ $(pct exec "$POSTGRESQL_VMID" -- systemctl is-active postgresql.service) == active ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -XAtqc 'SHOW listen_addresses;') == 'localhost,10.10.20.10' ]]
}

install_packages_and_palette() {
  if pct exec "$VMID" -- sh -c 'grep -RilE "nodesource|deb\.nodesource\.com" /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null'; then
    die "NodeSource is present"
  fi
  pct exec "$VMID" -- test ! -e /root/.nvm
  pct exec "$VMID" -- apt-get update
  pct exec "$VMID" -- env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl git nodejs npm postgresql-client-18
  pct exec "$VMID" -- node -e 'const [a,b]=process.versions.node.split(".").map(Number); if(a!==22 || b<9) process.exit(1)'
  pct exec "$VMID" -- install -d -o root -g root -m 0755 /opt/node-red
  pct exec "$VMID" -- bash -c 'cd /opt/node-red && npm init --yes >/dev/null && npm install --omit=dev --no-audit --no-fund --save-exact node-red@5.0.1 node-red-contrib-postgresql@0.15.4'
  pct exec "$VMID" -- npm ls --prefix /opt/node-red --depth=0 node-red node-red-contrib-postgresql
  pct exec "$VMID" -- node - <<'NODE'
const fs = require("fs");
const pkg = JSON.parse(fs.readFileSync("/opt/node-red/package.json", "utf8"));
const lock = JSON.parse(fs.readFileSync("/opt/node-red/package-lock.json", "utf8"));
if (pkg.dependencies["node-red"] !== "5.0.1") process.exit(1);
if (pkg.dependencies["node-red-contrib-postgresql"] !== "0.15.4") process.exit(1);
if (pkg.devDependencies && Object.keys(pkg.devDependencies).length) process.exit(1);
if (lock.packages["node_modules/node-red"].version !== "5.0.1") process.exit(1);
if (lock.packages["node_modules/node-red-contrib-postgresql"].version !== "0.15.4") process.exit(1);
NODE
  pct exec "$VMID" -- grep -Fq "registerType('postgreSQLConfig'" /opt/node-red/node_modules/node-red-contrib-postgresql/postgresql.js
  pct exec "$VMID" -- grep -Fq "registerType('postgresql'" /opt/node-red/node_modules/node-red-contrib-postgresql/postgresql.js
}

check_database_connection() {
  pct exec "$VMID" -- install -d -o root -g root -m 0700 "$GUEST_BOOTSTRAP"
  pct push "$VMID" "$DATABASE_SECRET" "$GUEST_BOOTSTRAP/database-password" --perms 0600
  pct exec "$VMID" -- python3 - <<'PY'
import os
import subprocess
from pathlib import Path

bundle = Path('/run/nodered-bootstrap')
secret = bundle / 'database-password'
pgpass = bundle / '.pgpass'
password = secret.read_text(encoding='ascii')
try:
    fd = os.open(pgpass, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        os.write(fd, f'10.10.20.10:5432:*:nodered:{password}'.encode('ascii'))
        os.fsync(fd)
    finally:
        os.close(fd)
    env = {'PATH': '/usr/bin:/bin', 'PGPASSFILE': str(pgpass)}
    own = subprocess.run(['psql', 'host=10.10.20.10 port=5432 dbname=nodered user=nodered sslmode=require', '-XAt', '-c', 'SELECT current_database(),current_user,ssl FROM pg_stat_ssl WHERE pid=pg_backend_pid();'], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if own.returncode or own.stdout.strip() != 'nodered|nodered|t':
        raise RuntimeError('redacted PostgreSQL validation failure')
    for database in ('gitea', 'openbao', 'semaphore'):
        denied = subprocess.run(['psql', f'host=10.10.20.10 port=5432 dbname={database} user=nodered sslmode=require', '-XAt', '-c', 'SELECT 1'], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if denied.returncode == 0:
            raise RuntimeError('cross-allocation access unexpectedly succeeded')
finally:
    pgpass.unlink(missing_ok=True)
    secret.unlink(missing_ok=True)
PY
}

create_identity_and_secrets() {
  pct exec "$VMID" -- groupadd --system nodered
  pct exec "$VMID" -- useradd --system --gid nodered --home-dir /var/lib/node-red --shell /usr/sbin/nologin nodered
  pct exec "$VMID" -- install -d -o root -g nodered -m 0750 /etc/node-red /etc/node-red/secrets
  pct exec "$VMID" -- install -d -o nodered -g nodered -m 0750 /var/lib/node-red /var/lib/node-red/context
  pct exec "$VMID" -- chown -R root:root /opt/node-red
  /usr/bin/python3 - <<'PY'
import os
import secrets
import stat

root_fd = os.open('/secrets', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
opened = [root_fd]
try:
    st = os.fstat(root_fd)
    if st.st_uid != 0 or st.st_gid != 0 or stat.S_IMODE(st.st_mode) != 0o700:
        raise RuntimeError('unsafe /secrets metadata')
    os.mkdir('nodered', 0o700, dir_fd=root_fd)
    node_fd = os.open('nodered', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=root_fd)
    opened.append(node_fd)
    directories = {}
    for name in ('runtime', 'bootstrap'):
        os.mkdir(name, 0o700, dir_fd=node_fd)
        fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=node_fd)
        opened.append(fd)
        directories[name] = fd
    for directory, name in (('runtime', 'credential-secret'), ('bootstrap', 'initial-admin-password')):
        value = secrets.token_urlsafe(48).encode('ascii')
        if len(value) != 64:
            raise RuntimeError('unexpected secret length')
        fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=directories[directory])
        try:
            os.write(fd, value)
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
  pct push "$VMID" /secrets/nodered/runtime/credential-secret "$GUEST_BOOTSTRAP/credential-secret" --perms 0600
  pct push "$VMID" /secrets/nodered/bootstrap/initial-admin-password "$GUEST_BOOTSTRAP/initial-admin-password" --perms 0600
  pct exec "$VMID" -- python3 - <<'PY'
import grp
import os
import pwd
import re
import subprocess
from pathlib import Path

bundle = Path('/run/nodered-bootstrap')
credential = bundle / 'credential-secret'
password = bundle / 'initial-admin-password'
try:
    credential_value = credential.read_bytes()
    hash_process = subprocess.run([
        '/usr/bin/node', '-e',
        'const fs=require("fs"),b=require("/opt/node-red/node_modules/bcryptjs"),p=fs.readFileSync("/run/nodered-bootstrap/initial-admin-password","ascii"),h=b.hashSync(p,8);if(!b.compareSync(p,h))process.exit(2);process.stdout.write(h);'
    ], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    bcrypt_hash = hash_process.stdout
    if hash_process.returncode or not re.fullmatch(r'\$2[ab]\$08\$[./A-Za-z0-9]{53}', bcrypt_hash):
        raise RuntimeError('controlled bcrypt generation failed')
    settings = '''"use strict";
const fs = require("fs");
const credentialSecret = fs.readFileSync("/etc/node-red/secrets/credential-secret", "utf8").trim();
module.exports = {
    uiHost: "127.0.0.1", uiPort: 1880,
    userDir: "/var/lib/node-red", flowFile: "flows.json", flowFilePretty: true,
    httpAdminRoot: "/", httpNodeRoot: "/api", credentialSecret,
    adminAuth: {type: "credentials", sessionExpiryTime: 86400, users: [{username: "nodered-admin", password: "__HASH__", permissions: "*"}]},
    functionExternalModules: false,
    externalModules: {autoInstall: false, palette: {allowInstall: false, allowUpload: false}, modules: {allowInstall: false}},
    editorTheme: {projects: {enabled: false}, palette: {editable: false}},
    contextStorage: {default: {module: "localfilesystem"}},
    diagnostics: {enabled: false, ui: false}, runtimeState: {enabled: false, ui: false},
    logging: {console: {level: "info", metrics: false, audit: false}}
};
'''.replace('__HASH__', bcrypt_hash)

    def publish(directory, name, data, uid, gid, mode):
        directory_fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
        temporary = '.' + name + '.ralf-nodered.tmp'
        try:
            fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, mode, dir_fd=directory_fd)
            try:
                os.write(fd, data)
                os.fchown(fd, uid, gid)
                os.fchmod(fd, mode)
                os.fsync(fd)
            finally:
                os.close(fd)
            os.replace(temporary, name, src_dir_fd=directory_fd, dst_dir_fd=directory_fd)
            os.fsync(directory_fd)
        finally:
            os.close(directory_fd)

    nodered = pwd.getpwnam('nodered')
    gid = grp.getgrnam('nodered').gr_gid
    publish('/etc/node-red/secrets', 'credential-secret', credential_value, 0, gid, 0o640)
    publish('/etc/node-red', 'settings.js', settings.encode(), 0, gid, 0o640)
    publish('/var/lib/node-red', 'flows.json', b'[]\n', nodered.pw_uid, gid, 0o600)
finally:
    credential.unlink(missing_ok=True)
    password.unlink(missing_ok=True)
PY
  pct exec "$VMID" -- node --check /etc/node-red/settings.js
  pct exec "$VMID" -- runuser -u nodered -- test -r /etc/node-red/secrets/credential-secret
  ! pct exec "$VMID" -- runuser -u nodered -- test -w /opt/node-red
}

install_service() {
  pct exec "$VMID" -- test ! -e /etc/systemd/system/nodered.service
  pct exec "$VMID" -- python3 - <<'PY'
import os
from pathlib import Path

path = Path('/etc/systemd/system/nodered.service')
payload = b'''[Unit]
Description=Node-RED
Documentation=https://nodered.org/docs/
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=nodered
Group=nodered
WorkingDirectory=/var/lib/node-red
Environment=HOME=/var/lib/node-red
Environment=USER=nodered
Environment=NODE_ENV=production
ExecStart=/usr/bin/node /opt/node-red/node_modules/node-red/red.js --settings /etc/node-red/settings.js --userDir /var/lib/node-red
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
ProtectKernelLogs=true
ProtectClock=true
ProtectHostname=true
RestrictSUIDSGID=true
RestrictRealtime=true
LockPersonality=true
CapabilityBoundingSet=
AmbientCapabilities=
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
ReadWritePaths=/var/lib/node-red

[Install]
WantedBy=multi-user.target
'''
temporary = path.with_name('.nodered.service.ralf-nodered.tmp')
fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o644)
try:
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
  pct exec "$VMID" -- systemd-analyze verify /etc/systemd/system/nodered.service
  pct exec "$VMID" -- systemctl daemon-reload
  pct exec "$VMID" -- systemctl enable nodered.service
  pct exec "$VMID" -- systemctl start nodered.service
}

cleanup_guest() {
  local path
  for path in \
    "$GUEST_BOOTSTRAP/database-password" \
    "$GUEST_BOOTSTRAP/.pgpass" \
    "$GUEST_BOOTSTRAP/credential-secret" \
    "$GUEST_BOOTSTRAP/initial-admin-password"; do
    pct exec "$VMID" -- rm -f -- "$path" >/dev/null 2>&1 || true
  done
  pct exec "$VMID" -- rmdir -- "$GUEST_BOOTSTRAP" >/dev/null 2>&1 || true
}

final_validation() {
  local ready=0
  for _ in $(seq 1 30); do
    if [[ $(pct exec "$VMID" -- systemctl is-active nodered.service 2>/dev/null || true) == active ]] &&
      pct exec "$VMID" -- curl -fsS http://127.0.0.1:1880/auth/login >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 1
  done
  (( ready == 1 )) || die "Node-RED readiness timed out"
  [[ $(pct exec "$VMID" -- systemctl is-enabled nodered.service) == enabled ]]
  [[ $(pct exec "$VMID" -- systemctl show nodered.service -p NRestarts --value) == 0 ]]
  [[ $(pct exec "$VMID" -- ss -ltn | awk '$4 ~ /:1880$/ {print $4}') == '127.0.0.1:1880' ]]
  for endpoint in settings nodes flows; do
    [[ $(pct exec "$VMID" -- curl -sS -o /dev/null -w '%{http_code}' "http://127.0.0.1:1880/$endpoint") == 401 ]]
  done
  [[ $(pct exec "$VMID" -- curl -sS -o /dev/null -w '%{http_code}' http://127.0.0.1:1880/) == 200 ]]
  pct push "$VMID" /secrets/nodered/bootstrap/initial-admin-password "$GUEST_BOOTSTRAP/initial-admin-password" --perms 0600
  pct exec "$VMID" -- python3 - <<'PY'
import json
import urllib.parse
import urllib.request
from pathlib import Path

base = 'http://127.0.0.1:1880'
password_path = Path('/run/nodered-bootstrap/initial-admin-password')
password = password_path.read_text(encoding='ascii')

def request(path, data=None, token=None):
    headers = {}
    if token:
        headers['Authorization'] = 'Bearer ' + token
    body = None
    if data is not None:
        body = urllib.parse.urlencode(data).encode('ascii')
        headers['Content-Type'] = 'application/x-www-form-urlencoded'
    with urllib.request.urlopen(urllib.request.Request(base + path, data=body, headers=headers), timeout=10) as response:
        return response.status, response.read()

try:
    _, body = request('/auth/token', {
        'client_id': 'node-red-admin', 'grant_type': 'password', 'scope': '*',
        'username': 'nodered-admin', 'password': password,
    })
    token = json.loads(body).get('access_token')
    if not token:
        raise RuntimeError('authentication token missing')
    _, settings_body = request('/settings', token=token)
    settings = json.loads(settings_body)
    user = settings.get('user', {})
    if settings.get('version') != '5.0.1' or user.get('username') != 'nodered-admin' or user.get('permissions') != '*':
        raise RuntimeError('authenticated settings validation failed')
    _, flows_body = request('/flows', token=token)
    if json.loads(flows_body) != []:
        raise RuntimeError('flow state is not empty')
    _, nodes_body = request('/nodes', token=token)
    nodes = nodes_body.decode('utf-8')
    for expected in ('node-red-contrib-postgresql', 'postgreSQLConfig', 'postgresql'):
        if expected not in nodes:
            raise RuntimeError('PostgreSQL palette validation failed')
    status, _ = request('/auth/revoke', {}, token)
    if status not in (200, 204):
        raise RuntimeError('token revocation failed')
finally:
    password_path.unlink(missing_ok=True)
PY
  [[ $(schema_object_count nodered) == 0 ]]
  [[ $(schema_object_count gitea) == 221 ]]
  [[ $(schema_object_count openbao) == 1 ]]
  [[ $(schema_object_count semaphore) == 84 ]]
  pct exec "$VMID" -- test ! -e /var/lib/node-red/flows_cred.json
  [[ $(pct exec "$VMID" -- sh -c "tr -d '[:space:]' </var/lib/node-red/flows.json") == '[]' ]]
  [[ $(pct exec "$VMID" -- systemctl --failed --no-legend --plain | wc -l) -eq 0 ]]
  if pct pending "$VMID" | grep -q '^pending '; then
    die "unexpected pending LXC configuration"
  fi
  /usr/bin/python3 - <<'PY'
import os
import stat

for path in (
    '/secrets/database-service/allocations/nodered/application-password',
    '/secrets/nodered/runtime/credential-secret',
    '/secrets/nodered/bootstrap/initial-admin-password',
):
    metadata = os.lstat(path)
    if not stat.S_ISREG(metadata.st_mode) or stat.S_ISLNK(metadata.st_mode):
        raise RuntimeError('unsafe Node-RED secret type')
    if metadata.st_uid != 0 or metadata.st_gid != 0 or stat.S_IMODE(metadata.st_mode) != 0o600 or metadata.st_size == 0:
        raise RuntimeError('unsafe Node-RED secret metadata')
PY
  [[ $(pct exec "$VMID" -- stat -c '%U:%G %a' /etc/node-red/secrets/credential-secret) == 'root:nodered 640' ]]
  cleanup_guest
  printf 'Node-RED 5.0.1 is healthy and authenticated on 127.0.0.1:1880\n'
}

preflight
create_and_start_lxc
allow_database_client
install_packages_and_palette
trap cleanup_guest EXIT
check_database_connection
create_identity_and_secrets
install_configuration
install_service
final_validation
trap - EXIT
